// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { Test } from "forge-std/Test.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { MessageHashUtils } from "@openzeppelin/contracts/utils/cryptography/MessageHashUtils.sol";
import { OpenFourTypes } from "openfour/libraries/OpenFourTypes.sol";
import { PikaMintMarket } from "../src/PikaMintMarket.sol";
import { PikaMintToken } from "../src/PikaMintToken.sol";
import { PikaMintConfig } from "../src/PikaMintConfig.sol";
import { PikaMintFactory } from "../src/PikaMintFactory.sol";
import { PikaMintSeed } from "../src/PikaMintSeed.sol";
import { PikaStairMint } from "../src/PikaStairMint.sol";
import { PikaMintTaxSplitter } from "../src/PikaMintTaxSplitter.sol";
import { PikaMintRouter } from "../src/PikaMintRouter.sol";
import { PikaMintTokenModule } from "../src/openfour/PikaMintTokenModule.sol";
import { PikaMintMigrateModule } from "../src/openfour/PikaMintMigrateModule.sol";
import { IMintV2Factory } from "../src/libraries/PikaMintV2.sol";
import { LaunchParams, StairParams, TaxSplit } from "../src/interfaces/IPikaMintLaunch.sol";

interface IMintCore {
    function signer() external view returns (address);
    function createToken(bytes memory createArgs, bytes memory signature) external payable returns (address token);
    function buyByBudget(address token, uint256 maxPayAmount, uint256 minAmountOut, uint256 options, bytes calldata)
        external
        payable;
}

interface IMintRegistry {
    function owner() external view returns (address);
    function createDeployer() external view returns (address);
    function getPreset(uint256 presetId) external view returns (OpenFourTypes.Preset memory);
    function upsertModule(
        bytes32 moduleKey,
        address implementation,
        uint8 kind,
        OpenFourTypes.ModuleMetadata calldata metadata,
        bool active
    ) external;
    function upsertTokenImpl(bytes32 tokenImplId, address implementation, string calldata version) external;
    function upsertPreset(OpenFourTypes.Preset calldata preset) external;
}

interface IMintOpenFourToken {
    function tokenPhase() external view returns (OpenFourTypes.Phase);
    function tokenModule() external view returns (address);
    function migrateModule() external view returns (address);
}

/// @notice The whole Mint path through OpenFour's real Core and Registry on a BNB Chain mainnet fork (design §14):
///         the Mint preset (our token implementation, token module and migrate module with OpenFour's standard vault,
///         curve and trade, the Mint factory as validator) is listed by pranking the Registry owner, and Core's
///         creation signer is swapped for a test key. A creation with the technical dust buy migrates in the same
///         transaction and starts the seed phase; from there the launch opens and trades on Pancake Infinity.
/// @dev Skipped without RPC_URL; PIKA_FORK_BLOCK pins a block.
contract PikaMintOpenFourForkTest is Test {
    IMintCore constant CORE = IMintCore(0xebe7b6C1089D9F72aD07f34E36d898e44E5e27f3);
    IMintRegistry constant REGISTRY = IMintRegistry(0x912CEf0C3aE9Ab6eB3Ec87cab69371cFb317Ab94);
    uint256 constant BONDING_V1 = 1_778_027_615_722;
    uint256 constant PRESET = 1_778_027_777_001;
    IMintV2Factory constant V2_FACTORY = IMintV2Factory(0xcA143Ce32Fe78f1f7019d7d551a6402fC5350c73);
    address constant USDT = 0x55d398326f99059fF775485246999027B3197955;
    address constant WBNB = 0xbb4CdB9CBd36B01bD1cBaEBF2De08d9173bc095c;
    uint256 constant SUPPLY = 1_000_000_000e18;
    uint256 constant SALE = 800_000_000e18;
    uint256 constant RAISE = 10_000e18;
    uint256 constant DUST_BUY = 0.00005e18;

    PikaMintConfig config;
    PikaMintMarket market;
    PikaMintFactory factory;
    PikaMintRouter router;
    address tokenImpl;
    uint256 signerKey = 0xA11CE5161;
    uint256 quotaKey = 0xB0B;
    address creator = makeAddr("mint-creator");
    address platform = makeAddr("platform");
    address treasury = makeAddr("treasuryWallet");
    uint256 requestId = 880_000;

    function setUp() public {
        string memory rpc = vm.envOr("RPC_URL", string(""));
        vm.skip(bytes(rpc).length == 0);
        uint256 forkBlock = vm.envOr("PIKA_FORK_BLOCK", uint256(0));
        if (forkBlock == 0) vm.createSelectFork(rpc);
        else vm.createSelectFork(rpc, forkBlock);
        assertEq(block.chainid, 56);

        config = new PikaMintConfig(address(this), vm.addr(quotaKey), platform);
        market = new PikaMintMarket(V2_FACTORY);
        PikaMintSeed seedImpl = new PikaMintSeed();
        PikaStairMint stairImpl = new PikaStairMint(market);
        PikaMintTaxSplitter splitterImpl = new PikaMintTaxSplitter(market);
        factory = new PikaMintFactory(
            market, config, USDT, address(CORE), address(seedImpl), address(stairImpl), address(splitterImpl)
        );
        market.bindFactory(address(factory));
        router = new PikaMintRouter(market);
        tokenImpl = address(new PikaMintToken(address(market), address(factory)));
        factory.bindTokenImplementation(tokenImpl);
        _listPreset(
            address(new PikaMintTokenModule(address(factory), address(CORE))),
            address(new PikaMintMigrateModule(address(factory), address(CORE)))
        );
        config.setPreset(PRESET, true);
        _swapSigner();
        deal(USDT, creator, 1e18);
        vm.prank(creator);
        IERC20(USDT).approve(address(CORE), type(uint256).max);
    }

    // -----------------------------------------------------------------------------------------------------------
    // Creation migrates in the same transaction and starts the seed phase
    // -----------------------------------------------------------------------------------------------------------

    function test_openfour_creationMigratesToSeed_6666_thenOpensAndTrades() public {
        LaunchParams memory p = _params();
        bytes32 salt = _mine6666();
        uint256 platformBefore = IERC20(USDT).balanceOf(platform);
        uint256 g = gasleft();
        address token = _create(p, salt, DUST_BUY);
        emit log_named_uint("createToken + migration + seed contract gas", g - gasleft());
        emit log_named_address("token", token);
        assertEq(uint160(token) & 0xffff, 0x6666, "address ends in 6666");
        assertEq(
            uint8(IMintOpenFourToken(token).tokenPhase()), uint8(OpenFourTypes.Phase.Migrated), "migrated at creation"
        );

        PikaMintSeed seed = PikaMintSeed(factory.seedOf(token));
        assertTrue(address(seed) != address(0), "seed contract created");
        uint256 dustTokens = IERC20(token).balanceOf(creator);
        emit log_named_uint("tokens of the technical first buy", dustTokens);
        assertGt(dustTokens, 0);
        assertLt(dustTokens, 100e18, "the dust buy is negligible");
        assertEq(IERC20(token).balanceOf(address(seed)), SUPPLY - dustTokens, "everything else in the seed contract");
        assertGt(IERC20(USDT).balanceOf(platform), platformBefore, "the dust buy's quote went to the platform");
        assertEq(
            keccak256(PikaMintTokenModule(IMintOpenFourToken(token).tokenModule()).getInitParams()),
            keccak256(abi.encode(p)),
            "the token module keeps the launch parameters"
        );
        assertEq(seed.launchParams().treasuryWallet, treasury);

        // Core trades nothing any more.
        deal(USDT, address(this), 10e18);
        IERC20(USDT).approve(address(CORE), type(uint256).max);
        vm.expectRevert();
        CORE.buyByBudget(token, 1e18, 1, 0, "");

        // Before the opening the token is guarded: the dust holder cannot seed a pool anywhere.
        assertTrue(PikaMintToken(token).guarded());

        // Seed phase to the opening.
        for (uint256 i; i < 100; ++i) {
            address a = makeAddr(string.concat("c", vm.toString(i)));
            deal(USDT, a, 100e18);
            bytes memory permit = _seedPermit(seed, a, block.timestamp + 1 hours);
            vm.startPrank(a);
            IERC20(USDT).approve(address(seed), 100e18);
            seed.contribute(100e18, 0, 10_000, block.timestamp + 1 hours, permit);
            vm.stopPrank();
        }
        seed.open();
        seed.distribute(100);
        // R28-30: what the seed and the pool do not need is burned into the Mint contract's allowance.
        assertEq(IERC20(token).balanceOf(factory.stairOf(token)), 0, "no pre-minted reserve");
        assertApproxEqAbs(
            PikaMintToken(token).mintable(), 982_000_000e18 - dustTokens, 1e6, "all but seed, pool and the dust"
        );
        assertEq(IERC20(token).totalSupply() + PikaMintToken(token).mintable(), 1_000_000_000e18, "within 1B");
        assertApproxEqAbs(IERC20(USDT).balanceOf(treasury), 1_600e18, 1e6, "80% of the 2,000 treasury share (+dust)");

        // Trading through the Mint router and a ticket Mint.
        address u = makeAddr("u");
        deal(USDT, u, 1_000e18);
        vm.startPrank(u);
        IERC20(USDT).approve(address(router), type(uint256).max);
        (uint256 spent, uint256 out) = router.buy(token, 100e18, 1, u, block.timestamp);
        vm.stopPrank();
        assertEq(spent, 100e18);
        assertEq(IERC20(token).balanceOf(u), out);
        PikaMintTaxSplitter sp = PikaMintTaxSplitter(factory.splitterOf(token));
        assertApproxEqRel(
            IERC20(token).balanceOf(address(sp)), out * 130 / 9870, 1e12, "1% buy tax and 0.3% fee to the splitter, in the token"
        );
        (uint256 sold, uint256 quoteOut) = sp.settle();
        assertGt(sold, 0);
        assertGt(quoteOut, 0.7e18, "settled into USDT");

        PikaStairMint stair = PikaStairMint(factory.stairOf(token));
        vm.startPrank(u);
        IERC20(USDT).approve(address(stair), type(uint256).max);
        uint256 minted = stair.mint(1, 10, address(0), _quota(stair, u, 10), type(uint256).max, 0, block.timestamp);
        vm.stopPrank();
        assertGt(minted, 0);
    }

    // -----------------------------------------------------------------------------------------------------------
    // The migration's cap on the first buy
    // -----------------------------------------------------------------------------------------------------------

    function test_openfour_largeCreationBuyRevertsTheCreation() public {
        uint256 before = IERC20(USDT).balanceOf(creator);
        bytes memory createArgs = abi.encode(_args(_params(), keccak256("big"), 1e18));
        bytes memory sig = _sig(createArgs);
        vm.prank(creator);
        vm.expectPartialRevert(PikaMintMigrateModule.CreationBuyTooLarge.selector);
        CORE.createToken(createArgs, sig);
        assertEq(IERC20(USDT).balanceOf(creator), before, "nothing spent");
    }

    function test_openfour_noCreationBuy_botFirstBuyCapped() public {
        address token = _create(_params(), keccak256("nobuy"), 0);
        assertEq(uint8(IMintOpenFourToken(token).tokenPhase()), uint8(OpenFourTypes.Phase.Trading));
        assertEq(factory.seedOf(token), address(0));
        address bot = makeAddr("bot");
        deal(USDT, bot, 10_000e18);
        vm.startPrank(bot);
        IERC20(USDT).approve(address(CORE), type(uint256).max);
        vm.expectPartialRevert(PikaMintMigrateModule.CreationBuyTooLarge.selector);
        CORE.buyByBudget(token, 5_000e18, 1, 0, "");
        assertEq(IERC20(token).balanceOf(bot), 0);
        CORE.buyByBudget(token, DUST_BUY, 1, 0, "");
        vm.stopPrank();
        assertEq(uint8(IMintOpenFourToken(token).tokenPhase()), uint8(OpenFourTypes.Phase.Migrated));
        assertTrue(factory.seedOf(token) != address(0), "a dust first buy starts the seed phase");
    }

    // -----------------------------------------------------------------------------------------------------------
    // Validation and authentication
    // -----------------------------------------------------------------------------------------------------------

    function test_openfour_validatorRefusesBadLaunches() public {
        LaunchParams memory p = _params();
        p.taxSplit.projectBps = 1000; // the split no longer sums to 100%
        _expectCreateRevert(_args(p, keccak256("v1"), DUST_BUY), _invalid("tax split"));

        // (No creation buy: Core would first ask for BNB with a WBNB-quoted one.)
        OpenFourTypes.CreateTokenArgs memory a = _args(_params(), keccak256("v2"), 0);
        a.initParams.quoteAsset = WBNB;
        _expectCreateRevert(a, _invalid("quote"));

        a = _args(_params(), keccak256("v3"), DUST_BUY);
        a.initParams.maxSupply = SUPPLY * 2;
        _expectCreateRevert(a, _invalid("supply"));

        config.setCreationPaused(true);
        _expectCreateRevert(
            _args(_params(), keccak256("v4"), DUST_BUY), abi.encodeWithSelector(PikaMintFactory.CreationPaused.selector)
        );
        config.setCreationPaused(false);

        config.setPreset(PRESET, false);
        _expectCreateRevert(_args(_params(), keccak256("v5"), DUST_BUY), _invalid("preset"));
        config.setPreset(PRESET, true);
        _create(_params(), keccak256("v6"), DUST_BUY);
    }

    function test_openfour_onlyTheRecordedMigrateModuleCreatesALaunch() public {
        address token = _create(_params(), keccak256("auth"), 0);
        vm.prank(makeAddr("stranger"));
        vm.expectRevert(PikaMintFactory.Unauthorized.selector);
        factory.createLaunch(token);
        // Not even the migrate module of another token.
        address other = _create(_params(), keccak256("auth2"), DUST_BUY);
        vm.prank(IMintOpenFourToken(other).migrateModule());
        vm.expectRevert(PikaMintFactory.Unauthorized.selector);
        factory.createLaunch(token);
        // And a launch is created once.
        vm.prank(IMintOpenFourToken(other).migrateModule());
        vm.expectRevert(PikaMintFactory.AlreadyLaunched.selector);
        factory.createLaunch(other);
    }

    // -----------------------------------------------------------------------------------------------------------
    // Helpers
    // -----------------------------------------------------------------------------------------------------------

    function _params() private view returns (LaunchParams memory p) {
        p.treasuryWallet = treasury;
        p.seedTarget = 10_000e18;
        p.capPerAddress = 100e18;
        p.openPriceE18 = 1e15;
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

    function _args(LaunchParams memory p, bytes32 salt, uint256 presale)
        private
        returns (OpenFourTypes.CreateTokenArgs memory a)
    {
        a.requestId = ++requestId;
        a.presetId = PRESET;
        a.validTimestamp = block.timestamp + 15 minutes;
        a.presaleQuote = presale;
        a.initParams.name = "Mint Stair";
        a.initParams.symbol = "MSTAIR";
        a.initParams.tokenUri = "https://static.four.meme/token-info/bsc/0.json";
        a.initParams.maxSupply = SUPPLY;
        a.initParams.saleAmount = SALE;
        a.initParams.raiseAmount = RAISE;
        a.initParams.quoteAsset = USDT;
        a.initParams.tokenSalt = salt;
        a.initParams.tokenParams = abi.encode(p);
    }

    function _create(LaunchParams memory p, bytes32 salt, uint256 presale) private returns (address token) {
        bytes memory createArgs = abi.encode(_args(p, salt, presale));
        bytes memory sig = _sig(createArgs);
        vm.prank(creator);
        token = CORE.createToken(createArgs, sig);
    }

    function _expectCreateRevert(OpenFourTypes.CreateTokenArgs memory a, bytes memory reason) private {
        bytes memory createArgs = abi.encode(a);
        bytes memory sig = _sig(createArgs);
        vm.prank(creator);
        vm.expectRevert(reason);
        CORE.createToken(createArgs, sig);
    }

    function _invalid(string memory reason) private pure returns (bytes memory) {
        return abi.encodeWithSelector(PikaMintFactory.InvalidLaunch.selector, reason);
    }

    function _sig(bytes memory createArgs) private view returns (bytes memory) {
        bytes32 digest =
            keccak256(abi.encodePacked("createOpenFourToken", block.chainid, creator, keccak256(createArgs)));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(signerKey, MessageHashUtils.toEthSignedMessageHash(digest));
        return abi.encodePacked(r, s, v);
    }

    /// @dev Core clones the preset's token implementation with CREATE2 from the Registry's create deployer, the
    ///      creation's `tokenSalt` as salt (Four.meme's creation API mines it the same way on mainnet).
    function _mine6666() private view returns (bytes32 salt) {
        bytes32 codeHash = keccak256(
            abi.encodePacked(hex"3d602d80600a3d3981f3363d3d373d3d3d363d73", tokenImpl, hex"5af43d82803e903d91602b57fd5bf3")
        );
        address deployer = REGISTRY.createDeployer();
        for (uint256 i; i < 2_000_000; ++i) {
            salt = keccak256(abi.encode("pika-mint-6666", i));
            if (uint160(vm.computeCreate2Address(salt, codeHash, deployer)) & 0xffff == 0x6666) return salt;
        }
        revert("no 6666 salt found");
    }

    function _seedPermit(PikaMintSeed seed, address account, uint256 until) private view returns (bytes memory) {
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
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(quotaKey, keccak256(abi.encodePacked("\x19\x01", domain, structHash)));
        return abi.encodePacked(r, s, v);
    }

    function _quota(PikaStairMint stair, address account, uint256 maxTickets) private view returns (bytes memory) {
        bytes32 domain = keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256("PikaStairMint"),
                keccak256("1"),
                block.chainid,
                address(stair)
            )
        );
        bytes32 structHash =
            keccak256(abi.encode(stair.QUOTA_TYPEHASH(), account, market.today(), maxTickets, address(0)));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(quotaKey, keccak256(abi.encodePacked("\x19\x01", domain, structHash)));
        return abi.encodePacked(r, s, v);
    }

    /// @dev Four.meme's part, pranked: the Registry owner lists our token implementation and modules as a preset like
    ///      OpenFour's "Bonding V1" (its vault, curve and trade), with the Mint factory as validator.
    function _listPreset(address tokenModule, address migrateModule) private {
        OpenFourTypes.Preset memory p = REGISTRY.getPreset(BONDING_V1);
        vm.startPrank(REGISTRY.owner());
        REGISTRY.upsertTokenImpl(keccak256("token.pika.mint"), tokenImpl, "1.0.0");
        _module("module.token.pika_mint", tokenModule, 0);
        _module("module.migrate.pika_mint", migrateModule, 4);
        p.id = PRESET;
        p.name = "Pika Mint";
        p.description = "Pika Mint: migrates on the creation buy into the seed phase";
        p.validator = address(factory);
        p.tokenModuleId = keccak256("module.token.pika_mint");
        p.migrateModuleId = keccak256("module.migrate.pika_mint");
        p.tokenImplId = keccak256("token.pika.mint");
        p.author = platform;
        REGISTRY.upsertPreset(p);
        vm.stopPrank();
    }

    function _module(string memory tag, address impl, uint8 kind) private {
        bytes32 id = keccak256(bytes(tag));
        REGISTRY.upsertModule(id, impl, kind, OpenFourTypes.ModuleMetadata(id, "1.0.0", tag, "Pika", platform, 0), true);
    }

    /// @dev Finds the storage word `signer()` reads and replaces the address in it with the test signer.
    function _swapSigner() private {
        address current = CORE.signer();
        vm.record();
        CORE.signer();
        (bytes32[] memory reads,) = vm.accesses(address(CORE));
        address next = vm.addr(signerKey);
        for (uint256 i; i < reads.length; ++i) {
            bytes32 word = vm.load(address(CORE), reads[i]);
            for (uint256 shift; shift <= 96; shift += 8) {
                if (address(uint160(uint256(word) >> shift)) != current) continue;
                uint256 mask = uint256(type(uint160).max) << shift;
                vm.store(address(CORE), reads[i], bytes32((uint256(word) & ~mask) | (uint256(uint160(next)) << shift)));
                assertEq(CORE.signer(), next, "signer swapped");
                return;
            }
        }
        revert("Core signer slot not found");
    }
}
