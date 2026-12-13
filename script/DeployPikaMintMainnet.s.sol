// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import { Script, console2 } from "forge-std/Script.sol";
import { VmSafe } from "forge-std/Vm.sol";
import { IERC20Metadata } from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import { PikaMintMarket } from "../src/PikaMintMarket.sol";
import { PikaMintConfig, Bounds } from "../src/PikaMintConfig.sol";
import { PikaMintFactory } from "../src/PikaMintFactory.sol";
import { PikaMintReclaim } from "../src/PikaMintReclaim.sol";
import { PikaMintSeed } from "../src/PikaMintSeed.sol";
import { PikaStairMint } from "../src/PikaStairMint.sol";
import { PikaMintTaxSplitter } from "../src/PikaMintTaxSplitter.sol";
import { PikaMintRouter } from "../src/PikaMintRouter.sol";
import { PikaMintLiquidity } from "../src/PikaMintLiquidity.sol";
import { PikaMintOrderBook } from "../src/PikaMintOrderBook.sol";
import { PikaMintToken } from "../src/PikaMintToken.sol";
import { IMintV2Factory } from "../src/libraries/PikaMintV2.sol";

/// @dev Read-only getters of a Safe that the pre-flight checks use.
interface IMintMainnetSafe {
    function getThreshold() external view returns (uint256);
}

/// @notice The production deployment of the Mint mode (docs/PIKA_MINT_DESIGN.md §17, docs/PIKA_MINT_APP.md) on BNB
///         Chain mainnet (chain 56): what the BSC testnet deployment (DeployPikaMintTestnet.s.sol) deploys, on real
///         assets. Standalone since 2026-12-12: nothing is registered with OpenFour and no third party has a part.
///         - The platform config (`PikaMintConfig`) belongs to OWNER_SAFE from its constructor: the deployer never
///           holds it. The config reaches no launch's funds (its notes).
///         - The factory deploys the token implementation in its constructor.
///         - The deployer binds the liquidity contract and the factory to the market, once each, in this run; nothing
///           else of it remains: no contract here has another owner, and the binds cannot be repeated.
///         - Platform fees (20% of every treasury share, the 0.3% trade fee) go to PLATFORM_RECIPIENT; QUOTA_SIGNER is
///           the server key that signs creations, seed contributions and daily ticket quotas. Nothing can be created
///           until the server signs with it.
/// @dev Fill in the CONFIG block below; `run()` refuses while a required address is zero. Simulate without
///      `--broadcast` first; sign with a CLI signer (`--ledger`, `--account <name>` or `--private-key`):
///        cd contracts/mint && forge script script/DeployPikaMintMainnet.s.sol --rpc-url "$RPC_URL" --ledger \
///          [--broadcast]
///      A broadcast writes deployments/pika-mint-bsc-mainnet.json; a simulation writes nothing. `deploy(Config)` runs
///      the same deployment for any configuration, which is how the fork test drives it
///      (test/DeployPikaMintMainnet.fork.t.sol).
contract DeployPikaMintMainnet is Script {
    // =================================================================================================================
    // CONFIG: run() refuses while any of these is address(0).
    // =================================================================================================================
    /// @dev Owner of the platform config (must be a deployed Safe): sets the quota signer, the platform recipient,
    ///      the parameter bounds and the creation pause. The platform Safe that owns
    ///      the curve deployment (2-of-3, 2026-11-12); user decision 2026-12-04.
    address internal constant OWNER_SAFE = 0xcc9C0956fF06efE7CA9F6B44fF68B2161C0Aa877;
    /// @dev Receives the platform's 20% of every treasury share, the 0.3% trade fee (as USDT, through the splitters;
    ///      must be a deployed Safe; may equal OWNER_SAFE; the owner may move it later).
    ///      The platform treasury Safe, the same as OWNER_SAFE; user decision 2026-12-04.
    address internal constant PLATFORM_RECIPIENT = 0xcc9C0956fF06efE7CA9F6B44fF68B2161C0Aa877;
    /// @dev The server's signing key for creations, seed contributions and daily ticket quotas (`PIKA_MINT_SIGNER_KEY` on the
    ///      mainnet host): an externally owned account. Generated 2026-12-04 for this purpose; the key is held only by
    ///      the Pika server and has never been used elsewhere. Its key decides what is created, who may contribute and how
    ///      many tickets a wallet may mint, within each launch's on-chain rules; it reaches no funds and refunds and
    ///      claims never need it. The owner may replace it (`setSigner`).
    address internal constant QUOTA_SIGNER = 0x5A04d41369262e75bCbdEC11B33A00762533cc32;
    /// @dev Both Safes must answer `getThreshold()` with at least this many signatures.
    uint256 internal constant MIN_SAFE_THRESHOLD = 2;
    /// @dev BNB the deployer must hold for gas; it pays nothing else. About a dozen transactions, under 35M gas in all
    ///      as forge estimates them, so 0.02 BNB covers gas prices up to ~0.5 gwei.
    uint256 internal constant GAS_RESERVE = 0.02 ether;

    // =================================================================================================================
    // BNB Chain mainnet contracts (validated on chain by the pre-flight checks)
    // =================================================================================================================
    /// @dev PancakeSwap V2's factory: its pairs keep 0.25% of a swap's input, which the Mint contracts compute with.
    address public constant V2_FACTORY = 0xcA143Ce32Fe78f1f7019d7d551a6402fC5350c73;
    /// @dev BSC-USD (Binance-Peg Tether), 18 decimals: the only quote (decision D10).
    address public constant USDT = 0x55d398326f99059fF775485246999027B3197955;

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
        address reclaimImpl;
        address tokenImpl;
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
        // The reclaim pools (盈利税回收) pay out to this router's sales only.
        d.router = new PikaMintRouter(d.market);
        d.reclaimImpl = address(new PikaMintReclaim(address(d.router)));
        d.factory = new PikaMintFactory(
            d.market, d.config, USDT, d.seedImpl, d.stairImpl, d.splitterImpl, d.reclaimImpl
        );
        d.market.bindFactory(address(d.factory));
        d.orderBook = new PikaMintOrderBook(d.market);
        d.tokenImpl = d.factory.tokenImplementation();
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
        require(V2_FACTORY.code.length != 0, "PancakeSwap V2 factory missing");
        require(USDT.code.length != 0 && IERC20Metadata(USDT).decimals() == 18, "USDT");
        require(cfg.deployer.balance >= cfg.gasReserve, "deployer holds less BNB than GAS_RESERVE");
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
        require(f.market() == m && f.config() == c && f.quote() == USDT, "factory");
        require(
            f.seedImplementation() == d.seedImpl && f.stairImplementation() == d.stairImpl
                && f.splitterImplementation() == d.splitterImpl && f.reclaimImplementation() == d.reclaimImpl,
            "factory implementations"
        );
        require(PikaMintReclaim(d.reclaimImpl).router() == address(d.router), "reclaim pool");
        require(
            PikaMintToken(d.tokenImpl).mintMarket() == address(m) && PikaMintToken(d.tokenImpl).mintFactory() == address(f),
            "token implementation"
        );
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
        console2.log("Mint factory", address(d.factory));
        console2.log("Mint router", address(d.router));
        console2.log("Mint liquidity", address(d.liquidity));
        console2.log("Mint order book", address(d.orderBook));
        console2.log("Seed implementation", d.seedImpl);
        console2.log("Stair implementation", d.stairImpl);
        console2.log("Splitter implementation", d.splitterImpl);
        console2.log("Reclaim implementation", d.reclaimImpl);
        console2.log("Token implementation", d.tokenImpl);
    }

    function _record(Config memory cfg, Deployment memory d) internal {
        string memory k = "mint";
        vm.serializeUint(k, "chainId", block.chainid);
        vm.serializeUint(k, "startBlock", d.startBlock);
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
        vm.serializeAddress(k, "reclaimImplementation", d.reclaimImpl);
        string memory out = vm.serializeAddress(k, "tokenImplementation", d.tokenImpl);
        vm.writeJson(out, OUT);
    }
}
