// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { MintCreate } from "./helpers/MintCreate.sol";
import { DeployPikaMintMainnet } from "../script/DeployPikaMintMainnet.s.sol";
import { PikaMintConfig, Bounds } from "../src/PikaMintConfig.sol";
import { PikaMintFactory } from "../src/PikaMintFactory.sol";
import { PikaMintMarket } from "../src/PikaMintMarket.sol";
import { PikaMintSeed } from "../src/PikaMintSeed.sol";
import { PikaStairMint } from "../src/PikaStairMint.sol";
import { PikaMintTaxSplitter } from "../src/PikaMintTaxSplitter.sol";
import { PikaMintToken } from "../src/PikaMintToken.sol";
import { LaunchParams, StairParams, TaxSplit } from "../src/interfaces/IPikaMintLaunch.sol";

/// @notice The Mint mainnet deployment script (script/DeployPikaMintMainnet.s.sol) on a BNB Chain mainnet fork: its
///         pre-flight refusals, the deployment and its checks, then a 登阶门票 and a plain Mint created under the
///         server's signature, opened and traded. Needs `RPC_URL` (a mainnet node).
contract DeployPikaMintMainnetForkTest is MintCreate {
    address constant USDT = 0x55d398326f99059fF775485246999027B3197955;
    address constant SAFE = 0xcc9C0956fF06efE7CA9F6B44fF68B2161C0Aa877;
    uint256 constant SUPPLY = 1_000_000_000e18;

    DeployPikaMintMainnet script;
    address deployer = makeAddr("mint-deployer");
    address creator = makeAddr("mint-creator");
    address treasury = makeAddr("treasuryWallet");
    /// @dev A fresh key: the short test keys' addresses carry EIP-7702 delegations on mainnet.
    uint256 quotaKey = uint256(keccak256("pika mint mainnet quota signer"));

    function setUp() public {
        string memory rpc = vm.envOr("RPC_URL", string(""));
        vm.skip(bytes(rpc).length == 0);
        uint256 forkBlock = vm.envOr("PIKA_FORK_BLOCK", uint256(0));
        if (forkBlock == 0) vm.createSelectFork(rpc);
        else vm.createSelectFork(rpc, forkBlock);
        script = new DeployPikaMintMainnet();
        vm.deal(deployer, 1 ether);
    }

    function _config() private view returns (DeployPikaMintMainnet.Config memory c) {
        c = script.config(deployer);
        c.quotaSigner = vm.addr(quotaKey);
    }

    // -----------------------------------------------------------------------------------------------------------------
    // Pre-flight
    // -----------------------------------------------------------------------------------------------------------------

    /// @dev The CONFIG block as written passes every pre-flight check and deploys with its own roles.
    function test_configBlockDeploysAsIs() public {
        DeployPikaMintMainnet.Config memory c = script.config(deployer);
        assertEq(c.ownerSafe, SAFE);
        assertEq(c.platformRecipient, SAFE);
        assertEq(c.quotaSigner, 0x5A04d41369262e75bCbdEC11B33A00762533cc32);
        DeployPikaMintMainnet.Deployment memory d = script.deploy(c);
        assertEq(d.config.owner(), SAFE);
        assertEq(d.config.signer(), c.quotaSigner);
        assertEq(d.config.platformRecipient(), SAFE);
    }

    function test_deployRefusesUnsafeConfigs() public {
        DeployPikaMintMainnet.Config memory c = _config();
        c.ownerSafe = makeAddr("an EOA");
        _refuses(c, "OWNER_SAFE has no code: it must be a deployed Safe");

        c = _config();
        c.platformRecipient = USDT; // code, but not a Safe
        _refuses(c, "PLATFORM_RECIPIENT does not answer getThreshold(): not a Safe");

        c = _config();
        c.minSafeThreshold = 9;
        _refuses(c, "OWNER_SAFE threshold below MIN_SAFE_THRESHOLD");

        c = _config();
        c.quotaSigner = SAFE;
        _refuses(c, "QUOTA_SIGNER must be an externally owned account");

        // An EIP-7702-delegated account still signs with its key: accepted as the signer.
        c = _config();
        c.quotaSigner = 0x0376AAc07Ad725E01357B1725B5ceC61aE10473c;
        assertGt(c.quotaSigner.code.length, 0);
        uint256 snap = vm.snapshotState();
        script.deploy(c);
        vm.revertToState(snap);

        c = _config();
        c.deployer = SAFE;
        _refuses(c, "the deployer is not a Safe");

        c = _config();
        vm.deal(deployer, c.gasReserve - 1);
        _refuses(c, "deployer holds less BNB than GAS_RESERVE");
    }

    function _refuses(DeployPikaMintMainnet.Config memory c, string memory reason) private {
        vm.expectRevert(bytes(reason));
        script.deploy(c);
    }

    // -----------------------------------------------------------------------------------------------------------------
    // Deployment, launches of both kinds
    // -----------------------------------------------------------------------------------------------------------------

    function test_deploy_launchesBothKinds() public {
        DeployPikaMintMainnet.Deployment memory d = script.deploy(_config());
        PikaMintConfig config = d.config;
        PikaMintFactory factory = d.factory;

        // The deployer keeps nothing: the config is the Safe's, the binds are done.
        assertEq(config.owner(), SAFE);
        assertEq(config.platformRecipient(), SAFE);
        assertEq(config.signer(), vm.addr(quotaKey));
        vm.startPrank(deployer);
        vm.expectRevert(PikaMintConfig.Unauthorized.selector);
        config.setCreationPaused(true);
        vm.expectRevert(PikaMintMarket.Unauthorized.selector);
        d.market.bindFactory(address(config));
        vm.expectRevert(PikaMintMarket.Unauthorized.selector);
        d.market.bindLiquidity(address(d.liquidity));
        vm.stopPrank();
        assertEq(factory.tokenImplementation(), d.tokenImpl);

        _launchStair(d);
        _launchPlain(d);
    }

    /// @dev 登阶门票: created, opened, traded, a ticket.
    function _launchStair(DeployPikaMintMainnet.Deployment memory d) private {
        PikaMintFactory factory = d.factory;
        uint256 safeBefore = IERC20(USDT).balanceOf(SAFE);
        (PikaMintToken launched, PikaMintSeed seed) = _createLaunchAs(factory, quotaKey, creator, _stairParams());
        address token = address(launched);
        assertEq(IERC20(USDT).balanceOf(SAFE), safeBefore, "a creation costs nothing but gas");
        assertEq(IERC20(token).balanceOf(address(seed)), SUPPLY, "the whole supply is the seed's");
        _fill(seed, "s");
        seed.open();
        seed.distribute(100);
        assertEq(IERC20(token).totalSupply() + PikaMintToken(token).mintable(), SUPPLY);
        assertApproxEqAbs(
            IERC20(USDT).balanceOf(SAFE) - safeBefore, 400e18, 1e15, "20% of the 2,000 treasury share"
        );

        address u = makeAddr("u");
        deal(USDT, u, 1_000e18);
        vm.startPrank(u);
        IERC20(USDT).approve(address(d.router), type(uint256).max);
        d.router.buy(token, 100e18, 1, u, block.timestamp);
        vm.stopPrank();
        (uint256 sold, uint256 quoteOut) = PikaMintTaxSplitter(factory.splitterOf(token)).settle();
        assertGt(sold, 0);
        assertGt(quoteOut, 0);
        PikaStairMint stairMint = PikaStairMint(factory.stairOf(token));
        bytes memory quota = _quota(d.market, stairMint, u, 10);
        vm.startPrank(u);
        IERC20(USDT).approve(address(stairMint), type(uint256).max);
        assertGt(stairMint.mint(1, 10, address(0), quota, type(uint256).max, 0, block.timestamp), 0, "a ticket");
        vm.stopPrank();
    }

    /// @dev A plain Mint at its fixed price: a full raise hands out the whole 1B.
    function _launchPlain(DeployPikaMintMainnet.Deployment memory d) private {
        LaunchParams memory plain = _stairParams();
        plain.stair = false;
        plain.openPriceE18 = d.factory.plainPriceE18(10_000e18, plain.treasuryBps);
        (PikaMintToken launched, PikaMintSeed plainSeed) = _createLaunchAs(d.factory, quotaKey, creator, plain);
        address plainToken = address(launched);
        _fill(plainSeed, "p");
        plainSeed.open();
        plainSeed.distribute(100);
        assertEq(IERC20(plainToken).totalSupply(), SUPPLY);
        assertLt(IERC20(plainToken).balanceOf(0x000000000000000000000000000000000000dEaD), 1e18, "nothing burned but dust");
    }

    // -----------------------------------------------------------------------------------------------------------------
    // Helpers
    // -----------------------------------------------------------------------------------------------------------------

    function _stairParams() private view returns (LaunchParams memory p) {
        p.treasuryWallet = treasury;
        p.seedTarget = 10_000e18;
        p.capPerAddress = 100e18;
        p.openPriceE18 = 1e15;
        p.durationDays = 7;
        p.thresholdBps = 3000;
        p.treasuryBps = 2000;
        p.buyTaxBps = 100;
        p.sellTaxBps = 100;
        p.taxSplit = TaxSplit({
            dividendBps: 0, burnBps: 5000, liquidityBps: 0, projectBps: 5000, minHoldingTokens: 0, dividendInToken: false
        });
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

    function _fill(PikaMintSeed seed, string memory tag) private {
        for (uint256 i; i < 100; ++i) {
            address a = makeAddr(string.concat(tag, vm.toString(i)));
            deal(USDT, a, 100e18);
            uint256 until = block.timestamp + 1 hours;
            bytes memory permit = _seedPermit(seed, a, until);
            vm.startPrank(a);
            IERC20(USDT).approve(address(seed), 100e18);
            seed.contribute(100e18, 0, 10_000, until, permit);
            vm.stopPrank();
        }
    }

    function _seedPermit(PikaMintSeed seed, address account, uint256 until) private view returns (bytes memory) {
        bytes32 structHash = keccak256(abi.encode(seed.CONTRIBUTE_TYPEHASH(), account, uint256(0), uint256(10_000), until));
        return _signTyped("PikaMintSeed", address(seed), structHash);
    }

    function _quota(PikaMintMarket market, PikaStairMint stair, address account, uint256 maxTickets)
        private
        view
        returns (bytes memory)
    {
        bytes32 structHash =
            keccak256(abi.encode(stair.QUOTA_TYPEHASH(), account, market.today(), maxTickets, address(0)));
        return _signTyped("PikaStairMint", address(stair), structHash);
    }

    function _signTyped(string memory name, address verifying, bytes32 structHash) private view returns (bytes memory) {
        bytes32 domain = keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256(bytes(name)),
                keccak256("1"),
                block.chainid,
                verifying
            )
        );
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(quotaKey, keccak256(abi.encodePacked("\x19\x01", domain, structHash)));
        return abi.encodePacked(r, s, v);
    }
}
