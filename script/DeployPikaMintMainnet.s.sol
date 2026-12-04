// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import { Script, console2 } from "forge-std/Script.sol";
import { VmSafe } from "forge-std/Vm.sol";
import { IERC20Metadata } from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import { OpenFourTypes } from "openfour/libraries/OpenFourTypes.sol";
import { IOpenFourRegistry } from "openfour/interfaces/IOpenFourRegistry.sol";
import { PikaMintMarket } from "../src/PikaMintMarket.sol";
import { PikaMintConfig, Bounds } from "../src/PikaMintConfig.sol";
import { PikaMintFactory } from "../src/PikaMintFactory.sol";
import { PikaMintSeed } from "../src/PikaMintSeed.sol";
import { PikaStairMint } from "../src/PikaStairMint.sol";
import { PikaMintTaxSplitter } from "../src/PikaMintTaxSplitter.sol";
import { PikaMintRouter } from "../src/PikaMintRouter.sol";
import { PikaMintLiquidity } from "../src/PikaMintLiquidity.sol";
import { PikaMintOrderBook } from "../src/PikaMintOrderBook.sol";
import { PikaMintToken } from "../src/PikaMintToken.sol";
import { PikaMintModuleBase } from "../src/openfour/PikaMintModuleBase.sol";
import { PikaMintTokenModule } from "../src/openfour/PikaMintTokenModule.sol";
import { IMintV2Factory } from "../src/libraries/PikaMintV2.sol";

/// @dev Read-only getters of a Safe that the pre-flight checks use.
interface IMintMainnetSafe {
    function getThreshold() external view returns (uint256);
}

interface IMintMainnetCore {
    function registry() external view returns (address);
}

/// @notice The production deployment of the Mint mode (docs/PIKA_MINT_DESIGN.md, docs/PIKA_MINT_APP.md) on BNB Chain
///         mainnet (chain 56): what the BSC testnet deployment (DeployPikaMintTestnet.s.sol) deploys, on real assets,
///         except the OpenFour listing.
///         - Four.meme owns OpenFour's mainnet Registry and FeeRouter, so this script lists nothing there: it deploys
///           the Mint token implementation and the two Mint modules (token, migrate) from the OpenFour-settings build
///           and logs what Four.meme registers (tags, kinds, the factory as the preset validator, OWNER_SAFE as the
///           author, the preset fees, and what its creation API must send). The vault, curve and trade slots are
///           OpenFour's own standard vault, bonding curve and simple trade policy, as in the live Pika preset.
///         - The platform config (`PikaMintConfig`) belongs to OWNER_SAFE from its constructor: the deployer never
///           holds it. Once Four.meme has listed the Mint preset, the Safe accepts it with `setPreset(id, true)`;
///           until then the factory refuses every creation. The config reaches no launch's funds (its notes).
///         - The deployer binds the liquidity contract and the factory to the market and the token implementation to
///           the factory, once each, in this run; nothing else of it remains: no contract here has another owner, and
///           the market's and the factory's binds cannot be repeated.
///         - Platform fees (20% of every treasury share, the 0.3% trade fee, the creation's dust buy) go to
///           PLATFORM_RECIPIENT; QUOTA_SIGNER is the server key that signs seed contributions and daily ticket quotas.
/// @dev Fill in the CONFIG block below; `run()` refuses while a required address is zero. Build the three
///      OpenFour-settings contracts first and simulate without `--broadcast`; sign with a CLI signer (`--ledger`,
///      `--account <name>` or `--private-key`):
///        cd contracts/mint && ./script/build_openfour.sh && \
///          forge script script/DeployPikaMintMainnet.s.sol --rpc-url "$RPC_URL" --ledger [--broadcast]
///      A broadcast writes deployments/pika-mint-bsc-mainnet.json; a simulation writes nothing. `deploy(Config)` runs
///      the same deployment for any configuration, which is how the fork test drives it
///      (test/DeployPikaMintMainnet.fork.t.sol).
contract DeployPikaMintMainnet is Script {
    // =================================================================================================================
    // CONFIG: run() refuses while any of these is address(0).
    // =================================================================================================================
    /// @dev Owner of the platform config (must be a deployed Safe): sets the quota signer, the platform recipient,
    ///      the presets the factory accepts, the parameter bounds and the creation pause. The platform Safe that owns
    ///      the curve deployment (2-of-3, 2026-11-12); user decision 2026-12-04.
    address internal constant OWNER_SAFE = 0xcc9C0956fF06efE7CA9F6B44fF68B2161C0Aa877;
    /// @dev Receives the platform's 20% of every treasury share, the 0.3% trade fee (as USDT, through the splitters)
    ///      and the creation's dust buy (must be a deployed Safe; may equal OWNER_SAFE; the owner may move it later).
    ///      The platform treasury Safe, the same as OWNER_SAFE; user decision 2026-12-04.
    address internal constant PLATFORM_RECIPIENT = 0xcc9C0956fF06efE7CA9F6B44fF68B2161C0Aa877;
    /// @dev The server's signing key for seed contributions and daily ticket quotas (`PIKA_MINT_SIGNER_KEY` on the
    ///      mainnet host): an externally owned account. Generated 2026-12-04 for this purpose; the key is held only by
    ///      the Pika server and has never been used elsewhere. Its key decides who may contribute and how
    ///      many tickets a wallet may mint, within each launch's on-chain rules; it reaches no funds and refunds and
    ///      claims never need it. The owner may replace it (`setSigner`).
    address internal constant QUOTA_SIGNER = 0x5A04d41369262e75bCbdEC11B33A00762533cc32;
    /// @dev Both Safes must answer `getThreshold()` with at least this many signatures.
    uint256 internal constant MIN_SAFE_THRESHOLD = 2;
    /// @dev BNB the deployer must hold for gas; it pays nothing else. 15 transactions, the largest 4.5M gas, 33.5M in
    ///      all as forge estimates them (simulated 2026-12-04: 0.0017 BNB at 0.05 gwei), so 0.02 BNB covers gas prices
    ///      up to ~0.6 gwei.
    uint256 internal constant GAS_RESERVE = 0.02 ether;

    // =================================================================================================================
    // BNB Chain mainnet contracts (validated on chain by the pre-flight checks)
    // =================================================================================================================
    address public constant OPENFOUR_CORE = 0xebe7b6C1089D9F72aD07f34E36d898e44E5e27f3;
    address public constant OPENFOUR_REGISTRY = 0x912CEf0C3aE9Ab6eB3Ec87cab69371cFb317Ab94;
    /// @dev PancakeSwap V2's factory: its pairs keep 0.25% of a swap's input, which the Mint contracts compute with.
    address public constant V2_FACTORY = 0xcA143Ce32Fe78f1f7019d7d551a6402fC5350c73;
    /// @dev BSC-USD (Binance-Peg Tether), 18 decimals: the only quote (decision D10).
    address public constant USDT = 0x55d398326f99059fF775485246999027B3197955;
    /// @dev The live Pika curve preset: the Mint preset copies its vault, curve and trade slots (OpenFour's standard
    ///      vault, bonding curve and simple trade policy).
    uint256 public constant PIKA_CURVE_PRESET = 1_778_027_615_737;
    /// @dev OpenFour's standard modules' Registry keys (`VAULT_BASIC`, `CURVE_BONDING`, `TRADE_SIMPLE`; as
    ///      contracts/script/OpenFourStandardModules.sol).
    bytes32 public constant VAULT_KEY = 0x3e7c54e066dccd796d82c61050797d9b41fc573ce6b95b1968fb6e21c9df315b;
    bytes32 public constant CURVE_KEY = 0x0e4ee145a2864ef2ac97032a3c00ed121816998110d1cf364770093ce952cb47;
    bytes32 public constant TRADE_KEY = 0x379c13a7faced71bfa110d4297fd89666ac21c3407816ab9ef26027c15dce10d;

    // =================================================================================================================
    // What Four.meme registers (the tags are what the three contracts' `descriptor()` return; keys are their keccak256)
    // =================================================================================================================
    string public constant TOKEN_IMPL_TAG = "token.pika.mint";
    string public constant TOKEN_MODULE_TAG = "module.token.pika_mint";
    string public constant MIGRATE_MODULE_TAG = "module.migrate.pika_mint";
    /// @dev Registry module kinds: Token 0, Migrate 4.
    uint8 public constant TOKEN_MODULE_KIND = 0;
    uint8 public constant MIGRATE_MODULE_KIND = 4;
    /// @dev The creation's technical first buy the server sends (`MintCreationBuy`, web `PRESALE_QUOTE`):
    ///      0.000000001 USDT, far below the migrate module's cap (`MAX_CREATION_RAISE`, 0.0001 USDT).
    uint256 public constant CREATION_DUST_BUY = 1e9;

    string internal constant OUT = "deployments/pika-mint-bsc-mainnet.json";

    struct Config {
        address deployer;
        address ownerSafe;
        address platformRecipient;
        address quotaSigner;
        uint256 minSafeThreshold;
        uint256 gasReserve;
    }

    struct Deployment {
        PikaMintConfig config;
        PikaMintMarket market;
        PikaMintFactory factory;
        PikaMintRouter router;
        PikaMintLiquidity liquidity;
        PikaMintOrderBook orderBook;
        address seedImpl;
        address stairImpl;
        address splitterImpl;
        address tokenImpl;
        address tokenModule;
        address migrateModule;
        uint256 startBlock;
    }

    /// @notice Deploys with the CONFIG block; the deployer is the CLI signer (`msg.sender` of a script run).
    function run() external returns (Deployment memory) {
        return deploy(config(msg.sender));
    }

    function config(address deployer) public pure returns (Config memory c) {
        c.deployer = deployer;
        c.ownerSafe = OWNER_SAFE;
        c.platformRecipient = PLATFORM_RECIPIENT;
        c.quotaSigner = QUOTA_SIGNER;
        c.minSafeThreshold = MIN_SAFE_THRESHOLD;
        c.gasReserve = GAS_RESERVE;
    }

    function deploy(Config memory cfg) public returns (Deployment memory d) {
        _checkConfig(cfg);
        _checkChain(cfg);
        _checkOpenFourBuild();
        d.startBlock = block.number;

        vm.startBroadcast(cfg.deployer);
        d.config = new PikaMintConfig(cfg.ownerSafe, cfg.quotaSigner, cfg.platformRecipient);
        d.market = new PikaMintMarket(IMintV2Factory(V2_FACTORY));
        // Before the factory: once the factory is bound nothing about the market changes.
        d.liquidity = new PikaMintLiquidity(d.market);
        d.market.bindLiquidity(address(d.liquidity));
        d.seedImpl = address(new PikaMintSeed());
        d.stairImpl = address(new PikaStairMint(d.market));
        d.splitterImpl = address(new PikaMintTaxSplitter(d.market));
        d.factory = new PikaMintFactory(
            d.market, d.config, USDT, OPENFOUR_CORE, d.seedImpl, d.stairImpl, d.splitterImpl
        );
        d.market.bindFactory(address(d.factory));
        d.router = new PikaMintRouter(d.market);
        d.orderBook = new PikaMintOrderBook(d.market);
        d.tokenImpl = _deployOpenFour("PikaMintToken", abi.encode(address(d.market), address(d.factory)));
        // The factory launches clones of this implementation only (audit 2026-11-29b, M-1).
        d.factory.bindTokenImplementation(d.tokenImpl);
        d.tokenModule = _deployOpenFour("PikaMintTokenModule", abi.encode(address(d.factory), OPENFOUR_CORE));
        d.migrateModule = _deployOpenFour("PikaMintMigrateModule", abi.encode(address(d.factory), OPENFOUR_CORE));
        vm.stopBroadcast();

        _verify(cfg, d);
        _log(cfg, d);
        if (vm.isContext(VmSafe.ForgeContext.ScriptBroadcast)) _record(cfg, d);
    }

    // -----------------------------------------------------------------------------------------------------------------
    // Pre-flight
    // -----------------------------------------------------------------------------------------------------------------

    function _checkConfig(Config memory cfg) internal view {
        require(
            cfg.ownerSafe != address(0) && cfg.platformRecipient != address(0) && cfg.quotaSigner != address(0),
            "CONFIG: OWNER_SAFE, PLATFORM_RECIPIENT and QUOTA_SIGNER must be set"
        );
        _requireSafe(cfg.ownerSafe, "OWNER_SAFE", cfg.minSafeThreshold);
        _requireSafe(cfg.platformRecipient, "PLATFORM_RECIPIENT", cfg.minSafeThreshold);
        require(_isEoa(cfg.quotaSigner), "QUOTA_SIGNER must be an externally owned account");
        require(cfg.deployer != cfg.ownerSafe && cfg.deployer != cfg.platformRecipient, "the deployer is not a Safe");
    }

    /// @dev No code, or only an EIP-7702 delegation designator (0xef0100 ‖ address): the signer signs with its key,
    ///      which a delegation does not change.
    function _isEoa(address a) internal view returns (bool) {
        bytes memory code = a.code;
        return code.length == 0 || (code.length == 23 && code[0] == 0xef && code[1] == 0x01 && code[2] == 0x00);
    }

    function _requireSafe(address safe, string memory name, uint256 minThreshold) internal view {
        require(safe.code.length != 0, string.concat(name, " has no code: it must be a deployed Safe"));
        (bool ok, bytes memory ret) = safe.staticcall(abi.encodeCall(IMintMainnetSafe.getThreshold, ()));
        require(ok && ret.length == 32, string.concat(name, " does not answer getThreshold(): not a Safe"));
        require(abi.decode(ret, (uint256)) >= minThreshold, string.concat(name, " threshold below MIN_SAFE_THRESHOLD"));
    }

    function _checkChain(Config memory cfg) internal view {
        require(block.chainid == 56, "BNB Chain mainnet (chain 56) only");
        require(IMintMainnetCore(OPENFOUR_CORE).registry() == OPENFOUR_REGISTRY, "OpenFour Core's registry");
        IOpenFourRegistry registry = IOpenFourRegistry(OPENFOUR_REGISTRY);
        require(registry.openFourCore() == OPENFOUR_CORE, "OpenFour Registry's core");
        require(registry.createDeployer().code.length != 0, "OpenFour create deployer");
        require(V2_FACTORY.code.length != 0, "PancakeSwap V2 factory missing");
        require(USDT.code.length != 0 && IERC20Metadata(USDT).decimals() == 18, "USDT");
        // The standard vault, curve and trade modules the Mint preset uses, as the live Pika preset has them.
        OpenFourTypes.Preset memory pika = registry.getPreset(PIKA_CURVE_PRESET);
        require(
            pika.vaultModuleId == VAULT_KEY && pika.curveModuleId == CURVE_KEY && pika.tradeModuleId == TRADE_KEY,
            "the live Pika preset's vault, curve and trade slots changed"
        );
        bytes32[3] memory keys = [VAULT_KEY, CURVE_KEY, TRADE_KEY];
        for (uint256 i; i < keys.length; ++i) {
            IOpenFourRegistry.ModuleRecord memory m = registry.getModule(keys[i]);
            require(m.active && m.beacon.code.length != 0, "OpenFour standard module not listed");
        }
        // Not yet listed: Four.meme lists the Mint tags once, for these contracts.
        require(registry.getModule(keccak256(bytes(TOKEN_MODULE_TAG))).beacon == address(0), "Mint token module tag taken");
        require(
            registry.getModule(keccak256(bytes(MIGRATE_MODULE_TAG))).beacon == address(0), "Mint migrate module tag taken"
        );
        require(cfg.deployer.balance >= cfg.gasReserve, "deployer holds less BNB than GAS_RESERVE");
    }

    /// @dev The three OpenFour-registered contracts come from `script/build_openfour.sh`: OpenFour's compiler settings,
    ///      and built from the sources as they are now (each artifact's recorded source hash is the file's).
    function _checkOpenFourBuild() internal view {
        _checkArtifact("PikaMintToken", "src/PikaMintToken.sol");
        _checkArtifact("PikaMintTokenModule", "src/openfour/PikaMintTokenModule.sol");
        _checkArtifact("PikaMintMigrateModule", "src/openfour/PikaMintMigrateModule.sol");
    }

    function _checkArtifact(string memory name, string memory source) internal view {
        string memory json = vm.readFile(_artifact(name));
        require(
            _startsWith(vm.parseJsonString(json, ".metadata.compiler.version"), "0.8.24+"),
            string.concat(name, ": not built with solc 0.8.24 (run script/build_openfour.sh)")
        );
        require(
            keccak256(bytes(vm.parseJsonString(json, ".metadata.settings.evmVersion"))) == keccak256("paris"),
            string.concat(name, ": not built for paris")
        );
        require(vm.parseJsonBool(json, ".metadata.settings.viaIR"), string.concat(name, ": not built via IR"));
        require(
            vm.parseJsonBool(json, ".metadata.settings.optimizer.enabled")
                && vm.parseJsonUint(json, ".metadata.settings.optimizer.runs") == 200,
            string.concat(name, ": not built with 200 optimizer runs")
        );
        bytes32 built = vm.parseJsonBytes32(json, string.concat(".metadata.sources['", source, "'].keccak256"));
        require(
            built == keccak256(bytes(vm.readFile(source))),
            string.concat(name, ": the OpenFour build is stale (run script/build_openfour.sh)")
        );
    }

    function _artifact(string memory name) private pure returns (string memory) {
        return string.concat("out-openfour/", name, ".sol/", name, ".json");
    }

    function _startsWith(string memory s, string memory prefix) private pure returns (bool) {
        bytes memory a = bytes(s);
        bytes memory b = bytes(prefix);
        if (a.length < b.length) return false;
        for (uint256 i; i < b.length; ++i) {
            if (a[i] != b[i]) return false;
        }
        return true;
    }

    /// @dev One of the three contracts from the OpenFour-settings build, with its constructor arguments.
    function _deployOpenFour(string memory name, bytes memory args) private returns (address a) {
        bytes memory code = abi.encodePacked(vm.getCode(_artifact(name)), args);
        assembly ("memory-safe") {
            a := create(0, add(code, 0x20), mload(code))
        }
        require(a != address(0), string.concat("deploy failed: ", name));
    }

    // -----------------------------------------------------------------------------------------------------------------
    // Post-deployment checks
    // -----------------------------------------------------------------------------------------------------------------

    function _verify(Config memory cfg, Deployment memory d) internal view {
        PikaMintConfig c = d.config;
        require(c.owner() == cfg.ownerSafe && c.pendingOwner() == address(0), "config owner");
        require(c.signer() == cfg.quotaSigner && c.platformRecipient() == cfg.platformRecipient, "config roles");
        require(!c.creationPaused(), "creation paused");
        require(keccak256(abi.encode(c.bounds())) == keccak256(abi.encode(c.hardLimits())), "bounds: the hard limits");

        PikaMintMarket m = d.market;
        require(address(m.pairFactory()) == V2_FACTORY && m.deployer() == cfg.deployer, "market");
        require(m.factory() == address(d.factory) && m.liquidity() == address(d.liquidity), "market binds");
        require(d.liquidity.market() == m, "liquidity");
        require(d.router.market() == m && d.orderBook.market() == m, "router and order book");

        PikaMintFactory f = d.factory;
        require(f.market() == m && f.config() == c && f.quote() == USDT && f.core() == OPENFOUR_CORE, "factory");
        require(
            f.seedImplementation() == d.seedImpl && f.stairImplementation() == d.stairImpl
                && f.splitterImplementation() == d.splitterImpl,
            "factory implementations"
        );
        require(f.tokenImplementation() == d.tokenImpl, "token implementation bound");
        require(
            PikaMintToken(d.tokenImpl).mintMarket() == address(m) && PikaMintToken(d.tokenImpl).mintFactory() == address(f),
            "token implementation"
        );
        address[2] memory modules = [d.tokenModule, d.migrateModule];
        for (uint256 i; i < modules.length; ++i) {
            require(
                PikaMintModuleBase(modules[i]).factory() == address(f)
                    && PikaMintModuleBase(modules[i]).fourCore() == OPENFOUR_CORE,
                "module"
            );
        }
        _requireTag(d.tokenModule, TOKEN_MODULE_TAG);
        _requireTag(d.migrateModule, MIGRATE_MODULE_TAG);
        // The three are the OpenFour build's code, byte for byte but for the constructor's immutables.
        require(d.tokenImpl.code.length == vm.getDeployedCode(_artifact("PikaMintToken")).length, "token code");
    }

    function _requireTag(address module, string memory tag) private view {
        (, string memory t,) = PikaMintTokenModule(module).descriptor();
        require(keccak256(bytes(t)) == keccak256(bytes(tag)), string.concat("module tag: ", tag));
    }

    // -----------------------------------------------------------------------------------------------------------------
    // Output
    // -----------------------------------------------------------------------------------------------------------------

    function _log(Config memory cfg, Deployment memory d) internal pure {
        console2.log("=== Pika Mint on BNB Chain mainnet ===");
        console2.log("Deployer (binds once, keeps nothing)", cfg.deployer);
        console2.log("Start block (the server's mint.startBlock)", d.startBlock);
        console2.log("Platform config (owner OWNER_SAFE)", address(d.config));
        console2.log("Owner Safe", cfg.ownerSafe);
        console2.log("Platform recipient", cfg.platformRecipient);
        console2.log("Quota signer", cfg.quotaSigner);
        console2.log("Mint market", address(d.market));
        console2.log("Mint factory (preset validator)", address(d.factory));
        console2.log("Mint router", address(d.router));
        console2.log("Mint liquidity", address(d.liquidity));
        console2.log("Mint order book", address(d.orderBook));
        console2.log("Seed implementation", d.seedImpl);
        console2.log("Stair implementation", d.stairImpl);
        console2.log("Splitter implementation", d.splitterImpl);
        console2.log("FOR FOUR.MEME: token implementation", d.tokenImpl);
        console2.log("FOR FOUR.MEME:   tag", TOKEN_IMPL_TAG);
        console2.log("FOR FOUR.MEME: token module (kind 0)", d.tokenModule);
        console2.log("FOR FOUR.MEME:   tag", TOKEN_MODULE_TAG);
        console2.log("FOR FOUR.MEME: migrate module (kind 4)", d.migrateModule);
        console2.log("FOR FOUR.MEME:   tag", MIGRATE_MODULE_TAG);
        console2.log("FOR FOUR.MEME: preset vault / curve / trade: VAULT_BASIC / CURVE_BONDING / TRADE_SIMPLE (as preset 1778027615737)");
        console2.log("FOR FOUR.MEME: preset validator (the Mint factory)", address(d.factory));
        console2.log("FOR FOUR.MEME: preset author", cfg.ownerSafe);
        console2.log("FOR FOUR.MEME: preset customDataId 0; preset fees protocol 50 bps + developer 50 bps, partner share 50%");
        console2.log("FOR FOUR.MEME: creation API: quote USDT, maxSupply 1e27, saleAmount 8e26, raiseAmount 1e22");
        console2.log("FOR FOUR.MEME: creation API: vault/curve/trade/migrate/customData params empty, presale (wei)", CREATION_DUST_BUY);
        console2.log("THEN OWNER_SAFE: config.setPreset(<the Mint preset id>, true)", address(d.config));
    }

    function _record(Config memory cfg, Deployment memory d) internal {
        string memory k = "mint";
        vm.serializeUint(k, "chainId", block.chainid);
        vm.serializeUint(k, "startBlock", d.startBlock);
        vm.serializeUint(k, "presetId", 0);
        vm.serializeAddress(k, "core", OPENFOUR_CORE);
        vm.serializeAddress(k, "registry", OPENFOUR_REGISTRY);
        vm.serializeAddress(k, "quote", USDT);
        vm.serializeAddress(k, "pairFactory", V2_FACTORY);
        vm.serializeAddress(k, "deployer", cfg.deployer);
        vm.serializeAddress(k, "ownerSafe", cfg.ownerSafe);
        vm.serializeAddress(k, "platformRecipient", cfg.platformRecipient);
        vm.serializeAddress(k, "quotaSigner", cfg.quotaSigner);
        vm.serializeAddress(k, "config", address(d.config));
        vm.serializeAddress(k, "market", address(d.market));
        vm.serializeAddress(k, "factory", address(d.factory));
        vm.serializeAddress(k, "router", address(d.router));
        vm.serializeAddress(k, "liquidity", address(d.liquidity));
        vm.serializeAddress(k, "orderBook", address(d.orderBook));
        vm.serializeAddress(k, "seedImplementation", d.seedImpl);
        vm.serializeAddress(k, "stairImplementation", d.stairImpl);
        vm.serializeAddress(k, "splitterImplementation", d.splitterImpl);
        vm.serializeAddress(k, "tokenImplementation", d.tokenImpl);
        vm.serializeAddress(k, "tokenModule", d.tokenModule);
        string memory out = vm.serializeAddress(k, "migrateModule", d.migrateModule);
        vm.writeJson(out, OUT);
    }
}
