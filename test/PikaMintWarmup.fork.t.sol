// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { Test } from "forge-std/Test.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { Clones } from "@openzeppelin/contracts/proxy/Clones.sol";
import { OpenFourToken } from "openfour/token/OpenFourToken.sol";
import { OpenFourTypes } from "openfour/libraries/OpenFourTypes.sol";
import { PikaMintMarket } from "../src/PikaMintMarket.sol";
import { PikaMintToken } from "../src/PikaMintToken.sol";
import { PikaMintConfig } from "../src/PikaMintConfig.sol";
import { PikaMintFactory } from "../src/PikaMintFactory.sol";
import { PikaMintSeed } from "../src/PikaMintSeed.sol";
import { PikaStairMint } from "../src/PikaStairMint.sol";
import { PikaMintTaxSplitter } from "../src/PikaMintTaxSplitter.sol";
import { IMintV2Factory } from "../src/libraries/PikaMintV2.sol";
import { LaunchParams, StairParams, TaxSplit, WarmupParams } from "../src/interfaces/IPikaMintLaunch.sol";

/// @notice 需求 3.14 (V3.0.11 R3): a configurable seed target and base cap, the optional warm-up (the seed's start
///         fixed at creation, the creator's cancel, one warm-up at a time per creator) and the signed cap and weight
///         of a warm-up's contributors, with the weighted fill of an oversubscribed raise. Against the real PancakeSwap
///         V2 on a BNB Chain mainnet fork; the test contract stands in for OpenFour Core as in PikaMintLaunch.
/// @dev Skipped without RPC_URL; PIKA_FORK_BLOCK pins a block.
contract PikaMintWarmupForkTest is Test {
    IMintV2Factory constant V2_FACTORY = IMintV2Factory(0xcA143Ce32Fe78f1f7019d7d551a6402fC5350c73);
    address constant USDT = 0x55d398326f99059fF775485246999027B3197955;
    uint256 constant SUPPLY = 1_000_000_000e18;
    uint256 constant PRESET = 7_777;

    PikaMintConfig config;
    PikaMintMarket market;
    PikaMintFactory factory;
    PikaMintToken tokenImpl;
    uint256 signerKey = 0xA11CE;
    address platform = makeAddr("platform");
    address treasury = makeAddr("treasuryWallet");
    address creator = makeAddr("creator");

    LaunchParams private pendingParams;
    address private pendingToken;
    address private pendingCreator;
    uint256 private nonce;

    function setUp() public {
        string memory rpc = vm.envOr("RPC_URL", string(""));
        vm.skip(bytes(rpc).length == 0);
        uint256 forkBlock = vm.envOr("PIKA_FORK_BLOCK", uint256(0));
        if (forkBlock == 0) vm.createSelectFork(rpc);
        else vm.createSelectFork(rpc, forkBlock);
        // 20 minutes past an hour, so the seed's start is visibly rounded up.
        vm.warp((block.timestamp / 1 days + 1) * 1 days + 20 minutes);

        config = new PikaMintConfig(address(this), vm.addr(signerKey), platform);
        market = new PikaMintMarket(V2_FACTORY);
        PikaMintSeed seedImpl = new PikaMintSeed();
        factory = new PikaMintFactory(
            market,
            config,
            USDT,
            address(this),
            address(seedImpl),
            address(new PikaStairMint(market)),
            address(new PikaMintTaxSplitter(market))
        );
        market.bindFactory(address(factory));
        config.setPreset(PRESET, true);
        tokenImpl = new PikaMintToken(address(market), address(factory));
        factory.bindTokenImplementation(address(tokenImpl));
    }

    // -----------------------------------------------------------------------------------------------------------
    // Target and base cap
    // -----------------------------------------------------------------------------------------------------------

    function test_targetAndBaseCap() public {
        LaunchParams memory p = _plain(100_000e18, 2_000e18);
        (, PikaMintSeed seed) = _launch(p);
        assertEq(seed.target(), 100_000e18);
        assertEq(seed.capPerAddress(), 2_000e18);
        assertEq(seed.threshold(), 30_000e18);
        assertEq(seed.seedStart(), block.timestamp, "no warm-up: the seed starts at once");
        assertEq(seed.deadline(), block.timestamp + 7 days);
        address a = _funded("a", 5_000e18);
        vm.startPrank(a);
        IERC20(USDT).approve(address(seed), type(uint256).max);
        bytes memory sig = _sign(seed, a, 50_000e18, 20_000, block.timestamp + 1 hours);
        vm.expectRevert(PikaMintSeed.AboveCap.selector);
        seed.contribute(2_001e18, 50_000e18, 20_000, block.timestamp + 1 hours, sig);
        seed.contribute(2_000e18, 50_000e18, 20_000, block.timestamp + 1 hours, sig);
        vm.stopPrank();
        assertEq(seed.weightOf(a), 10_000, "without a warm-up the signed cap and weight are ignored");
        // A plain Mint's price follows the target (R28-29 with 需求 3.14): 100,000 × 1.8 ÷ 1B.
        assertEq(p.openPriceE18, 0.00018e18);
    }

    function test_firstComeTargetFillsAndOpens() public {
        LaunchParams memory p = _plain(1_000e18, 50e18);
        (PikaMintToken token, PikaMintSeed seed) = _launch(p);
        for (uint256 i; i < 20; ++i) _contribute(seed, string.concat("f", vm.toString(i)), 50e18, 0, 10_000);
        assertEq(seed.totalRaised(), 1_000e18);
        assertTrue(seed.canOpen());
        seed.open();
        seed.distribute(20);
        // 1,000 USDT at 0.0000018: the contributors hold 555.5M tokens, the pool the rest of the 1B.
        assertApproxEqAbs(token.balanceOf(seed.contributors(0)), 50e18 * 1e18 / p.openPriceE18, 1);
    }

    function test_validation() public {
        LaunchParams memory p = _plain(10_000e18, 100e18);
        p.seedTarget = 999e18;
        _expectInvalid(p, "target");
        p.seedTarget = 1_000_001e18;
        _expectInvalid(p, "target");
        p = _plain(10_000e18, 100e18);
        p.capPerAddress = 9e18;
        _expectInvalid(p, "cap");
        p.capPerAddress = 501e18; // above 5%
        _expectInvalid(p, "cap");
        p = _plain(10_000e18, 100e18);
        p.openPriceE18 = factory.plainPriceE18(20_000e18, 2000);
        _expectInvalid(p, "price");
        // 登阶门票: the open price at least target ÷ 20M, the ticket ranges scaled by target ÷ 10,000.
        p = _stair(1_000_000e18);
        p.openPriceE18 = 0.05e18 - 1;
        _expectInvalid(p, "price");
        p = _stair(1_000_000e18);
        p.stairParams.ticketsPerRound = 9_999; // below 100 × 100
        _expectInvalid(p, "tickets per round");
        p = _stair(1_000e18);
        p.stairParams.ticketsPerRound = 100; // never below the config's 100
        factory.validateLaunch(p);
        p.stairParams.ticketsPerRound = 99;
        _expectInvalid(p, "tickets per round");
        p = _stair(1_000e18);
        p.stairParams.baseTickets = 101; // at most 1,000 × 0.1
        _expectInvalid(p, "base tickets");
        p.stairParams.baseTickets = 3;
        factory.validateLaunch(p);
        // Warm-up ranges (memory structs alias: a fresh one for each case).
        p = _withWarmup(_plain(10_000e18, 100e18), 7);
        factory.validateLaunch(p);
        p.warmup.warmDays = 91;
        _expectInvalid(p, "warm-up");
        p = _withWarmup(_plain(10_000e18, 100e18), 90);
        p.warmup.levels = 1; // one level must not count indirect invites
        _expectInvalid(p, "warm-up");
        p.warmup.indirectPoints = 0;
        factory.validateLaunch(p);
        p = _withWarmup(_plain(10_000e18, 100e18), 7);
        p.warmup.pointValue = 0.2e18 + 1;
        _expectInvalid(p, "warm-up");
        p = _withWarmup(_plain(10_000e18, 100e18), 7);
        p.warmup.maxWeightBps = 20_001;
        _expectInvalid(p, "warm-up");
        p = _withWarmup(_plain(10_000e18, 100e18), 7);
        p.warmup.bonusCapX = 11;
        _expectInvalid(p, "warm-up");
        // Without a warm-up every field is zero.
        p = _plain(10_000e18, 100e18);
        p.warmup.bonusCapX = 4;
        _expectInvalid(p, "warm-up");
    }

    // -----------------------------------------------------------------------------------------------------------
    // Warm-up
    // -----------------------------------------------------------------------------------------------------------

    function test_warmup_startsOnTheHour() public {
        uint256 created = block.timestamp;
        (, PikaMintSeed seed) = _launch(_withWarmup(_plain(10_000e18, 100e18), 3));
        uint256 start = (created + 3 days + 1 hours - 1) / 1 hours * 1 hours;
        assertEq(seed.seedStart(), start);
        assertEq(start - created, 3 days + 40 minutes);
        assertEq(seed.deadline(), start + 7 days);
        address a = _funded("a", 100e18);
        vm.startPrank(a);
        IERC20(USDT).approve(address(seed), type(uint256).max);
        bytes memory sig = _sign(seed, a, 0, 10_000, start + 1 hours);
        vm.expectRevert(PikaMintSeed.SeedClosed.selector);
        seed.contribute(10e18, 0, 10_000, start + 1 hours, sig);
        vm.warp(start - 1);
        vm.expectRevert(PikaMintSeed.SeedClosed.selector);
        seed.contribute(10e18, 0, 10_000, start + 1 hours, sig);
        vm.warp(start);
        seed.contribute(10e18, 0, 10_000, start + 1 hours, sig);
        vm.stopPrank();
        // No refunds and no opening before the (later) deadline.
        assertFalse(seed.refundable());
        assertFalse(seed.canOpen());
        vm.warp(seed.deadline());
        assertTrue(seed.refundable(), "below the threshold at the deadline");
    }

    function test_warmup_signedCap() public {
        // Base 100, bonus at most 4 × 100: up to 500; never above 10% of the target.
        (, PikaMintSeed seed) = _launch(_withWarmup(_plain(10_000e18, 100e18), 1));
        assertEq(seed.capFor(0), 100e18);
        assertEq(seed.capFor(250e18), 250e18);
        assertEq(seed.capFor(10_000e18), 500e18);
        creator = makeAddr("creator2"); // one warm-up at a time per creator
        (, PikaMintSeed big) = _launch(_withWarmup(_plain(10_000e18, 500e18), 1));
        assertEq(big.capFor(type(uint256).max), 1_000e18, "10% of the target");
        vm.warp(seed.seedStart());
        address a = _funded("a", 1_000e18);
        uint256 until = block.timestamp + 1 hours;
        bytes memory sig = _sign(seed, a, 250e18, 10_000, until);
        vm.startPrank(a);
        IERC20(USDT).approve(address(seed), type(uint256).max);
        vm.expectRevert(PikaMintSeed.AboveCap.selector);
        seed.contribute(251e18, 250e18, 10_000, until, sig);
        vm.expectRevert(PikaMintSeed.InvalidSignature.selector);
        seed.contribute(300e18, 300e18, 10_000, until, sig); // a cap other than signed
        seed.contribute(250e18, 250e18, 10_000, until, sig);
        vm.stopPrank();
    }

    function test_warmup_cancel() public {
        (PikaMintToken token, PikaMintSeed seed) = _launch(_withWarmup(_plain(10_000e18, 100e18), 7));
        assertEq(factory.warmingUntil(creator), seed.seedStart());
        // Only the creator; the launch's other wallets cannot.
        vm.prank(treasury);
        vm.expectRevert(PikaMintSeed.NotCreator.selector);
        seed.cancel();
        // One warm-up at a time per creator.
        LaunchParams memory again = _withWarmup(_plain(10_000e18, 100e18), 3);
        _expectCreateFails(again, "warm-up");
        // A launch without a warm-up is fine meanwhile.
        _launch(_plain(10_000e18, 100e18));
        vm.prank(creator);
        seed.cancel();
        assertEq(uint8(seed.status()), uint8(PikaMintSeed.Status.Cancelled));
        assertEq(token.totalSupply(), 0, "the supply is burned");
        assertEq(factory.warmingUntil(creator), 0);
        assertEq(factory.warmBlockedUntil(creator), block.timestamp + 7 days);
        // Cancelled for good: no contributions, no second cancel, no refunds or opening.
        vm.warp(seed.seedStart());
        address a = _funded("a", 100e18);
        bytes memory sig = _sign(seed, a, 0, 10_000, block.timestamp + 1 hours);
        vm.startPrank(a);
        IERC20(USDT).approve(address(seed), type(uint256).max);
        vm.expectRevert(PikaMintSeed.SeedClosed.selector);
        seed.contribute(10e18, 0, 10_000, block.timestamp + 1 hours, sig);
        vm.stopPrank();
        vm.prank(creator);
        vm.expectRevert(PikaMintSeed.InvalidState.selector);
        seed.cancel();
        assertFalse(seed.canOpen());
        assertFalse(seed.refundable());
        // The creator's next warm-up waits 7 days from the cancel.
        vm.warp(factory.warmBlockedUntil(creator) - 1);
        _expectCreateFails(again, "warm-up");
        vm.warp(factory.warmBlockedUntil(creator));
        _launch(again);
    }

    function test_warmup_cannotCancelOnceStarted() public {
        (, PikaMintSeed seed) = _launch(_withWarmup(_plain(10_000e18, 100e18), 1));
        vm.warp(seed.seedStart());
        vm.prank(creator);
        vm.expectRevert(PikaMintSeed.InvalidState.selector);
        seed.cancel();
        // And once the first warm-up's seed started, the creator may warm up another.
        _launch(_withWarmup(_plain(10_000e18, 100e18), 1));
    }

    function test_noWarmupCannotCancel() public {
        (, PikaMintSeed seed) = _launch(_plain(10_000e18, 100e18));
        vm.prank(creator);
        vm.expectRevert(PikaMintSeed.InvalidState.selector);
        seed.cancel();
    }

    // -----------------------------------------------------------------------------------------------------------
    // Weighted oversubscription
    // -----------------------------------------------------------------------------------------------------------

    /// @dev 需求 3.14 第三节 4 example: 2.5× oversubscribed, half the money at weight 1.5: about 32% and 48% filled.
    function test_weightedFill_example() public {
        LaunchParams memory p = _withWarmup(_plain(10_000e18, 500e18), 1);
        p.oversubscribe = true;
        (PikaMintToken token, PikaMintSeed seed) = _launch(p);
        vm.warp(seed.seedStart());
        address[] memory light = new address[](25);
        address[] memory heavy = new address[](25);
        for (uint256 i; i < 25; ++i) {
            light[i] = _contribute(seed, string.concat("l", vm.toString(i)), 500e18, 0, 10_000);
            heavy[i] = _contribute(seed, string.concat("h", vm.toString(i)), 500e18, 500e18, 15_000);
        }
        assertEq(seed.weightOf(heavy[0]), 15_000);
        assertEq(seed.totalRaised(), 25_000e18);
        vm.warp(seed.deadline());
        seed.open();
        // r = 10,000 ÷ (12,500 + 18,750) = 0.32: light 160 (32%), heavy 240 (48%).
        assertEq(seed.fillNum(), 10_000e18);
        assertEq(seed.fillDen(), 12_500e18 * 10_000 + 12_500e18 * 15_000);
        assertEq(seed.filledOf(light[0]), 160e18);
        assertEq(seed.filledOf(heavy[0]), 240e18);
        assertEq(seed.unfilledOf(heavy[0]), 260e18);
        _settleAll(seed, token, 50);
    }

    /// @dev A weight heavy enough to be filled in full: its contributors get everything, the rest share what is left.
    function test_weightedFill_saturates() public {
        LaunchParams memory p = _withWarmup(_plain(1_000e18, 50e18), 1);
        p.oversubscribe = true;
        p.warmup.maxWeightBps = 20_000;
        (PikaMintToken token, PikaMintSeed seed) = _launch(p);
        vm.warp(seed.seedStart());
        // 1,100 raised: 100 at 2× and 1,000 at 1×. Unweighted fill would be 90.9%; 2× × 0.909 ≥ 1, so the heavy
        // ones are filled in full and the light ones at 900 ÷ 1,000.
        address h1 = _contribute(seed, "h1", 50e18, 0, 20_000);
        address h2 = _contribute(seed, "h2", 50e18, 0, 25_000); // above the launch's maximum: 2×
        address[] memory light = new address[](20);
        for (uint256 i; i < 20; ++i) light[i] = _contribute(seed, string.concat("l", vm.toString(i)), 50e18, 0, 10_000);
        assertEq(seed.weightOf(h2), 20_000);
        (uint256 num, uint256 den) = seed.allocation();
        assertEq(num, 900e18);
        assertEq(den, 1_000e18 * 10_000);
        assertEq(seed.filledOf(h1), 50e18);
        assertEq(seed.filledOf(light[0]), 45e18);
        vm.warp(seed.deadline());
        seed.open();
        assertEq(seed.filledOf(h2), 50e18);
        _settleAll(seed, token, 22);
    }

    /// @dev Weights below 1% steps are rounded down; a launch without 允许超募 weighs everyone 1×.
    function test_weight_buckets() public {
        LaunchParams memory p = _withWarmup(_plain(10_000e18, 100e18), 1);
        p.oversubscribe = true;
        (, PikaMintSeed seed) = _launch(p);
        assertEq(seed.bucketFor(12_399), 23);
        assertEq(seed.bucketFor(9_000), 0);
        assertEq(seed.bucketFor(30_000), 50, "the launch's maximum, 1.5x");
        creator = makeAddr("creator2"); // one warm-up at a time per creator
        (, PikaMintSeed first) = _launch(_withWarmup(_plain(10_000e18, 100e18), 1));
        assertEq(first.bucketFor(15_000), 0);
    }

    /// @dev Fuzz: whatever the weights, the fills add up to the target (at most a wei short each), none is above its
    ///      contribution, and a heavier weight is never filled at a lower rate.
    function testFuzz_weightedFill(uint256 seedValue) public {
        LaunchParams memory p = _withWarmup(_plain(1_000e18, 50e18), 1);
        p.oversubscribe = true;
        p.warmup.maxWeightBps = 20_000;
        (, PikaMintSeed seed) = _launch(p);
        vm.warp(seed.seedStart());
        uint256 n = 25 + seedValue % 20;
        address[] memory users = new address[](n);
        for (uint256 i; i < n; ++i) {
            uint256 r = uint256(keccak256(abi.encode(seedValue, i)));
            uint256 amount = 1e18 + r % 49e18;
            uint256 weight = 10_000 + (r >> 128) % 10_001;
            users[i] = _contribute(seed, string.concat("u", vm.toString(i)), amount, 0, weight);
        }
        vm.assume(seed.totalRaised() > 1_000e18);
        vm.warp(seed.deadline());
        seed.open();
        uint256 sum;
        for (uint256 i; i < n; ++i) {
            uint256 c = seed.contributed(users[i]);
            uint256 f = seed.filledOf(users[i]);
            assertLe(f, c);
            sum += f;
            for (uint256 j; j < n; ++j) {
                if (seed.weightOf(users[j]) > seed.weightOf(users[i])) {
                    // f_j ÷ c_j ≥ f_i ÷ c_i, up to rounding
                    assertGe(seed.filledOf(users[j]) * c + c, f * seed.contributed(users[j]));
                }
            }
        }
        assertLe(sum, 1_000e18);
        assertGe(sum + n, 1_000e18);
    }

    // -----------------------------------------------------------------------------------------------------------
    // Helpers
    // -----------------------------------------------------------------------------------------------------------

    function _settleAll(PikaMintSeed seed, PikaMintToken token, uint256 n) private {
        seed.distribute(n);
        assertEq(seed.settledCount(), n);
        seed.burnDust();
        assertEq(IERC20(USDT).balanceOf(address(seed)), 0);
        assertEq(token.balanceOf(address(seed)), 0);
    }

    function _plain(uint256 target, uint256 cap) private view returns (LaunchParams memory p) {
        p.treasuryWallet = treasury;
        p.seedTarget = uint128(target);
        p.capPerAddress = uint128(cap);
        p.durationDays = 7;
        p.thresholdBps = 3000;
        p.treasuryBps = 2000;
        p.buyTaxBps = 100;
        p.sellTaxBps = 100;
        p.taxSplit =
            TaxSplit({ dividendBps: 0, burnBps: 5000, liquidityBps: 0, projectBps: 5000, minHoldingTokens: 0, dividendInToken: false });
        p.openPriceE18 = factory.plainPriceE18(target, 2000);
    }

    function _stair(uint256 target) private view returns (LaunchParams memory p) {
        p = _plain(target, target / 100);
        p.stair = true;
        p.openPriceE18 = target / 10_000_000;
        p.stairParams = StairParams({
            baseTickets: uint32(30 * target / 10_000e18),
            poolQuotaBps: 500,
            startTicketPrice: 10e18,
            ticketsPerRound: uint32(1500 * target / 10_000e18),
            ticketPriceStepBps: 1000,
            floorStepBps: 500,
            limitUpBps: 1500,
            alphaBps: 3000,
            walletCap: 100
        });
    }

    /// @dev 需求 3.14 defaults: two levels, about 1,000 / 300 points ±10%, 0.03 USDT a point at 10,000 (scaled),
    ///      bonus at most 4×, invitees 80%, at most 1.5×.
    function _withWarmup(LaunchParams memory p, uint16 days_) private pure returns (LaunchParams memory) {
        p.warmup = WarmupParams({
            warmDays: days_,
            levels: 2,
            directPoints: 1000,
            indirectPoints: 300,
            jitterBps: 1000,
            pointValue: uint128(uint256(p.seedTarget) * 3 / 1_000_000),
            bonusCapX: 4,
            inviteeBps: 8000,
            maxWeightBps: 15_000
        });
        return p;
    }

    function _expectInvalid(LaunchParams memory p, string memory reason) private {
        vm.expectRevert(abi.encodeWithSelector(PikaMintFactory.InvalidLaunch.selector, reason));
        factory.validateLaunch(p);
    }

    function _expectCreateFails(LaunchParams memory p, string memory reason) private {
        PikaMintToken token = _newToken();
        token.transfer(address(factory), SUPPLY);
        pendingParams = p;
        pendingToken = address(token);
        vm.expectRevert(abi.encodeWithSelector(PikaMintFactory.InvalidLaunch.selector, reason));
        factory.createLaunch(address(token));
    }

    function _launch(LaunchParams memory p) private returns (PikaMintToken token, PikaMintSeed seed) {
        token = _newToken();
        token.transfer(address(factory), SUPPLY);
        pendingParams = p;
        pendingToken = address(token);
        seed = PikaMintSeed(factory.createLaunch(address(token)));
        assertEq(seed.creator(), creator);
    }

    function _newToken() private returns (PikaMintToken token) {
        token = PikaMintToken(Clones.clone(address(tokenImpl)));
        token.initialize(
            OpenFourToken.InitArgs({
                requestId: ++nonce,
                name: "Warm Launch",
                symbol: "WRM",
                vault: address(this),
                maxSupply: SUPPLY,
                tokenUri: "",
                curveModule: makeAddr("curve"),
                tradeModule: makeAddr("trade"),
                migrateModule: makeAddr("migrate"),
                tokenModule: makeAddr("tokenModule"),
                customDataModule: address(0),
                creator: creator,
                quoteAsset: USDT,
                tokenParams: "",
                tokenImplVersion: "test"
            })
        );
    }

    function _contribute(PikaMintSeed seed, string memory name, uint256 amount, uint256 cap, uint256 weight)
        private
        returns (address a)
    {
        a = _funded(name, amount);
        uint256 until = block.timestamp + 1 hours;
        bytes memory sig = _sign(seed, a, cap, weight, until);
        vm.startPrank(a);
        IERC20(USDT).approve(address(seed), amount);
        seed.contribute(amount, cap, weight, until, sig);
        vm.stopPrank();
    }

    function _sign(PikaMintSeed seed, address account, uint256 cap, uint256 weight, uint256 until)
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
        bytes32 structHash = keccak256(abi.encode(seed.CONTRIBUTE_TYPEHASH(), account, cap, weight, until));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(signerKey, keccak256(abi.encodePacked("\x19\x01", domain, structHash)));
        return abi.encodePacked(r, s, v);
    }

    function _funded(string memory name, uint256 amount) private returns (address a) {
        a = makeAddr(name);
        deal(USDT, a, amount);
    }

    // -----------------------------------------------------------------------------------------------------------
    // OpenFour Core and the token module, as the factory reads them
    // -----------------------------------------------------------------------------------------------------------

    function tokens(address t) external view {
        OpenFourTypes.RuntimeConfig memory r;
        r.creator = creator;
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
