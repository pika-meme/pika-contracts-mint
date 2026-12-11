// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { Test } from "forge-std/Test.sol";
import { Vm } from "forge-std/Vm.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { Clones } from "@openzeppelin/contracts/proxy/Clones.sol";
import { OpenFourToken } from "openfour/token/OpenFourToken.sol";
import { OpenFourTypes } from "openfour/libraries/OpenFourTypes.sol";
import { PikaMintMarket } from "../src/PikaMintMarket.sol";
import { PikaMintToken } from "../src/PikaMintToken.sol";
import { PikaMintConfig, Bounds } from "../src/PikaMintConfig.sol";
import { PikaMintFactory } from "../src/PikaMintFactory.sol";
import { PikaMintSeed } from "../src/PikaMintSeed.sol";
import { PikaStairMint } from "../src/PikaStairMint.sol";
import { PikaMintTaxSplitter } from "../src/PikaMintTaxSplitter.sol";
import { PikaMintRouter } from "../src/PikaMintRouter.sol";
import { PikaMintV2, IMintV2Pair, IMintV2Factory } from "../src/libraries/PikaMintV2.sol";
import { LaunchParams, StairParams, TaxSplit } from "../src/interfaces/IPikaMintLaunch.sol";
import { IV2Pair, IV2Router } from "./PikaMintMarket.fork.t.sol";

/// @notice A contributor that says it pairs the token (`token0`), so the token refuses to send to it: a batch push
///         must skip it, and it must still be able to pull its tokens to another address.
contract VenueContributor {
    address public token0;

    constructor(address token_) {
        token0 = token_;
    }

    function contribute(PikaMintSeed seed, address usdt, uint256 amount, uint256 deadline, bytes calldata sig)
        external
    {
        IERC20(usdt).approve(address(seed), amount);
        seed.contribute(amount, 0, 10_000, deadline, sig);
    }

    function claim(PikaMintSeed seed, address to) external {
        seed.claim(to);
    }
}

/// @notice Seed phase and 登阶门票 against the real PancakeSwap V2 on a BNB Chain mainnet fork. The test contract
///         stands in for OpenFour: Core (its record of each token), the token's vault (receives the supply at
///         creation), the Mint preset's token module (the launch parameters) and migrate module.
/// @dev Skipped without RPC_URL; PIKA_FORK_BLOCK pins a block.
contract PikaMintLaunchForkTest is Test {
    IMintV2Factory constant V2_FACTORY = IMintV2Factory(0xcA143Ce32Fe78f1f7019d7d551a6402fC5350c73);
    IV2Router constant V2_ROUTER = IV2Router(0x10ED43C718714eb63d5aA57B78B54704E256024E);
    address constant USDT = 0x55d398326f99059fF775485246999027B3197955;
    address constant DEAD = 0x000000000000000000000000000000000000dEaD;
    uint256 constant SUPPLY = 1_000_000_000e18;
    uint256 constant PRICE = 1e15; // 0.001 USDT per token

    PikaMintConfig config;
    PikaMintMarket market;
    PikaMintFactory factory;
    PikaMintToken tokenImpl;
    PikaMintRouter router;
    uint256 signerKey = 0xA11CE;
    address platform = makeAddr("platform");
    address treasury = makeAddr("treasuryWallet");
    uint256 constant PRESET = 7_777;

    LaunchParams private pendingParams;
    address private pendingToken;

    function setUp() public {
        string memory rpc = vm.envOr("RPC_URL", string(""));
        vm.skip(bytes(rpc).length == 0);
        uint256 forkBlock = vm.envOr("PIKA_FORK_BLOCK", uint256(0));
        if (forkBlock == 0) vm.createSelectFork(rpc);
        else vm.createSelectFork(rpc, forkBlock);
        // Away from the day boundary (UTC+8), so a test's few hours stay within one day unless it means otherwise.
        vm.warp((block.timestamp / 1 days + 1) * 1 days - 8 hours + 6 hours);

        config = new PikaMintConfig(address(this), vm.addr(signerKey), platform);
        market = new PikaMintMarket(V2_FACTORY);
        PikaMintSeed seedImpl = new PikaMintSeed();
        PikaStairMint stairImpl = new PikaStairMint(market);
        PikaMintTaxSplitter splitterImpl = new PikaMintTaxSplitter(market);
        factory = new PikaMintFactory(
            market, config, USDT, address(this), address(seedImpl), address(stairImpl), address(splitterImpl)
        );
        market.bindFactory(address(factory));
        config.setPreset(PRESET, true);
        router = new PikaMintRouter(market);
        tokenImpl = new PikaMintToken(address(market), address(factory));
        factory.bindTokenImplementation(address(tokenImpl));
    }

    // -----------------------------------------------------------------------------------------------------------
    // Seed phase
    // -----------------------------------------------------------------------------------------------------------

    function test_seed_contributionRules() public {
        (, PikaMintSeed seed) = _launch(_stairParams());
        address a = _funded("a", 1_000e18);
        uint256 until = block.timestamp + 1 hours;
        bytes memory sig = _signSeed(seed, a, until);
        vm.startPrank(a);
        IERC20(USDT).approve(address(seed), type(uint256).max);
        vm.expectRevert(PikaMintSeed.AboveCap.selector);
        seed.contribute(101e18, 0, 10_000, until, sig);
        vm.expectRevert(PikaMintSeed.InvalidAmount.selector);
        seed.contribute(0.5e18, 0, 10_000, until, sig);
        seed.contribute(60e18, 0, 10_000, until, sig);
        seed.contribute(40e18, 0, 10_000, until, sig); // up to the 1% cap in two steps
        vm.expectRevert(PikaMintSeed.AboveCap.selector);
        seed.contribute(1e18, 0, 10_000, until, sig);
        vm.stopPrank();
        assertEq(seed.contributed(a), 100e18);
        assertEq(seed.contributorCount(), 1);
        // The platform's signature is for one wallet, until its deadline (需求 第八节: 种子期认购也要服务端签名).
        address b = _funded("b", 100e18);
        vm.startPrank(b);
        IERC20(USDT).approve(address(seed), type(uint256).max);
        vm.expectRevert(PikaMintSeed.InvalidSignature.selector);
        seed.contribute(10e18, 0, 10_000, until, sig); // a's signature
        bytes memory bSig = _signSeed(seed, b, until);
        vm.expectRevert(PikaMintSeed.InvalidSignature.selector);
        seed.contribute(10e18, 0, 10_000, until + 1, bSig); // another deadline than signed
        vm.warp(until + 1);
        vm.expectRevert(PikaMintSeed.Expired.selector);
        seed.contribute(10e18, 0, 10_000, until, bSig);
        vm.stopPrank();
        // Another signer cannot sign for the platform; the platform can change its signer.
        bytes memory forged = _signSeedWith(0xB0B, seed, b, block.timestamp + 1 hours);
        vm.prank(b);
        vm.expectRevert(PikaMintSeed.InvalidSignature.selector);
        seed.contribute(10e18, 0, 10_000, block.timestamp + 1 hours, forged);
        config.setSigner(vm.addr(0xB0B));
        vm.prank(b);
        seed.contribute(10e18, 0, 10_000, block.timestamp + 1 hours, forged);
        config.setSigner(vm.addr(signerKey));
        vm.warp(seed.deadline());
        bSig = _signSeed(seed, b, block.timestamp + 1 hours);
        vm.prank(b);
        vm.expectRevert(PikaMintSeed.SeedClosed.selector);
        seed.contribute(10e18, 0, 10_000, block.timestamp + 1 hours, bSig);
    }

    /// @dev 先到先得 (需求 规则 8): the last contribution takes only what is left of the target; then the seed is full.
    function test_seed_lastContributionFilledPartly() public {
        (, PikaMintSeed seed) = _launch(_stairParams());
        _contributeMany(seed, 99, 100e18); // 9,900
        address x = _contribute(seed, "x", 40e18); // 9,940
        address y = _funded("y", 100e18);
        uint256 until = block.timestamp + 1 hours;
        bytes memory sig = _signSeed(seed, y, until);
        vm.startPrank(y);
        IERC20(USDT).approve(address(seed), 100e18);
        uint256 taken = seed.contribute(100e18, 0, 10_000, until, sig);
        vm.stopPrank();
        assertEq(taken, 60e18, "only the 60 left");
        assertEq(IERC20(USDT).balanceOf(y), 40e18, "the rest never left the wallet");
        assertEq(seed.contributed(y), 60e18);
        assertEq(seed.contributed(x), 40e18);
        assertEq(seed.totalRaised(), 10_000e18);
        assertTrue(seed.canOpen(), "full: opens at once");
        address z = _funded("z", 100e18);
        sig = _signSeed(seed, z, until);
        vm.startPrank(z);
        IERC20(USDT).approve(address(seed), 100e18);
        vm.expectRevert(PikaMintSeed.SeedFull.selector);
        seed.contribute(10e18, 0, 10_000, until, sig);
        vm.stopPrank();
    }

    /// @dev 允许超募 (需求 规则 8): contributions until the deadline with no total cap; everyone filled at
    ///      target ÷ total, the rest back with the tokens; the treasury split counts only what was filled.
    function test_seed_oversubscribed_proRata_refundsTheRest() public {
        LaunchParams memory p = _stairParams();
        p.oversubscribe = true;
        (PikaMintToken token, PikaMintSeed seed) = _launch(p);
        address[] memory users = _contributeMany(seed, 150, 100e18); // 15,000: 1.5x
        VenueContributor odd = new VenueContributor(address(token));
        deal(USDT, address(odd), 100e18);
        uint256 until = block.timestamp + 1 hours;
        odd.contribute(seed, USDT, 100e18, until, _signSeed(seed, address(odd), until)); // 15,100
        assertEq(seed.totalRaised(), 15_100e18);
        assertFalse(seed.canOpen(), "full or not, only the deadline ends it");
        vm.warp(seed.deadline());
        assertTrue(seed.canOpen());
        seed.open();
        assertEq(seed.filled(), 10_000e18);
        // The treasury share counts the 10,000 filled (a few wei less for rounding), not the 15,100 raised.
        assertApproxEqAbs(IERC20(USDT).balanceOf(platform), 400e18, 1e6, "20% of the 2,000 treasury share");
        assertApproxEqAbs(IERC20(USDT).balanceOf(treasury), 1_600e18, 1e9);
        uint256 each = 100e18 * uint256(10_000e18) / 15_100e18;
        assertEq(seed.filledOf(users[0]), each);
        assertEq(seed.unfilledOf(users[0]), 100e18 - each);
        assertEq(seed.tokensFor(users[0]), each * 1e18 / PRICE);
        // Everyone owed their unfilled USDT: the seed holds enough for all of it.
        assertGe(IERC20(USDT).balanceOf(address(seed)), 151 * (100e18 - each));

        seed.distribute(100);
        seed.distribute(100);
        assertEq(token.balanceOf(users[149]), each * 1e18 / PRICE, "tokens for the filled part");
        assertEq(IERC20(USDT).balanceOf(users[149]), 100e18 - each, "the rest back");
        // The venue contract: its tokens are refused, its USDT comes back; it claims its tokens elsewhere.
        assertEq(IERC20(USDT).balanceOf(address(odd)), 100e18 - each, "the USDT part pushed");
        assertEq(token.balanceOf(address(odd)), 0);
        assertFalse(seed.settled(address(odd)));
        address to = makeAddr("oddOwner");
        odd.claim(seed, to);
        assertEq(token.balanceOf(to), each * 1e18 / PRICE);
        assertEq(IERC20(USDT).balanceOf(to), 0, "the USDT part was already paid");
        assertEq(seed.settledCount(), 151);
        // The rounding dust goes on to the Mint contract: the seed ends empty.
        seed.burnDust();
        assertEq(IERC20(USDT).balanceOf(address(seed)), 0);
        assertEq(token.balanceOf(address(seed)), 0);
        assertLt(IERC20(USDT).balanceOf(factory.stairOf(address(token))), 1e12, "only wei of dust");
    }

    /// @dev 允许超募 between the threshold and the target: everyone filled in full, nothing back.
    function test_seed_oversubscribeBelowTarget_fillsInFull() public {
        LaunchParams memory p = _stairParams();
        p.oversubscribe = true;
        (PikaMintToken token, PikaMintSeed seed) = _launch(p);
        address[] memory users = _contributeMany(seed, 50, 100e18); // 5,000
        vm.warp(seed.deadline());
        seed.open();
        assertEq(seed.filled(), 5_000e18);
        assertEq(seed.unfilledOf(users[0]), 0);
        seed.distribute(50);
        assertEq(token.balanceOf(users[0]), 100_000e18);
        assertEq(IERC20(USDT).balanceOf(users[0]), 0);
        assertEq(IERC20(USDT).balanceOf(address(seed)), 0);
    }

    function test_seed_fullTarget_opens_splitsFunds_pushesTokens() public {
        (PikaMintToken token, PikaMintSeed seed) = _launch(_stairParams());
        address[] memory users = _contributeMany(seed, 100, 100e18);
        assertTrue(seed.canOpen(), "full: opens before the deadline");
        assertEq(IERC20(USDT).balanceOf(address(seed)), 10_000e18);

        seed.open();
        assertEq(uint256(seed.status()), uint256(PikaMintSeed.Status.Opened));
        assertEq(IERC20(USDT).balanceOf(platform), 400e18, "20% of the 2,000 treasury share");
        assertApproxEqAbs(IERC20(USDT).balanceOf(treasury), 1_600e18, 1e6, "80% (plus the pool's rounding dust)");
        assertEq(IERC20(USDT).balanceOf(address(seed)), 0, "the seed keeps no USDT");
        IV2Pair pair = IV2Pair(seed.pair());
        assertEq(V2_FACTORY.getPair(address(token), USDT), address(pair), "PancakeSwap's own pair");
        assertEq(pair.balanceOf(DEAD), seed.openingLiquidity(), "the opening LP tokens in 0xdead");
        assertEq(pair.balanceOf(address(seed)), 0);
        assertEq(token.balanceOf(address(seed)), 10_000_000e18, "exactly the contributors' tokens");
        // R28-30: 登阶门票 mints on demand: the rest of the 1B is burned into the Mint contract's allowance.
        assertApproxEqAbs(token.totalSupply(), 18_000_000e18, 1e6, "only the contributors' and the pool's tokens exist");
        address stair = factory.stairOf(address(token));
        assertEq(token.balanceOf(stair), 0, "no pre-minted reserve");
        assertEq(token.mintable() + token.totalSupply(), SUPPLY, "the allowance makes up the 1B");
        assertApproxEqAbs(PikaStairMint(stair).reserve(), 982_000_000e18, 1e6, "the reserve is the allowance");
        assertEq(market.spotPriceE18(address(token)), PRICE, "pool at the open price");
        assertTrue(factory.stairOf(address(token)) != address(0));

        uint256 done = seed.distribute(60);
        done += seed.distribute(60);
        assertEq(done, 100);
        for (uint256 i; i < users.length; ++i) {
            assertEq(token.balanceOf(users[i]), 100_000e18, "100 USDT at 0.001");
        }
        seed.burnDust();
        assertEq(token.balanceOf(address(seed)), 0);
        assertEq(token.mintable() + token.totalSupply(), SUPPLY, "the dust joins the allowance");
    }

    function test_seed_thresholdAfterDeadline_opens() public {
        (, PikaMintSeed seed) = _launch(_stairParams());
        _contributeMany(seed, 40, 100e18); // 4,000 ≥ 3,000 threshold
        assertFalse(seed.canOpen(), "not before the deadline");
        vm.warp(seed.deadline());
        assertTrue(seed.canOpen());
        assertFalse(seed.refundable());
        seed.open();
        assertEq(IERC20(USDT).balanceOf(platform), 160e18);
        assertApproxEqAbs(IERC20(USDT).balanceOf(treasury), 640e18, 1e6);
    }

    function test_seed_belowThreshold_refundsInFull() public {
        (PikaMintToken token, PikaMintSeed seed) = _launch(_stairParams());
        address[] memory users = _contributeMany(seed, 20, 100e18); // 2,000 < 3,000
        vm.warp(seed.deadline());
        assertFalse(seed.canOpen());
        assertTrue(seed.refundable());
        seed.startRefunds();
        assertEq(token.balanceOf(address(seed)), 0, "the supply is burned");
        seed.distribute(100);
        for (uint256 i; i < users.length; ++i) {
            assertEq(IERC20(USDT).balanceOf(users[i]), 100e18, "every contribution back in full");
        }
        assertEq(IERC20(USDT).balanceOf(address(seed)), 0);
        vm.expectRevert(PikaMintSeed.NotOpenable.selector);
        seed.open();
    }

    function test_seed_noOpeningWithinGrace_refunds() public {
        (, PikaMintSeed seed) = _launch(_stairParams());
        address[] memory users = _contributeMany(seed, 40, 100e18); // threshold met, but nobody opens
        vm.warp(uint256(seed.deadline()) + seed.OPEN_GRACE());
        assertFalse(seed.canOpen(), "too late to open");
        assertTrue(seed.refundable());
        vm.prank(users[3]);
        seed.claim(users[3]); // starts the refunds and pulls its own
        assertEq(IERC20(USDT).balanceOf(users[3]), 100e18);
        assertEq(uint256(seed.status()), uint256(PikaMintSeed.Status.Refunding));
    }

    function test_seed_pushSkipsRecipientThatCannotReceive_itPullsLater() public {
        (PikaMintToken token, PikaMintSeed seed) = _launch(_stairParams());
        VenueContributor odd = new VenueContributor(address(token));
        deal(USDT, address(odd), 100e18);
        uint256 until = block.timestamp + 1 hours;
        odd.contribute(seed, USDT, 100e18, until, _signSeed(seed, address(odd), until));
        address[] memory users = _contributeMany(seed, 99, 100e18);
        seed.open();
        seed.distribute(200);
        assertEq(token.balanceOf(address(odd)), 0, "skipped: the token refuses a venue");
        assertFalse(seed.settled(address(odd)));
        assertEq(token.balanceOf(users[98]), 100_000e18, "the others are not held up");
        address to = makeAddr("oddOwner");
        odd.claim(seed, to);
        assertEq(token.balanceOf(to), 100_000e18);
        seed.burnDust();
    }

    function test_plainMint_allToPool_unguarded() public {
        LaunchParams memory p = _plainParams(0);
        assertEq(p.openPriceE18, 0.00002e18, "treasury 0%: 10,000 x 2 / 1B");
        (PikaMintToken token, PikaMintSeed seed) = _launch(p);
        _contributeMany(seed, 100, 100e18);
        seed.open();
        assertEq(IERC20(USDT).balanceOf(platform), 0, "treasury 0%: no platform income");
        assertEq(factory.stairOf(address(token)), address(0));
        assertFalse(token.guarded());
        assertEq(token.stair(), address(0));
        assertEq(token.totalSupply(), SUPPLY, "nothing minted, nothing burned");
        assertEq(token.balanceOf(address(seed)), 500_000_000e18, "minters: 500M");
        assertApproxEqAbs(token.balanceOf(seed.pair()), 500_000_000e18, 1e6, "pool: 500M");
        assertLt(token.balanceOf(DEAD), 1e6, "R28-29: a full raise hands out the whole 1B");
        assertEq(market.spotPriceE18(address(token)), p.openPriceE18, "pool at the Mint price");
    }

    /// @dev R28-29: the plain price follows the treasury share (anything else is refused); a raise short of the
    ///      target opens at the threshold and sends the unsold part to 0xdead.
    function test_plainMint_priceFixed_shortRaiseBurnsUnsold() public {
        assertEq(factory.plainPriceE18(10_000e18, 2000), 0.000018e18);
        assertEq(factory.plainPriceE18(10_000e18, 3000), 0.000017e18);
        LaunchParams memory p = _plainParams(2000);
        p.openPriceE18 += 1;
        vm.expectRevert(abi.encodeWithSelector(PikaMintFactory.InvalidLaunch.selector, "price"));
        factory.validateLaunch(p);
        p.openPriceE18 = PRICE; // the old 0.001
        vm.expectRevert(abi.encodeWithSelector(PikaMintFactory.InvalidLaunch.selector, "price"));
        factory.validateLaunch(p);
        p = _plainParams(2000);
        p.thresholdBps = 6000;
        (PikaMintToken token, PikaMintSeed seed) = _launch(p);
        address[] memory users = _contributeMany(seed, 60, 100e18); // 6,000 of 10,000
        vm.warp(seed.deadline());
        seed.open();
        // users 6,000 / 0.000018 ≈ 333.33M, pool 4,800 / 0.000018 ≈ 266.67M, 400M to 0xdead.
        assertApproxEqAbs(token.balanceOf(address(seed)), 333_333_333.333333e18, 1e18);
        assertApproxEqAbs(token.balanceOf(seed.pair()), 266_666_666.666666e18, 1e18);
        assertApproxEqAbs(token.balanceOf(DEAD), 400_000_000e18, 1e18, "the unsold 40% to 0xdead");
        assertEq(token.totalSupply(), SUPPLY);
        seed.distribute(100);
        assertApproxEqAbs(token.balanceOf(users[0]), 5_555_555.555555e18, 1e18, "100 USDT at 0.000018");
        seed.burnDust();
        assertEq(token.balanceOf(address(seed)), 0);
    }

    /// @dev R28-29: a full plain raise at 20% hands out the whole 1B, and an opening still works when the creation's
    ///      first buy took a few tokens (the pool gets what is left).
    function test_plainMint_fullRaise_withCreationTokensTaken() public {
        LaunchParams memory p = _plainParams(2000);
        PikaMintToken token = _newToken();
        token.transfer(address(factory), SUPPLY - 1e15); // the creation's first buy kept 0.001 tokens
        pendingParams = p;
        pendingToken = address(token);
        PikaMintSeed seed = PikaMintSeed(factory.createLaunch(address(token)));
        _contributeMany(seed, 100, 100e18);
        seed.open();
        assertApproxEqAbs(token.balanceOf(address(seed)), 555_555_555.555555e18, 1e18, "minters: about 555.56M");
        assertApproxEqAbs(token.balanceOf(seed.pair()), 444_444_444.444444e18, 1e18, "pool: about 444.44M");
        assertLt(token.balanceOf(DEAD), 1e6, "nothing left to burn");
        assertGe(market.spotPriceE18(address(token)), p.openPriceE18, "a hair above the Mint price at most");
        assertApproxEqRel(market.spotPriceE18(address(token)), p.openPriceE18, 1e9);
    }

    // -----------------------------------------------------------------------------------------------------------
    // 阶梯式门票
    // -----------------------------------------------------------------------------------------------------------

    function test_stair_mint_splitsPayment_paysTokens_addsDeadLiquidity() public {
        (PikaMintToken token, PikaStairMint stair) = _opened(_stairParams());
        (uint256 quota,) = stair.dayQuota(market.today());
        assertEq(quota, 70, "30 + 8,000 x 5% / 10");
        address u = _funded("minter", 1_000e18);
        IV2Pair pair = IV2Pair(stair.pair());
        uint256 deadBefore = pair.balanceOf(DEAD);
        uint256 reserveBefore = stair.reserve();
        uint256 supplyBefore = token.totalSupply();
        uint256 ownBefore = stair.ownLiquidity();
        assertEq(ownBefore, deadBefore, "at first the launch's liquidity is the opening's alone");

        uint256 out = _mint(stair, u, 1, 10);
        assertEq(IERC20(USDT).balanceOf(platform), 400e18 + 0.4e18, "platform: 20% of the 2 USDT treasury share");
        assertApproxEqAbs(IERC20(USDT).balanceOf(treasury), 1_600e18 + 1.6e18, 1e6);
        uint256 exec = stair.spotPriceE18();
        assertApproxEqRel(out, 10e18 * 1e18 / exec, 1e12, "ticket price / execution price");
        assertEq(token.balanceOf(u), out);
        assertGt(exec, PRICE, "alpha bought: the price rose");
        assertGt(pair.balanceOf(DEAD), deadBefore, "the Mint's LP tokens in 0xdead");
        assertEq(stair.ownLiquidity() - ownBefore, pair.balanceOf(DEAD) - deadBefore, "counted");
        assertEq(pair.balanceOf(address(stair)), 0);
        assertLt(IERC20(USDT).balanceOf(address(stair)), 1e15, "only rounding dust");
        assertEq(token.balanceOf(address(stair)), 0, "nothing kept");
        assertEq(token.totalSupply() - supplyBefore, reserveBefore - stair.reserve(), "R28-30: minted from the allowance");
        assertLt(stair.reserve(), reserveBefore - out + 1, "the allowance paid the buyer (and the liquidity)");
        assertEq(token.totalSupply() + token.mintable(), SUPPLY, "never beyond 1B");
        assertEq(token.balanceOf(factory.splitterOf(address(token))), 0, "the Mint contract trades tax-free");
    }

    /// @dev 需求 第八节: the day's quota counts the quote in the launch's own liquidity, not in anyone else's.
    function test_stair_dayQuotaCountsOwnLiquidityOnly() public {
        (PikaMintToken token, PikaStairMint stair) = _opened(_stairParams());
        uint256 ownBefore = stair.ownLiquidity();
        // Someone else adds as much liquidity again: the pair's grows, the launch's own does not.
        address lp = _funded("other-lp", 8_000e18);
        _takeFromSeed(token, lp, 8_200_000e18); // the token side of an add pays the sell tax
        IV2Pair pair = IV2Pair(stair.pair());
        vm.startPrank(lp);
        token.approve(address(V2_ROUTER), type(uint256).max);
        IERC20(USDT).approve(address(V2_ROUTER), type(uint256).max);
        V2_ROUTER.addLiquidity(address(token), USDT, 8_200_000e18, 8_000e18, 0, 0, lp, block.timestamp);
        vm.stopPrank();
        assertGt(pair.totalSupply(), ownBefore * 3 / 2);
        assertEq(stair.ownLiquidity(), ownBefore);
        vm.warp(block.timestamp + 1 days);
        (uint256 quota,) = stair.dayQuota(market.today());
        assertApproxEqAbs(quota, 70, 1, "still 30 + 8,000 x 5% / 10");
    }

    /// @dev 需求 第八节: the Mint ends early once the reserve cannot cover another ticket.
    function test_stair_endsWhenReserveRunsOut() public {
        (PikaMintToken token, PikaStairMint stair) = _opened(_stairParams());
        assertFalse(stair.exhausted());
        assertFalse(stair.ended());
        uint256 left = stair.reserve();
        vm.prank(address(stair));
        token.stairMint(DEAD, left - 1_000e18); // as if the allowance had been spent down to 1,000 tokens
        // Only the Mint contract mints, and never beyond its allowance.
        vm.expectRevert(PikaMintToken.Unauthorized.selector);
        token.stairMint(address(this), 1);
        vm.prank(address(stair));
        vm.expectRevert(PikaMintToken.AboveMintable.selector);
        token.stairMint(DEAD, 1_000e18 + 1);
        vm.expectRevert(PikaMintToken.Unauthorized.selector);
        token.retire(0);
        assertTrue(stair.exhausted());
        assertTrue(stair.ended());
        address u = _funded("u", 1_000e18);
        bytes memory sig = _sign(stair, u, market.today(), 10, address(0));
        _approve(stair, u);
        vm.prank(u);
        vm.expectRevert(PikaStairMint.ReserveExhausted.selector);
        stair.mint(1, 10, address(0), sig, type(uint256).max, 0, block.timestamp);
    }

    function test_stair_quotasAndSignature() public {
        (, PikaStairMint stair) = _opened(_stairParams());
        address u = _funded("u", 10_000e18);
        uint256 day = market.today();
        bytes memory sig = _sign(stair, u, day, 10, address(0));
        _approve(stair, u);
        vm.prank(u);
        vm.expectRevert(PikaStairMint.PersonalQuota.selector);
        stair.mint(11, 10, address(0), sig, type(uint256).max, 0, block.timestamp);
        // A signature for another wallet, another day or another limit does not pass.
        vm.prank(u);
        vm.expectRevert(PikaStairMint.InvalidSignature.selector);
        stair.mint(1, 11, address(0), sig, type(uint256).max, 0, block.timestamp);
        bytes memory other = _sign(stair, u, day + 1, 10, address(0));
        vm.prank(u);
        vm.expectRevert(PikaStairMint.InvalidSignature.selector);
        stair.mint(1, 10, address(0), other, type(uint256).max, 0, block.timestamp);
        // The day's global quota (70): seven wallets take 10 each, the eighth is refused.
        for (uint256 i; i < 7; ++i) {
            address w = _funded(string.concat("w", vm.toString(i)), 1_000e18);
            _mint(stair, w, 10, 10);
        }
        address late = _funded("late", 1_000e18);
        bytes memory lateSig = _sign(stair, late, day, 10, address(0));
        _approve(stair, late);
        vm.prank(late);
        vm.expectRevert(PikaStairMint.DailyQuota.selector);
        stair.mint(1, 10, address(0), lateSig, type(uint256).max, 0, block.timestamp);
    }

    function test_stair_walletCap() public {
        LaunchParams memory p = _stairParams();
        p.stairParams.walletCap = 10;
        (, PikaStairMint stair) = _opened(p);
        address u = _funded("u", 10_000e18);
        _mint(stair, u, 6, 20);
        vm.warp(block.timestamp + 1 days);
        bytes memory sig = _sign(stair, u, market.today(), 20, address(0));
        vm.prank(u);
        vm.expectRevert(PikaStairMint.WalletCap.selector);
        stair.mint(5, 20, address(0), sig, type(uint256).max, 0, block.timestamp);
        vm.prank(u);
        stair.mint(4, 20, address(0), sig, type(uint256).max, 0, block.timestamp);
        assertEq(stair.walletTickets(u), 10);
    }

    function test_stair_belowFloorStillMints_pausedAfterSharpDrop() public {
        (PikaMintToken token, PikaStairMint stair) = _opened(_stairParams());
        address seller = makeAddr("seller");
        _takeFromSeed(token, seller, 300_000e18);
        // A dump below the opening price (the round's floor). Once the TWAP caught up, a price below the floor no
        // longer pauses (R23-22): Mint goes on, at the floor price.
        _urSell(token, stair, seller, 300_000e18);
        assertLt(stair.spotPriceE18(), stair.floorPriceE18(), "below the floor");
        address u = _funded("u", 1_000e18);
        bytes memory sig = _sign(stair, u, market.today(), 10, address(0));
        _approve(stair, u);
        vm.warp(block.timestamp + 11 minutes);
        assertLt(stair.spotPriceE18(), stair.floorPriceE18(), "still below the floor");
        assertFalse(stair.paused(), "below the floor alone does not pause");
        uint256 floor = stair.floorPriceE18();
        uint256 price = stair.ticketPrice();
        vm.prank(u);
        uint256 out = stair.mint(1, 10, address(0), sig, type(uint256).max, 0, block.timestamp);
        assertApproxEqRel(out, price * 1e18 / floor, 1e15, "priced at the floor, not the lower market price");
        // Lift the price well above the floor, let the TWAP settle, then a 5% drop pauses until the TWAP catches up.
        address buyer = _funded("buyer", 10_000e18);
        _urBuy(stair, buyer, 800e18);
        vm.warp(block.timestamp + 15 minutes);
        assertFalse(stair.paused(), "above floor, at the TWAP");
        _takeFromSeed(token, seller, 250_000e18);
        _urSell(token, stair, seller, 250_000e18);
        assertGt(stair.spotPriceE18(), stair.floorPriceE18(), "still above the floor");
        assertTrue(stair.paused(), "more than 3% under the 10-minute TWAP");
        vm.warp(block.timestamp + 11 minutes);
        assertFalse(stair.paused(), "the TWAP caught up");
    }

    function test_stair_alphaStopsAtLimit_restGoesToPool() public {
        (, PikaStairMint stair) = _opened(_stairParams());
        // Push the price to today's limit first.
        _buyToLimit(stair.token());
        assertEq(market.quoteToLimit(stair.token()), 0);
        address u = _funded("u", 1_000e18);
        uint256 spotBefore = stair.spotPriceE18();
        uint256 ownBefore = stair.ownLiquidity();
        uint256 out = _mint(stair, u, 5, 10);
        assertApproxEqRel(stair.spotPriceE18(), spotBefore, 1e9, "no alpha at the limit: the price did not move");
        assertApproxEqRel(out, 50e18 * 1e18 / spotBefore, 1e9);
        assertGt(stair.ownLiquidity(), ownBefore, "the whole pool share went into liquidity");
    }

    /// @dev α buys only as far as the limit: close below it, part of α is spent and the rest joins the liquidity.
    function test_stair_alphaBuysUpToTheLimitOnly() public {
        (, PikaStairMint stair) = _opened(_stairParams());
        address token = stair.token();
        // Leave about 1 USDT of room under the limit.
        uint256 room = market.quoteToLimit(token);
        address w = _funded("w", room);
        vm.startPrank(w);
        IERC20(USDT).approve(address(router), type(uint256).max);
        router.buy(token, room - 1e18, 0, w, block.timestamp);
        vm.stopPrank();
        assertApproxEqAbs(market.quoteToLimit(token), 1e18, 1e16);
        address u = _funded("u", 1_000e18);
        _mint(stair, u, 5, 10); // alpha would be 12 USDT
        assertLe(stair.spotPriceE18(), market.limitPriceE18(token));
        assertApproxEqRel(stair.spotPriceE18(), market.limitPriceE18(token), 1e9, "filled to the limit, not past it");
    }

    function test_stair_roundsAdvance_floorRisesAndDecays() public {
        LaunchParams memory p = _stairParams();
        p.stairParams.ticketsPerRound = 100; // the fewest a round may have
        p.stairParams.baseTickets = 1000;
        p.stairParams.walletCap = 1000;
        (, PikaStairMint stair) = _opened(p);
        address u = _funded("u", 10_000e18);
        uint256 cost = stair.costOf(125);
        assertEq(cost, 100 * 10e18 + 25 * 11e18, "100 at 10 USDT, 25 at 11 USDT");
        uint256 usdtBefore = IERC20(USDT).balanceOf(u);
        _mint(stair, u, 125, 130);
        assertEq(usdtBefore - IERC20(USDT).balanceOf(u), cost);
        assertEq(stair.round(), 2);
        assertEq(stair.ticketPrice(), 11e18);
        assertEq(stair.floorTier(), 1);
        assertEq(stair.floorPriceE18(), PRICE * 105 / 100, "floor +5%");
        vm.warp(block.timestamp + 30 days);
        assertEq(stair.floorTier(), 0, "30 days without a new round: one step down");
        assertEq(stair.floorPriceE18(), PRICE, "never below the opening price");
        assertEq(stair.ticketPrice(), 11e18, "the ticket price never falls");
    }

    /// @dev Review 2026-12-05 M1: a round filled by others while a Mint waits raises its payment; the larger payment
    ///      also delivers more tokens, so only `maxCost` holds the caller to the quoted amount.
    function test_stair_maxCostCapsThePayment() public {
        LaunchParams memory p = _stairParams();
        p.stairParams.ticketsPerRound = 100;
        p.stairParams.baseTickets = 1000;
        p.stairParams.walletCap = 1000;
        (, PikaStairMint stair) = _opened(p);
        address other = _funded("other", 10_000e18);
        address u = _funded("u", 1_000e18);
        _mint(stair, other, 99, 1000);
        uint256 quoted = stair.costOf(1);
        assertEq(quoted, 10e18);
        uint256 minOut = quoted * 1e18 / stair.spotPriceE18() * 90 / 100;
        // Someone else takes the round's last ticket first.
        _mint(stair, other, 1, 1000);
        assertEq(stair.costOf(1), 11e18, "the next round costs 10% more");

        bytes memory sig = _sign(stair, u, market.today(), 1000, address(0));
        _approve(stair, u); // an allowance beyond the quote
        vm.prank(u);
        vm.expectRevert(abi.encodeWithSelector(PikaStairMint.CostExceeded.selector, 11e18, quoted));
        stair.mint(1, 1000, address(0), sig, quoted, minOut, block.timestamp);
        assertEq(IERC20(USDT).balanceOf(u), 1_000e18, "nothing was taken");
        assertEq(stair.walletTickets(u), 0);
        assertEq(stair.round(), 2);
        assertEq(stair.soldInRound(), 0, "the refused ticket is not counted");

        // A cap at the new price goes through, at exactly that price.
        vm.prank(u);
        stair.mint(1, 1000, address(0), sig, 11e18, minOut, block.timestamp);
        assertEq(IERC20(USDT).balanceOf(u), 1_000e18 - 11e18);
        assertEq(stair.walletTickets(u), 1);
    }

    function test_stair_closesAfterDay360_slippageGuard() public {
        (PikaMintToken token, PikaStairMint stair) = _opened(_stairParams());
        address u = _funded("u", 1_000e18);
        bytes memory sig = _sign(stair, u, market.today(), 10, address(0));
        _approve(stair, u);
        vm.prank(u);
        vm.expectPartialRevert(PikaStairMint.Slippage.selector);
        stair.mint(1, 10, address(0), sig, type(uint256).max, 1_000_000e18, block.timestamp);
        vm.expectRevert(PikaStairMint.InvalidState.selector);
        stair.finish(); // not before day 361
        vm.warp(stair.endTs());
        sig = _sign(stair, u, market.today(), 10, address(0));
        vm.prank(u);
        vm.expectRevert(PikaStairMint.MintClosed.selector);
        stair.mint(1, 10, address(0), sig, type(uint256).max, 0, block.timestamp);
        assertFalse(token.guarded(), "day 361: the guard is over too");
        // R28-30: the allowance left is void from day 361 (nothing to send to 0xdead); `finish` sends on only what
        // is held here, once.
        assertEq(stair.reserve(), 0);
        assertEq(token.mintable(), 0);
        vm.prank(address(stair));
        vm.expectRevert(PikaMintToken.Unauthorized.selector);
        token.stairMint(DEAD, 1);
        uint256 supply = token.totalSupply();
        (uint256 sent,) = stair.finish();
        assertEq(sent, 0);
        assertEq(token.totalSupply(), supply);
        assertLt(supply, SUPPLY, "the on-chain supply is what was minted");
        vm.expectRevert(PikaStairMint.InvalidState.selector);
        stair.finish();
    }

    // -----------------------------------------------------------------------------------------------------------
    // 资金分配: the tax splitter
    // -----------------------------------------------------------------------------------------------------------

    /// @dev The tax and the platform fee arrive in the token; `settle` burns the burn share and sells the rest for
    ///      USDT: the fee to the platform, the project share to the launch's wallet.
    function test_tax_settle_burnsAndSellsForUsdt() public {
        (PikaMintToken token, PikaStairMint stair) = _opened(_stairParams()); // burn 50% / project 50%
        PikaMintTaxSplitter sp = PikaMintTaxSplitter(factory.splitterOf(address(token)));
        assertEq(token.holderBook(), address(0), "no dividend share: no book");
        assertTrue(token.isPlatformAccount(address(sp)));
        address u = _funded("trader", 1_000e18);
        _urBuy(stair, u, 100e18);
        (uint256 tax, uint256 fee) = sp.unsettled();
        assertEq(token.balanceOf(address(sp)), tax + fee, "1% buy tax and 0.3% platform fee, in the token");
        assertApproxEqRel(tax, fee * 100 / 30, 1e12);

        uint256 supplyBefore = token.totalSupply();
        uint256 treasuryBefore = IERC20(USDT).balanceOf(treasury);
        uint256 platformBefore = IERC20(USDT).balanceOf(platform);
        uint256 g = gasleft();
        (uint256 sold, uint256 quoteOut) = sp.settle();
        emit log_named_uint("settle gas (burn + sale + two payments)", g - gasleft());
        uint256 burned = tax / 2;
        assertEq(supplyBefore - token.totalSupply(), burned, "the burn share is burned as it is");
        assertEq(sold, fee + tax - burned, "the fee and the project share are sold");
        uint256 toPlatform = IERC20(USDT).balanceOf(platform) - platformBefore;
        uint256 toProject = IERC20(USDT).balanceOf(treasury) - treasuryBefore;
        assertEq(toPlatform + toProject, quoteOut, "all of the sale paid out at once");
        assertApproxEqRel(toPlatform, quoteOut * fee / sold, 1e9, "in the proportions of the tokens sold");
        // 100 USDT bought about 97,800 tokens; 0.3% of them sell for about 0.3 USDT, half of 1% for about 0.5.
        assertApproxEqRel(toPlatform, 0.3e18, 0.03e18);
        assertApproxEqRel(toProject, 0.5e18, 0.03e18);
        assertEq(token.balanceOf(address(sp)), 0);
        assertEq(IERC20(USDT).balanceOf(address(sp)), 0);
        (tax, fee) = sp.unsettled();
        assertEq(tax + fee, 0);
        (sold,) = sp.settle();
        assertEq(sold, 0, "nothing more to settle");
    }

    /// @dev Nothing is sold into a falling price (more than 2% under the 10-minute average), and one call sells at
    ///      most 0.5% of the pair's tokens.
    function test_tax_settle_waitsOutAFall_andSellsLittleAtATime() public {
        LaunchParams memory p = _stairParams();
        p.taxSplit = TaxSplit({ dividendBps: 0, burnBps: 0, liquidityBps: 0, projectBps: 10_000, minHoldingTokens: 0, dividendInToken: false });
        (PikaMintToken token, PikaStairMint stair) = _opened(p);
        PikaMintTaxSplitter sp = PikaMintTaxSplitter(factory.splitterOf(address(token)));
        vm.warp(block.timestamp + 20 minutes);
        // Sales worth 3,000,000 tokens leave 2.3% of them with the splitter: more than 0.5% of the pair's tokens.
        for (uint256 i; i < 30; ++i) {
            _urSell(token, stair, PikaMintSeed(factory.seedOf(address(token))).contributors(i), 100_000e18);
        }
        (uint256 tax, uint256 fee) = sp.unsettled();
        assertEq(tax + fee, 3_000_000e18 * 230 / 10_000);
        (uint256 sold,) = sp.settle();
        assertEq(sold, 0, "the price is far under its 10-minute average: wait");
        vm.warp(block.timestamp + 20 minutes); // the average catches up
        (uint256 pairTokens,) = PikaMintV2.reserves(IMintV2Pair(stair.pair()), stair.tokenIs0());
        (sold,) = sp.settle();
        assertApproxEqAbs(sold, pairTokens * 50 / 10_000, 1e6, "0.5% of the pair's tokens at most");
        (uint256 taxLeft, uint256 feeLeft) = sp.unsettled();
        assertApproxEqAbs(taxLeft + feeLeft, tax + fee - sold, 1e6, "the rest waits");
        vm.warp(block.timestamp + 20 minutes);
        (sold,) = sp.settle();
        assertGt(sold, 0);
    }

    function test_tax_dividends_timeWeighted_minHolding_claims() public {
        LaunchParams memory p = _stairParams();
        p.taxSplit =
            TaxSplit({ dividendBps: 5000, burnBps: 0, liquidityBps: 0, projectBps: 5000, minHoldingTokens: 50_000, dividendInToken: false });
        (PikaMintToken token,) = _opened(p);
        PikaMintTaxSplitter sp = PikaMintTaxSplitter(factory.splitterOf(address(token)));
        assertEq(token.holderBook(), address(sp));
        PikaMintSeed seed = PikaMintSeed(factory.seedOf(address(token)));
        assertEq(sp.totalShares(), 10_000_000e18, "100 contributors x 100k");
        address c0 = seed.contributors(0);
        address c1 = seed.contributors(1);
        address c50 = seed.contributors(50);
        address small = makeAddr("small");
        vm.prank(c0);
        token.transfer(small, 60_000e18); // c0 keeps 40k: below the 50k minimum
        assertEq(sp.shares(c0), 0);
        assertEq(sp.shares(small), 60_000e18);

        // A contract holder (not a venue): it earns, but the keeper's push skips it.
        address holder = address(new PikaMintRouter(market)); // any contract that is not a pool
        address c3 = seed.contributors(3);
        vm.prank(c3);
        token.transfer(address(holder), 100_000e18);
        assertEq(sp.shares(address(holder)), 100_000e18);

        // Tax income: a trade's tax, settled into USDT.
        _swap(_funded("trader", 1_000e18), USDT, address(token), 500e18);
        sp.settle();
        uint256 booked = sp.dividendHeld();
        assertApproxEqRel(booked, 2.5e18, 0.1e18, "half of the 1% tax on 500 USDT, less the pair's fee and the impact");
        uint256 total = sp.totalShares();
        vm.warp(block.timestamp + 1 days - 1 minutes);
        // A late holder: c50's tokens move to `late` for the last minute only.
        address late = makeAddr("late");
        vm.prank(c50);
        token.transfer(late, 100_000e18);
        vm.warp(block.timestamp + 1 minutes);

        uint256 due = sp.pending(c1);
        assertApproxEqRel(due, booked * 100_000e18 / total, 1e12, "a full day: its share of the booking");
        assertEq(sp.pending(c0), 0, "below the minimum: nothing");
        assertLt(sp.pending(late), due / 1000, "a minute's worth only");
        vm.prank(c1);
        sp.claim(c1);
        assertEq(IERC20(USDT).balanceOf(c1), due);

        _checkPush(token, sp, seed, address(holder), due);
    }

    /// @dev The keeper pushes to wallets; contracts are skipped and claim themselves.
    function _checkPush(PikaMintToken token, PikaMintTaxSplitter sp, PikaMintSeed seed, address holder, uint256 due)
        private
    {
        address[] memory hs = new address[](2);
        hs[0] = seed.contributors(2);
        hs[1] = holder;
        uint256 holderDue = sp.pending(address(holder));
        assertApproxEqAbs(holderDue, due, 1);
        uint256 g = gasleft();
        sp.claimFor(hs);
        emit log_named_uint("claimFor gas (1 wallet paid, 1 contract skipped)", g - gasleft());
        assertApproxEqAbs(IERC20(USDT).balanceOf(hs[0]), due, 1);
        assertEq(IERC20(USDT).balanceOf(address(holder)), 0, "contracts are not pushed");
        assertEq(sp.pending(address(holder)), holderDue, "it keeps what it earned");
        // Solvency: what is held covers every holder's pending amount.
        assertLe(sp.dividendHeld(), IERC20(USDT).balanceOf(address(sp)));

        // Gas of an ordinary transfer between two holders with the book.
        (address c4, address c5) = (seed.contributors(4), seed.contributors(5));
        vm.prank(c4);
        g = gasleft();
        token.transfer(c5, 1_000e18);
        emit log_named_uint("transfer gas with the dividend book", g - gasleft());
    }

    function test_tax_liquidityShare_addsDeadLp() public {
        LaunchParams memory p = _stairParams();
        p.taxSplit = TaxSplit({ dividendBps: 0, burnBps: 0, liquidityBps: 10_000, projectBps: 0, minHoldingTokens: 0, dividendInToken: false });
        (PikaMintToken token, PikaStairMint stair) = _opened(p);
        PikaMintTaxSplitter sp = PikaMintTaxSplitter(factory.splitterOf(address(token)));
        IV2Pair pair = IV2Pair(stair.pair());
        _urBuy(stair, _funded("trader", 1_000e18), 500e18);
        (uint256 tax,) = sp.unsettled();
        uint256 deadBefore = pair.balanceOf(DEAD);
        uint256 supplyBefore = pair.totalSupply();
        uint256 g = gasleft();
        (uint256 sold,) = sp.settle();
        emit log_named_uint("settle gas (liquidity share: sale + LP)", g - gasleft());
        (, uint256 fee) = market.levied(address(token));
        assertEq(sold, fee + tax / 2, "half the liquidity share is sold (with the platform fee)");
        uint256 added = pair.balanceOf(DEAD) - deadBefore;
        assertGt(added, 0, "LP tokens to 0xdead");
        assertGe(pair.totalSupply() - supplyBefore, added);
        assertEq(pair.balanceOf(address(sp)), 0);
        assertEq(sp.liquidityPending(), 0, "the sale's USDT paired in full");
        assertLt(sp.liquidityTokens(), tax / 100, "only the price impact's leftover tokens wait");
        assertEq(token.balanceOf(address(sp)), sp.liquidityTokens());
    }

    function test_tax_strandedDividendsGoToProject() public {
        LaunchParams memory p = _stairParams();
        p.taxSplit = TaxSplit({
            dividendBps: 10_000, burnBps: 0, liquidityBps: 0, projectBps: 0, minHoldingTokens: 100_000_000,
            dividendInToken: false
        });
        (PikaMintToken token,) = _opened(p);
        PikaMintTaxSplitter sp = PikaMintTaxSplitter(factory.splitterOf(address(token)));
        assertEq(sp.totalShares(), 0, "nobody holds 100M");
        _swap(_funded("trader", 1_000e18), USDT, address(token), 500e18);
        sp.settle();
        uint256 held = sp.dividendHeld();
        assertGt(held, 4e18);
        vm.expectRevert(PikaMintTaxSplitter.InvalidState.selector);
        sp.redirectStranded();
        vm.warp(block.timestamp + 30 days);
        uint256 before = IERC20(USDT).balanceOf(treasury);
        assertEq(sp.redirectStranded(), held);
        assertEq(IERC20(USDT).balanceOf(treasury) - before, held);
        assertEq(sp.dividendHeld(), 0);
    }

    /// @dev 分红代币 本币 (ui-design R28-20): the dividend share stays in the token, is booked as it is and paid out
    ///      in the token; the settlement sells only the rest.
    function test_tax_dividendsInToken_keptNotSold_claimedInToken() public {
        LaunchParams memory p = _stairParams();
        p.taxSplit = TaxSplit({
            dividendBps: 5000, burnBps: 0, liquidityBps: 0, projectBps: 5000, minHoldingTokens: 0, dividendInToken: true
        });
        (PikaMintToken token,) = _opened(p);
        PikaMintTaxSplitter sp = PikaMintTaxSplitter(factory.splitterOf(address(token)));
        assertEq(sp.dividendAsset(), address(token));
        _swap(_funded("trader", 1_000e18), USDT, address(token), 500e18);
        _settleInToken(token, sp);
        vm.warp(block.timestamp + 1 days);
        _claimInToken(token, sp, PikaMintSeed(factory.seedOf(address(token))));
    }

    function _settleInToken(PikaMintToken token, PikaMintTaxSplitter sp) private {
        (uint256 tax, uint256 fee) = sp.unsettled();
        uint256 usdtBefore = IERC20(USDT).balanceOf(address(sp));
        vm.recordLogs();
        (uint256 sold,) = sp.settle();
        assertEq(sold, fee + tax - tax * 5000 / 10_000, "only the fee and the project share are sold");
        uint256 booked = sp.dividendHeld();
        assertEq(booked, tax * 5000 / 10_000, "the dividend share, in the token, as charged");
        assertEq(token.balanceOf(address(sp)), booked + sp.liquidityTokens());
        assertEq(IERC20(USDT).balanceOf(address(sp)), usdtBefore, "no quote is held for the holders");
        assertEq(_settledDividend(address(sp)), booked, "Settled reports the dividend in the token");
    }

    /// @dev The `dividend` word (the seventh) of the splitter's last `Settled`.
    function _settledDividend(address sp) private returns (uint256 dividend) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != sp || logs[i].topics[0] != PikaMintTaxSplitter.Settled.selector) continue;
            bytes memory data = logs[i].data;
            assembly ("memory-safe") {
                dividend := mload(add(data, 224))
            }
        }
    }

    function _claimInToken(PikaMintToken token, PikaMintTaxSplitter sp, PikaMintSeed seed) private {
        address c1 = seed.contributors(1);
        uint256 due = sp.pending(c1);
        assertGt(due, 0);
        // Not into the pair: the market charges nothing on what the splitter sends there (audit 2026-12-03, M-L1).
        address pair = seed.pair();
        vm.prank(c1);
        vm.expectRevert(PikaMintTaxSplitter.InvalidParams.selector);
        sp.claim(pair);
        uint256 before = token.balanceOf(c1);
        uint256 usdtC1 = IERC20(USDT).balanceOf(c1);
        vm.prank(c1);
        assertEq(sp.claim(c1), due);
        assertEq(token.balanceOf(c1) - before, due, "paid in the token");
        assertEq(IERC20(USDT).balanceOf(c1), usdtC1);
        // The keeper's push pays the token as well; the book stays solvent.
        address[] memory hs = new address[](1);
        hs[0] = seed.contributors(2);
        uint256 due2 = sp.pending(hs[0]);
        before = token.balanceOf(hs[0]);
        sp.claimFor(hs);
        assertEq(token.balanceOf(hs[0]) - before, due2);
        assertLe(sp.dividendHeld() + sp.liquidityTokens(), token.balanceOf(address(sp)));
    }

    function test_tax_dividendsInToken_strandedGoToProjectInToken() public {
        LaunchParams memory p = _stairParams();
        p.taxSplit = TaxSplit({
            dividendBps: 10_000, burnBps: 0, liquidityBps: 0, projectBps: 0, minHoldingTokens: 100_000_000,
            dividendInToken: true
        });
        (PikaMintToken token,) = _opened(p);
        PikaMintTaxSplitter sp = PikaMintTaxSplitter(factory.splitterOf(address(token)));
        _swap(_funded("trader", 1_000e18), USDT, address(token), 500e18);
        (uint256 tax, uint256 fee) = sp.unsettled();
        (uint256 sold,) = sp.settle();
        assertEq(sold, fee, "only the platform fee is sold");
        uint256 held = sp.dividendHeld();
        assertEq(held, tax);
        vm.warp(block.timestamp + 30 days);
        uint256 before = token.balanceOf(treasury);
        uint256 usdtBefore = IERC20(USDT).balanceOf(treasury);
        assertEq(sp.redirectStranded(), held);
        assertEq(token.balanceOf(treasury) - before, held, "the project wallet gets the tokens");
        assertEq(IERC20(USDT).balanceOf(treasury), usdtBefore);
        assertEq(sp.dividendHeld(), 0);
    }

    /// @dev 需求 第八节: the requirement's ranges are hard limits; the platform may only narrow them, for new launches.
    function test_config_boundsNarrowOnly() public {
        Bounds memory b = config.bounds();
        assertEq(abi.encode(b), abi.encode(config.hardLimits()), "the hard limits to start with");
        b.maxWalletCap = 1010;
        vm.expectRevert(PikaMintConfig.OutsideHardLimits.selector);
        config.setBounds(b);
        b = config.hardLimits();
        b.minLimitUpBps = 1400;
        vm.expectRevert(PikaMintConfig.OutsideHardLimits.selector);
        config.setBounds(b);
        b = config.hardLimits();
        b.maxWalletCap = 500;
        b.maxTaxBps = 300;
        vm.prank(makeAddr("stranger"));
        vm.expectRevert(PikaMintConfig.Unauthorized.selector);
        config.setBounds(b);
        config.setBounds(b);
        LaunchParams memory p = _stairParams();
        p.stairParams.walletCap = 600;
        vm.expectRevert(abi.encodeWithSelector(PikaMintFactory.InvalidLaunch.selector, "wallet cap"));
        factory.validateLaunch(p);
        p.stairParams.walletCap = 500;
        p.sellTaxBps = 400;
        vm.expectRevert(abi.encodeWithSelector(PikaMintFactory.InvalidLaunch.selector, "tax"));
        factory.validateLaunch(p);
        p.sellTaxBps = 300;
        factory.validateLaunch(p);
        config.setBounds(config.hardLimits()); // and back
        p.stairParams.walletCap = 1000;
        factory.validateLaunch(p);
    }

    /// @dev Review 2026-12-05: a round has at least 100 tickets (a hard limit; the platform may raise it), so that the
    ///      floor and the ticket price, which grow by a step per round, stay within what the tickets cost.
    function test_config_ticketsPerRoundHasALowerEnd() public {
        assertEq(config.HARD_MIN_TICKETS_PER_ROUND(), 100);
        assertEq(config.bounds().minTicketsPerRound, 100);
        LaunchParams memory p = _stairParams();
        bytes memory refused = abi.encodeWithSelector(PikaMintFactory.InvalidLaunch.selector, "tickets per round");
        uint32[3] memory tooFew = [uint32(0), 1, 99];
        for (uint256 i; i < tooFew.length; ++i) {
            p.stairParams.ticketsPerRound = tooFew[i];
            vm.expectRevert(refused);
            factory.validateLaunch(p);
        }
        p.stairParams.ticketsPerRound = 100;
        factory.validateLaunch(p);
        p.stairParams.ticketsPerRound = 1_000_001;
        vm.expectRevert(refused);
        factory.validateLaunch(p);

        Bounds memory b = config.hardLimits();
        b.minTicketsPerRound = 99;
        vm.expectRevert(PikaMintConfig.OutsideHardLimits.selector);
        config.setBounds(b);
        b.minTicketsPerRound = 2000;
        b.maxTicketsPerRound = 1999;
        vm.expectRevert(PikaMintConfig.OutsideHardLimits.selector);
        config.setBounds(b);
        b.maxTicketsPerRound = 1_000_000;
        b.minTicketsPerRound = 1500; // the platform raises it to the preset
        config.setBounds(b);
        p.stairParams.ticketsPerRound = 1499;
        vm.expectRevert(refused);
        factory.validateLaunch(p);
        p.stairParams.ticketsPerRound = 1500;
        factory.validateLaunch(p);
        // A plain Mint has no rounds: its (unused) 登阶门票 parameters are not checked.
        p = _plainParams(2000);
        p.stairParams.ticketsPerRound = 0;
        factory.validateLaunch(p);
    }

    function test_tax_invalidSplitRefused() public {
        LaunchParams memory p = _stairParams();
        p.taxSplit = TaxSplit({ dividendBps: 5000, burnBps: 0, liquidityBps: 0, projectBps: 4000, minHoldingTokens: 0, dividendInToken: false });
        vm.expectRevert(abi.encodeWithSelector(PikaMintFactory.InvalidLaunch.selector, "tax split"));
        factory.validateLaunch(p);
        p.taxSplit.projectBps = 5000;
        p.taxSplit.minHoldingTokens = 100_000_001;
        vm.expectRevert(abi.encodeWithSelector(PikaMintFactory.InvalidLaunch.selector, "min holding"));
        factory.validateLaunch(p);
    }

    // -----------------------------------------------------------------------------------------------------------
    // Router: buys stop at the limit
    // -----------------------------------------------------------------------------------------------------------

    function test_router_buyStopsAtLimit_chargesOnlyWhatFilled() public {
        (PikaMintToken token,) = _opened(_stairParams());
        PikaMintTaxSplitter sp = PikaMintTaxSplitter(factory.splitterOf(address(token)));
        address u = _funded("u", 5_000e18);
        vm.prank(u);
        IERC20(USDT).approve(address(router), type(uint256).max);
        assertEq(router.buyable(address(token), 5_000e18), market.quoteToLimit(address(token)));
        vm.prank(u);
        (uint256 spent, uint256 out) = router.buy(address(token), 5_000e18, 1, u, block.timestamp);
        emit log_named_uint("spent to reach the 15% limit (USDT wei)", spent);
        assertGt(spent, 500e18);
        assertLt(spent, 700e18, "about 8,000 x (sqrt(1.15) - 1), a little more for the pair's fee");
        assertLe(market.spotPriceE18(address(token)), market.limitPriceE18(address(token)));
        assertApproxEqRel(market.spotPriceE18(address(token)), market.limitPriceE18(address(token)), 1e9, "to the limit");
        assertEq(IERC20(USDT).balanceOf(u), 5_000e18 - spent, "charged only what filled");
        assertEq(token.balanceOf(u), out);
        assertApproxEqRel(token.balanceOf(address(sp)), out * 130 / 9870, 1e12, "1% tax and 0.3% fee on what filled");
        assertEq(token.balanceOf(address(router)), 0);
        assertEq(IERC20(USDT).balanceOf(address(router)), 0);
        vm.prank(u);
        vm.expectRevert(PikaMintRouter.PriceAtLimit.selector);
        router.buy(address(token), 10e18, 0, u, block.timestamp);
    }

    function test_router_buySell_slippage() public {
        (PikaMintToken token,) = _opened(_stairParams());
        PikaMintTaxSplitter sp = PikaMintTaxSplitter(factory.splitterOf(address(token)));
        address u = _funded("u", 1_000e18);
        vm.startPrank(u);
        IERC20(USDT).approve(address(router), type(uint256).max);
        token.approve(address(router), type(uint256).max);
        vm.expectPartialRevert(PikaMintRouter.Slippage.selector);
        router.buy(address(token), 100e18, 200_000e18, u, block.timestamp);
        (uint256 spent, uint256 out) = router.buy(address(token), 100e18, 90_000e18, u, block.timestamp);
        assertEq(spent, 100e18, "a full fill below the limit");
        assertGt(out, 90_000e18);
        uint256 levied = token.balanceOf(address(sp));
        assertApproxEqRel(levied, out * 130 / 9870, 1e12, "1% tax and 0.3% fee on the buy, in the token");
        vm.expectPartialRevert(PikaMintRouter.Slippage.selector);
        router.sell(address(token), out, 100e18, u, block.timestamp);
        uint256 got = router.sell(address(token), out, 90e18, u, block.timestamp);
        vm.stopPrank();
        // 0.25% to the pair each way, 1.3% of the tokens bought, 2.3% of the tokens sold.
        assertApproxEqRel(got, 100e18 * 9975 / 10_000 * 987 / 1000 * 977 / 1000 * 9975 / 10_000, 2e15);
        assertEq(token.balanceOf(address(sp)) - levied, out * 230 / 10_000, "2% tax and 0.3% fee on the sale");
        assertEq(token.balanceOf(u), 0);
    }

    function test_router_plainMint_noLimit() public {
        LaunchParams memory p = _plainParams(2000);
        (PikaMintToken token, PikaMintSeed seed) = _launch(p);
        _contributeMany(seed, 100, 100e18);
        seed.open();
        address u = _funded("u", 5_000e18);
        vm.startPrank(u);
        IERC20(USDT).approve(address(router), type(uint256).max);
        (uint256 spent,) = router.buy(address(token), 5_000e18, 0, u, block.timestamp);
        vm.stopPrank();
        assertEq(spent, 5_000e18, "no limit on a plain Mint");
    }

    // -----------------------------------------------------------------------------------------------------------
    // Audit 2026-11-28 (docs/audit-2026-11-28-pika-mint-funds.md): what the fixes hold
    // -----------------------------------------------------------------------------------------------------------

    /// @dev H-1: the factory creates a launch only with (all but 1,000 tokens of) the whole supply in hand, whatever
    ///      the curve gave the creation's first buy. (The real Core path is in test/audit-2026-11-28.)
    function test_audit_H1_factoryRefusesALaunchShortOfTheSupply() public {
        uint256 most = factory.MAX_CREATION_TOKENS();
        assertEq(most, 1_000e18);
        PikaMintToken token = _newToken();
        pendingParams = _stairParams();
        pendingToken = address(token);
        token.transfer(address(factory), SUPPLY - most - 1);
        vm.expectRevert(abi.encodeWithSelector(PikaMintFactory.InvalidLaunch.selector, "creation tokens"));
        factory.createLaunch(address(token));
        token.transfer(address(factory), 1); // exactly 1,000 tokens out: the most a first buy may have taken
        PikaMintSeed seed = PikaMintSeed(factory.createLaunch(address(token)));
        assertEq(token.balanceOf(address(seed)), SUPPLY - most);
        assertEq(token.balanceOf(address(factory)), 0);
    }

    /// @dev H-1: and what the first buy took is worth at most 1 USDT at the open price. At 1,000 USDT per token the
    ///      whole pool is 8 tokens: 0.001 token is the most that may be out.
    function test_audit_H1_factoryBoundsTheFirstBuyByItsValueAtTheOpenPrice() public {
        assertEq(factory.MAX_CREATION_VALUE(), 1e18);
        LaunchParams memory p = _stairParams();
        p.openPriceE18 = 1_000e18;
        PikaMintToken token = _newToken();
        pendingParams = p;
        pendingToken = address(token);
        token.transfer(address(factory), SUPPLY - 0.001e18 - 1);
        vm.expectRevert(abi.encodeWithSelector(PikaMintFactory.InvalidLaunch.selector, "creation tokens"));
        factory.createLaunch(address(token));
        token.transfer(address(factory), 1);
        PikaMintSeed seed = PikaMintSeed(factory.createLaunch(address(token)));
        assertEq(token.balanceOf(address(seed)), SUPPLY - 0.001e18);

        // At 0.0005 USDT per token (the lowest price at a 10,000 USDT target since 需求 3.14) the 1,000-token bound is
        // the tighter one (0.5 USDT).
        p.openPriceE18 = 5e14;
        token = _newToken();
        pendingParams = p;
        pendingToken = address(token);
        token.transfer(address(factory), SUPPLY - 1_000e18 - 1);
        vm.expectRevert(abi.encodeWithSelector(PikaMintFactory.InvalidLaunch.selector, "creation tokens"));
        factory.createLaunch(address(token));
        token.transfer(address(factory), 1);
        factory.createLaunch(address(token));
    }

    /// @dev A pair somebody seeds ahead of the launch would own LP tokens and could take the pool's tokens out after
    ///      the opening. The launch's pair is created with the launch, empty; a token that already sits in its
    ///      pair fails the creation. (OpenFour's vault — this test — stands in for whatever might get it there.)
    function test_audit_pairIsCreatedEmptyWithTheLaunch() public {
        PikaMintToken token = _newToken();
        pendingParams = _stairParams();
        pendingToken = address(token);
        // Ten tokens and one USDT at the pair's address before it exists, then its first LP tokens to the attacker.
        uint256 snap = vm.snapshotState();
        address pair = V2_FACTORY.createPair(address(token), USDT);
        vm.revertToState(snap);
        token.transfer(pair, 10e18);
        address attacker = _funded("attacker", 1e18);
        vm.prank(attacker);
        IERC20(USDT).transfer(pair, 1e18);
        V2_FACTORY.createPair(address(token), USDT);
        assertGt(IV2Pair(pair).mint(attacker), 0);
        token.transfer(address(factory), SUPPLY - 10e18);
        vm.expectRevert(abi.encodeWithSelector(PikaMintFactory.InvalidLaunch.selector, "pair"));
        factory.createLaunch(address(token));
    }

    /// @dev Once the launch exists its pair has code: the token's guard keeps the token out of it until the opening,
    ///      whoever sends (OpenFour's vault here), and outside holders cannot move the token at all.
    function test_audit_nothingReachesThePairBeforeTheOpening() public {
        PikaMintToken token = _newToken();
        pendingParams = _stairParams();
        pendingToken = address(token);
        token.transfer(address(factory), SUPPLY - 10e18);
        PikaMintSeed seed = PikaMintSeed(factory.createLaunch(address(token)));
        address pair = V2_FACTORY.getPair(address(token), USDT);
        assertGt(pair.code.length, 0, "created with the launch");
        assertEq(IV2Pair(pair).totalSupply(), 0);
        vm.expectRevert(abi.encodeWithSelector(PikaMintToken.ForbiddenVenue.selector, pair));
        token.transfer(pair, 10e18);
        address outsider = makeAddr("first-buyer");
        token.transfer(outsider, 10e18);
        vm.prank(outsider);
        vm.expectRevert(PikaMintToken.NotOpenYet.selector);
        token.transfer(makeAddr("anyone"), 1e18);
        seed;
    }

    /// @dev And were the pair ever not empty at the opening (the cheat below stands for the impossible), the opening
    ///      fails and every contribution is refunded.
    function test_audit_seededPairFailsTheOpening_refundsTakeOver() public {
        (PikaMintToken token, PikaMintSeed seed) = _launch(_stairParams());
        address pair = V2_FACTORY.getPair(address(token), USDT);
        deal(address(token), pair, 10e18);
        address attacker = _funded("attacker", 1e18);
        vm.prank(attacker);
        IERC20(USDT).transfer(pair, 1e18);
        assertGt(IV2Pair(pair).mint(attacker), 0);

        address[] memory users = _contributeMany(seed, 100, 100e18);
        assertTrue(seed.canOpen());
        vm.expectRevert(PikaMintSeed.PairNotEmpty.selector);
        seed.open();
        assertEq(IERC20(USDT).balanceOf(address(seed)), 10_000e18, "nothing left the seed contract");
        vm.warp(uint256(seed.deadline()) + seed.OPEN_GRACE());
        seed.startRefunds();
        seed.distribute(100);
        for (uint256 i; i < users.length; ++i) {
            assertEq(IERC20(USDT).balanceOf(users[i]), 100e18, "every contribution back in full");
        }
    }

    /// @dev H-1: Core's creation check pins the curve the first buy is priced on and takes no module parameters.
    function test_audit_H1_validatorPinsTheCurve() public {
        OpenFourTypes.TokenInitParams memory p;
        p.maxSupply = SUPPLY;
        p.saleAmount = factory.CURVE_SALE();
        p.raiseAmount = factory.CURVE_RAISE();
        p.quoteAsset = USDT;
        p.tokenParams = abi.encode(_stairParams());
        assertEq(p.saleAmount, 800_000_000e18);
        assertEq(p.raiseAmount, 10_000e18);
        factory.validate(PRESET, p);

        bytes memory curve = abi.encodeWithSelector(PikaMintFactory.InvalidLaunch.selector, "curve");
        p.raiseAmount = 1e14; // the first buy's 0.0001 USDT would buy the whole sale
        vm.expectRevert(curve);
        factory.validate(PRESET, p);
        p.raiseAmount = 10_000e18 - 1;
        vm.expectRevert(curve);
        factory.validate(PRESET, p);
        p.raiseAmount = 10_000e18;
        p.saleAmount = SUPPLY - 1e18;
        vm.expectRevert(curve);
        factory.validate(PRESET, p);
        p.saleAmount = 800_000_000e18;

        bytes memory params = abi.encodeWithSelector(PikaMintFactory.InvalidLaunch.selector, "module params");
        p.vaultParams = hex"01";
        vm.expectRevert(params);
        factory.validate(PRESET, p);
        p.vaultParams = "";
        p.curveParams = hex"01";
        vm.expectRevert(params);
        factory.validate(PRESET, p);
        p.curveParams = "";
        p.tradeParams = hex"01";
        vm.expectRevert(params);
        factory.validate(PRESET, p);
        p.tradeParams = "";
        p.migrateParams = hex"01";
        vm.expectRevert(params);
        factory.validate(PRESET, p);
        p.migrateParams = "";
        p.customDataParams = hex"01";
        vm.expectRevert(params);
        factory.validate(PRESET, p);
        p.customDataParams = "";
        factory.validate(PRESET, p);
    }

    /// @dev L-1: USDT sent to the Mint contract neither uses up its reserve as liquidity nor blocks the Mint; it goes
    ///      to the launch's wallet with the dust after day 360.
    function test_audit_L1_quoteSentToTheMintContractIsLeftAlone() public {
        (PikaMintToken token, PikaStairMint stair) = _opened(_stairParams());
        address u = _funded("u", 1_000e18);
        // What one ticket does without it.
        uint256 snap = vm.snapshotState();
        uint256 outPlain = _mint(stair, u, 1, 10);
        uint256 reservePlain = stair.reserve();
        uint256 ownPlain = stair.ownLiquidity();
        vm.revertToState(snap);

        // 500 USDT sent in: before the fix the next Mint paired all of it with 500,000 reserve tokens.
        address donor = _funded("donor", 3_000_000e18);
        vm.prank(donor);
        IERC20(USDT).transfer(address(stair), 500e18);
        uint256 out = _mint(stair, u, 1, 10);
        assertEq(out, outPlain, "the buyer gets the same");
        assertApproxEqAbs(stair.reserve(), reservePlain, 2e18, "the reserve pays for the ticket only (and 0.001 USDT)");
        assertApproxEqRel(stair.ownLiquidity(), ownPlain, 1e12);
        uint256 cap = stair.CARRY_CAP();
        assertApproxEqAbs(IERC20(USDT).balanceOf(address(stair)), 500e18 - cap, 1e6, "left alone but the dust cap");

        // More than the whole reserve could pair (about 982M tokens at 0.001): before the fix every Mint reverted.
        vm.prank(donor);
        IERC20(USDT).transfer(address(stair), 2_000_000e18);
        uint256 reserveBefore = stair.reserve();
        _mint(stair, u, 1, 10);
        assertLt(reserveBefore - stair.reserve(), 20_000e18, "one ticket's tokens");
        assertFalse(stair.ended());

        uint256 held = IERC20(USDT).balanceOf(address(stair));
        assertGt(held, 2_000_499e18);
        vm.warp(stair.endTs());
        uint256 walletBefore = IERC20(USDT).balanceOf(treasury);
        stair.finish();
        assertEq(IERC20(USDT).balanceOf(treasury) - walletBefore, held, "to the launch's wallet at the end");
        assertEq(token.balanceOf(address(stair)), 0);
    }

    /// @dev L-2 (the hook refused a swap with an empty side): on V2 the Mint buys only as far as the limit and skips a
    ///      buy that would get nothing, so there is nothing to refuse — see test_stair_alphaStopsAtLimit_restGoesToPool
    ///      and test_stair_alphaBuysUpToTheLimitOnly. A Mint also goes through with quote left unswapped in the pair.
    function test_audit_L2_mintGoesThroughWithQuoteSittingInThePair() public {
        (, PikaStairMint stair) = _opened(_stairParams());
        address donor = _funded("donor", 10e18);
        vm.prank(donor);
        IERC20(USDT).transfer(stair.pair(), 1); // unswapped, unsynced
        address u = _funded("u", 1_000e18);
        assertGt(_mint(stair, u, 5, 10), 0);
        _buyToLimit(stair.token());
        vm.prank(donor);
        IERC20(USDT).transfer(stair.pair(), 1e18);
        assertGt(_mint(stair, u, 1, 10), 0, "at the limit too");
    }

    /// @dev L-3: the refunds start whether or not the token lets the seed contract burn the supply; the supply stays
    ///      in the seed contract and anyone burns it later.
    function test_audit_L3_refundsDoNotWaitOnTheBurn() public {
        (PikaMintToken token, PikaMintSeed seed) = _launch(_stairParams());
        address[] memory users = _contributeMany(seed, 20, 100e18); // 2,000 < 3,000
        vm.expectRevert(PikaMintSeed.InvalidState.selector);
        seed.burnRefunded();
        vm.warp(seed.deadline());
        vm.mockCallRevert(address(token), abi.encodeWithSelector(PikaMintToken.burn.selector), "burn refused");
        vm.expectEmit(address(seed));
        emit PikaMintSeed.BurnDeferred(SUPPLY);
        seed.startRefunds();
        assertEq(uint256(seed.status()), uint256(PikaMintSeed.Status.Refunding));
        assertEq(token.balanceOf(address(seed)), SUPPLY, "not burned");
        seed.distribute(10);
        vm.prank(users[15]);
        seed.claim(users[15]);
        seed.distribute(100);
        for (uint256 i; i < users.length; ++i) {
            assertEq(IERC20(USDT).balanceOf(users[i]), 100e18, "every contribution back in full");
        }
        assertEq(IERC20(USDT).balanceOf(address(seed)), 0);
        assertEq(token.balanceOf(address(seed)), SUPPLY, "and the supply cannot leave");
        vm.clearMockedCalls();
        seed.burnRefunded();
        assertEq(token.balanceOf(address(seed)), 0);
        assertEq(token.totalSupply(), 0);
    }

    // -----------------------------------------------------------------------------------------------------------
    // Helpers
    // -----------------------------------------------------------------------------------------------------------

    function _stairParams() private view returns (LaunchParams memory p) {
        p.treasuryWallet = treasury;
        p.seedTarget = 10_000e18;
        p.capPerAddress = 100e18;
        p.openPriceE18 = PRICE;
        p.durationDays = 7;
        p.thresholdBps = 3000;
        p.treasuryBps = 2000;
        p.buyTaxBps = 100;
        p.sellTaxBps = 200;
        p.taxSplit = TaxSplit({ dividendBps: 0, burnBps: 5000, liquidityBps: 0, projectBps: 5000, minHoldingTokens: 0, dividendInToken: false });
        p.stair = true;
        p.stairParams = StairParams({
            baseTickets: 30,
            poolQuotaBps: 500,
            startTicketPrice: 10e18,
            ticketsPerRound: 1500,
            ticketPriceStepBps: 1000,
            floorStepBps: 500,
            limitUpBps: 1500,
            alphaBps: 3000,
            walletCap: 100
        });
    }

    /// @dev A plain Mint's parameters: as `_stairParams` without the app, at the price the treasury share fixes.
    function _plainParams(uint16 treasuryBps) private view returns (LaunchParams memory p) {
        p = _stairParams();
        p.stair = false;
        p.treasuryBps = treasuryBps;
        p.openPriceE18 = factory.plainPriceE18(10_000e18, treasuryBps);
    }

    /// @dev What OpenFour does in the creation transaction: Core mints the supply to its vault (this contract here),
    ///      the migration moves it to the Mint factory, which creates the seed contract.

    function _launch(LaunchParams memory p) private returns (PikaMintToken token, PikaMintSeed seed) {
        token = _newToken();
        token.transfer(address(factory), SUPPLY);
        pendingParams = p;
        pendingToken = address(token);
        seed = PikaMintSeed(factory.createLaunch(address(token)));
        assertEq(token.balanceOf(address(seed)), SUPPLY);
    }

    /// @dev A Mint token as Core creates it, its supply in Core's vault (this contract).
    function _newToken() private returns (PikaMintToken token) {
        token = PikaMintToken(Clones.clone(address(tokenImpl)));
        token.initialize(
            OpenFourToken.InitArgs({
                requestId: 1,
                name: "Mint Launch",
                symbol: "MLT",
                vault: address(this),
                maxSupply: SUPPLY,
                tokenUri: "",
                curveModule: makeAddr("curve"),
                tradeModule: makeAddr("trade"),
                migrateModule: makeAddr("migrate"),
                tokenModule: makeAddr("tokenModule"),
                customDataModule: address(0),
                creator: makeAddr("creator"),
                quoteAsset: USDT,
                tokenParams: "",
                tokenImplVersion: "test"
            })
        );
    }

    function _opened(LaunchParams memory p) private returns (PikaMintToken token, PikaStairMint stair) {
        PikaMintSeed seed;
        (token, seed) = _launch(p);
        _contributeMany(seed, 100, 100e18);
        seed.open();
        seed.distribute(100);
        stair = PikaStairMint(factory.stairOf(address(token)));
    }

    function _takeFromSeed(PikaMintToken token, address to, uint256 amount) private {
        // Seed contributors hold 100k each; gather from several.
        PikaMintSeed seed = PikaMintSeed(factory.seedOf(address(token)));
        uint256 i;
        while (amount != 0) {
            address from = seed.contributors(i++);
            uint256 bal = token.balanceOf(from);
            uint256 take = bal < amount ? bal : amount;
            vm.prank(from);
            token.transfer(to, take);
            amount -= take;
        }
    }

    function _contributeMany(PikaMintSeed seed, uint256 n, uint256 each) private returns (address[] memory users) {
        users = new address[](n);
        for (uint256 i; i < n; ++i) {
            users[i] = _contribute(seed, string.concat("c", vm.toString(i)), each);
        }
    }

    function _contribute(PikaMintSeed seed, string memory name, uint256 amount) private returns (address a) {
        a = _funded(name, amount);
        uint256 until = block.timestamp + 1 hours;
        bytes memory sig = _signSeed(seed, a, until);
        vm.startPrank(a);
        IERC20(USDT).approve(address(seed), amount);
        seed.contribute(amount, 0, 10_000, until, sig);
        vm.stopPrank();
    }

    function _signSeed(PikaMintSeed seed, address account, uint256 until) private view returns (bytes memory) {
        return _signSeedWith(signerKey, seed, account, until);
    }

    function _signSeedWith(uint256 key, PikaMintSeed seed, address account, uint256 until)
        private
        view
        returns (bytes memory)
    {
        bytes32 domain = keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256("PikaMintSeed"),
                keccak256("1"),
                block.chainid,
                address(seed)
            )
        );
        bytes32 structHash = keccak256(abi.encode(seed.CONTRIBUTE_TYPEHASH(), account, uint256(0), uint256(10_000), until));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, keccak256(abi.encodePacked("\x19\x01", domain, structHash)));
        return abi.encodePacked(r, s, v);
    }

    function _funded(string memory name, uint256 amount) private returns (address a) {
        a = makeAddr(name);
        deal(USDT, a, amount);
    }

    function _approve(PikaStairMint stair, address u) private {
        vm.prank(u);
        IERC20(USDT).approve(address(stair), type(uint256).max);
    }

    function _mint(PikaStairMint stair, address u, uint256 tickets, uint256 maxTickets) private returns (uint256) {
        bytes memory sig = _sign(stair, u, market.today(), maxTickets, address(0));
        _approve(stair, u);
        vm.prank(u);
        return stair.mint(tickets, maxTickets, address(0), sig, type(uint256).max, 0, block.timestamp);
    }

    function _sign(PikaStairMint stair, address account, uint256 day, uint256 maxTickets, address inviter)
        private
        view
        returns (bytes memory)
    {
        bytes32 domain = keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256("PikaStairMint"),
                keccak256("1"),
                block.chainid,
                address(stair)
            )
        );
        bytes32 structHash = keccak256(abi.encode(stair.QUOTA_TYPEHASH(), account, day, maxTickets, inviter));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(signerKey, keccak256(abi.encodePacked("\x19\x01", domain, structHash)));
        return abi.encodePacked(r, s, v);
    }

    /// @dev A buy and a sale through PancakeSwap's own router.
    function _urBuy(PikaStairMint stair, address who, uint256 usdtIn) private {
        _swap(who, USDT, stair.token(), usdtIn);
    }

    function _urSell(PikaMintToken token, PikaStairMint, address who, uint256 tokensIn) private {
        _swap(who, address(token), USDT, tokensIn);
    }

    function _swap(address who, address tokenIn, address tokenOut, uint256 amountIn) private {
        address[] memory path = new address[](2);
        (path[0], path[1]) = (tokenIn, tokenOut);
        vm.startPrank(who);
        IERC20(tokenIn).approve(address(V2_ROUTER), amountIn);
        V2_ROUTER.swapExactTokensForTokensSupportingFeeOnTransferTokens(amountIn, 0, path, who, block.timestamp);
        vm.stopPrank();
    }

    /// @dev Buys up to today's price limit through Pika's router.
    function _buyToLimit(address tokenAddress) private {
        address w = makeAddr("limit-buyer");
        deal(USDT, w, 100_000e18);
        vm.startPrank(w);
        IERC20(USDT).approve(address(router), type(uint256).max);
        router.buy(tokenAddress, 100_000e18, 0, w, block.timestamp);
        vm.stopPrank();
    }

    // -----------------------------------------------------------------------------------------------------------
    // OpenFour stand-ins: Core's record (returned as separate values, like Core's public getter) and the token
    // module's parameters
    // -----------------------------------------------------------------------------------------------------------

    function tokens(address t) external view {
        OpenFourTypes.RuntimeConfig memory r;
        r.presetId = PRESET;
        r.token = t;
        r.maxSupply = SUPPLY;
        r.quoteAsset = USDT;
        r.vault = address(this);
        r.migrateModule = address(this);
        r.tokenModule = address(this);
        r.exists = t == pendingToken;
        bytes memory enc = abi.encode(r);
        assembly ("memory-safe") {
            return(add(enc, 0x40), sub(mload(enc), 0x20))
        }
    }

    function getInitParams() external view returns (bytes memory) {
        return abi.encode(pendingParams);
    }
}
