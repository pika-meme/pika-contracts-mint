// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import { Test } from "forge-std/Test.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { MessageHashUtils } from "@openzeppelin/contracts/utils/cryptography/MessageHashUtils.sol";
import { OpenFourTypes } from "openfour/libraries/OpenFourTypes.sol";
import { DeployPikaMintMainnet } from "../script/DeployPikaMintMainnet.s.sol";
import { PikaMintConfig, Bounds } from "../src/PikaMintConfig.sol";
import { PikaMintFactory } from "../src/PikaMintFactory.sol";
import { PikaMintMarket } from "../src/PikaMintMarket.sol";
import { PikaMintSeed } from "../src/PikaMintSeed.sol";
import { PikaStairMint } from "../src/PikaStairMint.sol";
import { PikaMintTaxSplitter } from "../src/PikaMintTaxSplitter.sol";
import { PikaMintToken } from "../src/PikaMintToken.sol";
import { LaunchParams, StairParams, TaxSplit } from "../src/interfaces/IPikaMintLaunch.sol";

interface IMintDeployCoreT {
    function signer() external view returns (address);
    function createToken(bytes memory createArgs, bytes memory signature) external payable returns (address token);
}

interface IMintDeployRegistryT {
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

interface IMintDeployOpenFourTokenT {
    function tokenPhase() external view returns (OpenFourTypes.Phase);
}

/// @notice The Mint mainnet deployment script (script/DeployPikaMintMainnet.s.sol) on a BNB Chain mainnet fork: its
///         pre-flight refusals, the deployment and its checks, then Four.meme's part as the script logs it (pranked
///         as the Registry owner, with Core's creation signer swapped for a test key), the Safe's `setPreset`, and a
///         登阶门票 and a plain Mint created through the real OpenFour Core with the server's dust buy, opened and
///         traded. Needs `script/build_openfour.sh` first and `RPC_URL` (a mainnet node).
contract DeployPikaMintMainnetForkTest is Test {
    IMintDeployCoreT constant CORE = IMintDeployCoreT(0xebe7b6C1089D9F72aD07f34E36d898e44E5e27f3);
    IMintDeployRegistryT constant REGISTRY = IMintDeployRegistryT(0x912CEf0C3aE9Ab6eB3Ec87cab69371cFb317Ab94);
    address constant USDT = 0x55d398326f99059fF775485246999027B3197955;
    address constant SAFE = 0xcc9C0956fF06efE7CA9F6B44fF68B2161C0Aa877;
    uint256 constant SUPPLY = 1_000_000_000e18;
    /// @dev A preset id for the fork (Four.meme picks the real one).
    uint256 constant PRESET = 1_778_027_777_042;

    DeployPikaMintMainnet script;
    address deployer = makeAddr("mint-deployer");
    address creator = makeAddr("mint-creator");
    address treasury = makeAddr("treasuryWallet");
    uint256 coreSignerKey = 0xC0DE5161;
    /// @dev A fresh key: the short test keys' addresses carry EIP-7702 delegations on mainnet.
    uint256 quotaKey = uint256(keccak256("pika mint mainnet quota signer"));
    uint256 requestId = 990_000;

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
    // Deployment, Four.meme's listing, the Safe, launches through the real Core
    // -----------------------------------------------------------------------------------------------------------------

    function test_deploy_listed_launchesBothKinds() public {
        DeployPikaMintMainnet.Deployment memory d = script.deploy(_config());
        PikaMintConfig config = d.config;
        PikaMintFactory factory = d.factory;

        // The deployer keeps nothing: the config is the Safe's, the binds are done.
        assertEq(config.owner(), SAFE);
        assertEq(config.platformRecipient(), SAFE);
        assertEq(config.signer(), vm.addr(quotaKey));
        vm.startPrank(deployer);
        vm.expectRevert(PikaMintConfig.Unauthorized.selector);
        config.setPreset(PRESET, true);
        vm.expectRevert(PikaMintMarket.Unauthorized.selector);
        d.market.bindFactory(address(config));
        vm.expectRevert(PikaMintMarket.Unauthorized.selector);
        d.market.bindLiquidity(address(d.liquidity));
        vm.expectRevert(PikaMintFactory.Unauthorized.selector);
        factory.bindTokenImplementation(d.tokenImpl);
        vm.stopPrank();

        // Four.meme lists what the script logged.
        _listAsFourMeme(d);
        _swapCoreSigner();
        deal(USDT, creator, 1e18);
        vm.prank(creator);
        IERC20(USDT).approve(address(CORE), type(uint256).max);

        // Until the Safe accepts the preset, the factory refuses the creation.
        bytes32 salt = _mine6666(d.tokenImpl);
        _expectCreateRevert(_stairParams(), salt, abi.encodeWithSelector(PikaMintFactory.InvalidLaunch.selector, "preset"));
        vm.prank(SAFE);
        config.setPreset(PRESET, true);

        _launchStair(d, salt);
        _launchPlain(d);
    }

    /// @dev 登阶门票: created with the server's dust buy, migrated in the same transaction, opened, traded, a ticket.
    function _launchStair(DeployPikaMintMainnet.Deployment memory d, bytes32 salt) private {
        PikaMintFactory factory = d.factory;
        uint256 safeBefore = IERC20(USDT).balanceOf(SAFE);
        address token = _create(_stairParams(), salt);
        assertEq(uint160(token) & 0xffff, 0x6666, "address ends in 6666");
        assertEq(uint8(IMintDeployOpenFourTokenT(token).tokenPhase()), uint8(OpenFourTypes.Phase.Migrated));
        uint256 dust = IERC20(USDT).balanceOf(SAFE) - safeBefore;
        assertGt(dust, 0, "the dust buy's quote reached the platform recipient");
        assertLe(dust, script.CREATION_DUST_BUY());
        PikaMintSeed seed = PikaMintSeed(factory.seedOf(token));
        assertGe(IERC20(token).balanceOf(address(seed)), SUPPLY - 1e18, "the supply but a speck is the seed's");
        _fill(seed, "s");
        seed.open();
        seed.distribute(100);
        assertEq(IERC20(token).totalSupply() + PikaMintToken(token).mintable(), SUPPLY);
        assertApproxEqAbs(
            IERC20(USDT).balanceOf(SAFE) - safeBefore - dust, 400e18, 1e15, "20% of the 2,000 treasury share"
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
        address plainToken = _create(plain, bytes32(uint256(7)));
        PikaMintSeed plainSeed = PikaMintSeed(d.factory.seedOf(plainToken));
        _fill(plainSeed, "p");
        plainSeed.open();
        plainSeed.distribute(100);
        assertEq(IERC20(plainToken).totalSupply(), SUPPLY);
        assertLt(IERC20(plainToken).balanceOf(0x000000000000000000000000000000000000dEaD), 1e18, "nothing burned but dust");
    }

    // -----------------------------------------------------------------------------------------------------------------
    // Helpers
    // -----------------------------------------------------------------------------------------------------------------

    /// @dev Four.meme's part, as the script logs it: the tags and kinds, the live Pika preset's vault, curve and trade,
    ///      the Mint factory as validator, OWNER_SAFE as author.
    function _listAsFourMeme(DeployPikaMintMainnet.Deployment memory d) private {
        OpenFourTypes.Preset memory p = REGISTRY.getPreset(script.PIKA_CURVE_PRESET());
        vm.startPrank(REGISTRY.owner());
        REGISTRY.upsertTokenImpl(keccak256(bytes(script.TOKEN_IMPL_TAG())), d.tokenImpl, "1.0.0");
        _module(script.TOKEN_MODULE_TAG(), d.tokenModule, script.TOKEN_MODULE_KIND());
        _module(script.MIGRATE_MODULE_TAG(), d.migrateModule, script.MIGRATE_MODULE_KIND());
        p.id = PRESET;
        p.name = "Pika Mint";
        p.description = "Pika Mint";
        p.version = "1.0.0";
        p.active = true;
        p.createEnabled = true;
        p.validator = address(d.factory);
        p.tokenModuleId = keccak256(bytes(script.TOKEN_MODULE_TAG()));
        p.migrateModuleId = keccak256(bytes(script.MIGRATE_MODULE_TAG()));
        p.tokenImplId = keccak256(bytes(script.TOKEN_IMPL_TAG()));
        p.customDataId = bytes32(0);
        p.author = SAFE;
        REGISTRY.upsertPreset(p);
        vm.stopPrank();
    }

    function _module(string memory tag, address impl, uint8 kind) private {
        bytes32 id = keccak256(bytes(tag));
        REGISTRY.upsertModule(id, impl, kind, OpenFourTypes.ModuleMetadata(id, "1.0.0", tag, "Pika", SAFE, 0), true);
    }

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

    /// @dev What the server asks Four.meme's creation API for: the fixed curve, empty module parameters, the dust buy.
    function _args(LaunchParams memory p, bytes32 salt) private returns (bytes memory) {
        OpenFourTypes.CreateTokenArgs memory a;
        a.requestId = ++requestId;
        a.presetId = PRESET;
        a.validTimestamp = block.timestamp + 15 minutes;
        a.presaleQuote = script.CREATION_DUST_BUY();
        a.initParams.name = "Mint Mainnet";
        a.initParams.symbol = "MMAIN";
        a.initParams.tokenUri = "https://static.four.meme/token-info/bsc/0.json";
        a.initParams.maxSupply = SUPPLY;
        a.initParams.saleAmount = 800_000_000e18;
        a.initParams.raiseAmount = 10_000e18;
        a.initParams.quoteAsset = USDT;
        a.initParams.tokenSalt = salt;
        a.initParams.tokenParams = abi.encode(p);
        return abi.encode(a);
    }

    function _create(LaunchParams memory p, bytes32 salt) private returns (address token) {
        bytes memory createArgs = _args(p, salt);
        bytes memory sig = _sig(createArgs);
        vm.prank(creator);
        token = CORE.createToken(createArgs, sig);
    }

    function _expectCreateRevert(LaunchParams memory p, bytes32 salt, bytes memory reason) private {
        bytes memory createArgs = _args(p, salt);
        bytes memory sig = _sig(createArgs);
        vm.prank(creator);
        vm.expectRevert(reason);
        CORE.createToken(createArgs, sig);
        --requestId;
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

    function _sig(bytes memory createArgs) private view returns (bytes memory) {
        bytes32 digest =
            keccak256(abi.encodePacked("createOpenFourToken", block.chainid, creator, keccak256(createArgs)));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(coreSignerKey, MessageHashUtils.toEthSignedMessageHash(digest));
        return abi.encodePacked(r, s, v);
    }

    function _mine6666(address tokenImpl) private view returns (bytes32 salt) {
        bytes32 codeHash = keccak256(
            abi.encodePacked(hex"3d602d80600a3d3981f3363d3d373d3d3d363d73", tokenImpl, hex"5af43d82803e903d91602b57fd5bf3")
        );
        address createDeployer = REGISTRY.createDeployer();
        for (uint256 i; i < 2_000_000; ++i) {
            salt = keccak256(abi.encode("pika-mint-mainnet-6666", i));
            if (uint160(vm.computeCreate2Address(salt, codeHash, createDeployer)) & 0xffff == 0x6666) return salt;
        }
        revert("no 6666 salt found");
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

    /// @dev Finds the storage word `signer()` reads and replaces the address in it with the test signer.
    function _swapCoreSigner() private {
        address current = CORE.signer();
        vm.record();
        CORE.signer();
        (bytes32[] memory reads,) = vm.accesses(address(CORE));
        address next = vm.addr(coreSignerKey);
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
