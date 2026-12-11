// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { Clones } from "@openzeppelin/contracts/proxy/Clones.sol";
import { PikaMintArgs } from "./libraries/PikaMintArgs.sol";
import { OpenFourTypes } from "openfour/libraries/OpenFourTypes.sol";
import { IOpenFourPresetValidator } from "openfour/interfaces/IOpenFourPresetValidator.sol";
import { IOpenFourTokenModule } from "openfour/interfaces/IOpenFourTokenModule.sol";
import { PikaMintMarket } from "./PikaMintMarket.sol";
import { IMintV2Factory, IMintV2Pair } from "./libraries/PikaMintV2.sol";
import { PikaMintConfig, Bounds } from "./PikaMintConfig.sol";
import { PikaMintToken } from "./PikaMintToken.sol";
import { PikaMintSeed } from "./PikaMintSeed.sol";
import { PikaStairMint } from "./PikaStairMint.sol";
import { PikaMintTaxSplitter } from "./PikaMintTaxSplitter.sol";
import { LaunchParams, StairParams, TaxSplit, WarmupParams } from "./interfaces/IPikaMintLaunch.sol";

/// @notice The hub of the Mint mode (design §3, §14): the Mint preset's validator on OpenFour, receives each launch's
///         supply from its migration (in the token's creation transaction) and creates its seed contract; at the
///         opening registers its PancakeSwap pair with the Mint market and creates its Mint contract (登阶门票) and tax splitter,
///         then opens the token's market. It never holds anyone's funds beyond the instant it forwards them.
/// @dev Launch parameters (the token module's `tokenParams`, `abi.encode(LaunchParams)`) are checked against the
///      requirement's ranges (需求 3.11.1 参数总表) when Core creates the token and again when the launch is created
///      here, and fixed: nobody can change a launch afterwards. A launch is accepted only from the migrate module
///      Core's own record names for the token, under a preset the platform config lists. The ranges are the platform
///      config's bounds (`PikaMintConfig.bounds`), which the platform may only narrow inside the requirement's hard
///      limits (需求 第八节). And only for a token that is an EIP-1167 clone of the one `PikaMintToken`
///      implementation bound here (audit 2026-11-29b, M-1): which token code a preset creates is OpenFour
///      Registry's to say, and a launch's funds must not rest on it.
contract PikaMintFactory is IOpenFourPresetValidator {
    using SafeERC20 for IERC20;

    /// @notice Every Mint token is created with the requirement's fixed 1B supply (minted once, at creation).
    uint256 public constant SUPPLY = 1_000_000_000e18;
    /// @notice OpenFour's curve for the creation's technical first buy, fixed (audit 2026-11-28, H-1): it sells 800M of
    ///         the supply for 10,000 USDT, so the most that buy can spend (`PikaMintMigrateModule.MAX_CREATION_RAISE`,
    ///         0.0001 USDT) takes about 31 tokens. Any other sizing would price that buy differently — a small raise
    ///         amount hands its buyer most of the supply for a fraction of a cent.
    uint256 public constant CURVE_SALE = 800_000_000e18;
    uint256 public constant CURVE_RAISE = 10_000e18;
    /// @notice The most the creation's first buy may have taken out of the supply before the launch is created here:
    ///         1,000 tokens (a millionth of the supply). Checked on what the factory actually received, whatever the
    ///         curve and its parameters were.
    uint256 public constant MAX_CREATION_TOKENS = 1_000e18;
    /// @notice And the most those tokens may be worth at the launch's open price: 1 USDT (a ten-thousandth of the
    ///         seed target). The curve sells at about 0.0000032 USDT per token whatever the open price is, which goes
    ///         up to 1,000 USDT: there 0.00005 USDT buys 15.5 tokens, more than the whole pool holds (audit
    ///         2026-11-28, H-1). The creation buy must be sized to the open price (0.000000001 USDT buys 0.00031
    ///         tokens: 0.31 USDT at the highest price).
    uint256 public constant MAX_CREATION_VALUE = 1e18;
    /// @notice 种子期目标 range (需求 3.14 第一节): a plain Mint's price is fixed from the target (R28-29), and the
    ///         ticket defaults scale with target ÷ `TARGET_UNIT`.
    uint256 public constant MIN_SEED_TARGET = 1_000e18;
    uint256 public constant MAX_SEED_TARGET = 1_000_000e18;
    uint256 public constant TARGET_UNIT = 10_000e18;
    /// @notice 每地址基础认购上限: 10 USDT ～ target × 5%.
    uint256 public constant MIN_CAP_PER_ADDRESS = 10e18;
    uint256 public constant MAX_CAP_BPS = 500;
    /// @notice 登阶门票开池价 at least half the default target ÷ 10M (需求 3.14 第一节): target ÷ 20M per token.
    uint256 public constant MIN_OPEN_PRICE_DIVISOR = 20_000_000;
    /// @notice 预热天数 at most 90; a creator's next warm-up waits this long after it cancels one (需求 3.14 第七节).
    uint256 public constant MAX_WARM_DAYS = 90;
    uint256 public constant CANCEL_COOLDOWN = 7 days;
    /// @notice 分红最低持仓 at most 10% of the supply, in whole tokens (Pika's dividend app rule).
    uint256 public constant MAX_MIN_HOLDING_TOKENS = 100_000_000;

    PikaMintMarket public immutable market;
    PikaMintConfig public immutable config;
    address public immutable deployer;
    /// @notice The only quote asset (USDT, decision D10).
    address public immutable quote;
    /// @notice OpenFour Core: its record of a token says which migrate module may hand that token's launch here.
    address public immutable core;
    address public immutable seedImplementation;
    address public immutable stairImplementation;
    address public immutable splitterImplementation;

    /// @notice The `PikaMintToken` implementation every launch's token must be a clone of, bound once by the
    ///         deployer (the implementation is built with this factory's address, so it comes after it); nothing
    ///         can change it afterwards. No launch is created before it is bound.
    address public tokenImplementation;
    /// @dev The code hash of an EIP-1167 clone of `tokenImplementation`.
    bytes32 private tokenCloneHash;

    mapping(address token => address) public seedOf;
    mapping(address token => address) public stairOf;
    mapping(address token => address) public splitterOf;
    /// @notice A creator's warm-up in progress ends (its seed starts) then: until then it may not create another
    ///         launch with a warm-up (需求 3.14 第七节: 同一钱包同时最多 1 个预热中项目). Cleared by a cancel.
    mapping(address creator => uint64) public warmingUntil;
    /// @notice After a cancel, a creator's next launch with a warm-up waits until then.
    mapping(address creator => uint64) public warmBlockedUntil;

    error Unauthorized();
    error InvalidLaunch(string reason);
    error CreationPaused();
    error AlreadyLaunched();

    event TokenImplementationBound(address implementation);
    event LaunchCreated(
        address indexed token, address indexed seed, LaunchParams params, uint64 seedStart, uint64 deadline
    );
    event WarmupCancelled(address indexed token, address indexed creator, uint64 blockedUntil);
    event CreationDust(address indexed token, address indexed to, uint256 amount);
    event MarketOpened(
        address indexed token, address indexed seed, address indexed stair, address splitter, address pair, uint64 guardUntil
    );

    constructor(
        PikaMintMarket market_,
        PikaMintConfig config_,
        address quote_,
        address core_,
        address seedImplementation_,
        address stairImplementation_,
        address splitterImplementation_
    ) {
        market = market_;
        config = config_;
        deployer = msg.sender;
        quote = quote_;
        core = core_;
        seedImplementation = seedImplementation_;
        stairImplementation = stairImplementation_;
        splitterImplementation = splitterImplementation_;
    }

    /// @notice The deployer names the token implementation, once: a `PikaMintToken` built for this factory and its
    ///         market.
    function bindTokenImplementation(address implementation) external {
        if (msg.sender != deployer || tokenImplementation != address(0)) revert Unauthorized();
        if (
            implementation.code.length == 0 || PikaMintToken(implementation).mintFactory() != address(this)
                || PikaMintToken(implementation).mintMarket() != address(market)
        ) revert InvalidLaunch("token implementation");
        tokenImplementation = implementation;
        tokenCloneHash =
            keccak256(abi.encodePacked(hex"363d3d373d3d3d363d73", implementation, hex"5af43d82803e903d91602b57fd5bf3"));
        emit TokenImplementationBound(implementation);
    }

    /// @notice Whether `token`'s code is exactly an EIP-1167 clone of the bound implementation (how OpenFour Core's
    ///         create deployer makes a preset's token): the audited code, the market and factory it was built
    ///         with, and nothing else.
    function isLaunchToken(address token) public view returns (bool) {
        bytes32 expected = tokenCloneHash;
        return expected != bytes32(0) && token.codehash == expected;
    }

    // ---------------------------------------------------------------------------------------------------------
    // Creation (OpenFour)
    // ---------------------------------------------------------------------------------------------------------

    /// @notice OpenFour's preset validator: Core calls it before it creates a token of the Mint preset. The quote must
    ///         be USDT, the supply 1B, the curve the fixed sizing (`CURVE_SALE`, `CURVE_RAISE`) with no module
    ///         parameters (OpenFour's vault, curve and trade policy and the Mint migrate module take none; the preset
    ///         has no custom data module) and `tokenParams` a valid `LaunchParams`; refused while creation is paused
    ///         or before the token implementation is bound.
    function validate(uint256 presetId, OpenFourTypes.TokenInitParams calldata p) external view {
        if (tokenCloneHash == bytes32(0)) revert InvalidLaunch("token implementation");
        if (!config.presetAllowed(presetId)) revert InvalidLaunch("preset");
        if (config.creationPaused()) revert CreationPaused();
        if (p.quoteAsset != quote) revert InvalidLaunch("quote");
        if (p.maxSupply != SUPPLY) revert InvalidLaunch("supply");
        if (p.saleAmount != CURVE_SALE || p.raiseAmount != CURVE_RAISE) revert InvalidLaunch("curve");
        if (
            p.vaultParams.length != 0 || p.curveParams.length != 0 || p.tradeParams.length != 0
                || p.migrateParams.length != 0 || p.customDataParams.length != 0
        ) revert InvalidLaunch("module params");
        _validate(abi.decode(p.tokenParams, (LaunchParams)));
    }

    /// @notice The launch's migrate module hands the token's supply here in its creation transaction (and the quote of
    ///         the technical first buy that triggered the migration); the factory creates the seed contract, forwards
    ///         the supply to it and the quote dust to the platform.
    /// @dev The caller must be the migrate module Core's record names for `token`, under a listed preset, and the
    ///      token a clone of the bound implementation (audit 2026-11-29b, M-1: not merely one that names this
    ///      factory). The parameters are read from the token's module and checked again. The factory must have
    ///      received the whole 1B supply but at most `MAX_CREATION_TOKENS`, worth at most `MAX_CREATION_VALUE` at the
    ///      open price (audit 2026-11-28, H-1): the seed phase's contributors pay for a pool nobody else holds tokens
    ///      against, and this does not rest on the creation's signer or on how OpenFour's curve priced the first buy.
    function createLaunch(address token) external returns (address seed) {
        OpenFourTypes.RuntimeConfig memory r = coreRecord(token);
        if (
            !r.exists || msg.sender != r.migrateModule || r.quoteAsset != quote || !config.presetAllowed(r.presetId)
                || !isLaunchToken(token)
        ) revert Unauthorized();
        if (config.creationPaused()) revert CreationPaused();
        if (seedOf[token] != address(0)) revert AlreadyLaunched();
        LaunchParams memory p = abi.decode(IOpenFourTokenModule(r.tokenModule).getInitParams(), (LaunchParams));
        _validate(p);
        uint256 supply = IERC20(token).balanceOf(address(this));
        if (IERC20(token).totalSupply() != SUPPLY) revert InvalidLaunch("creation tokens");
        uint256 taken = SUPPLY - supply;
        // At most 1,000e18 tokens times at most 1,000e18 (the highest open price): no overflow.
        if (taken > MAX_CREATION_TOKENS || taken * p.openPriceE18 / 1e18 > MAX_CREATION_VALUE) {
            revert InvalidLaunch("creation tokens");
        }
        _claimPair(token);
        // forge-lint: disable-next-line(unsafe-typecast)
        uint64 seedStart = uint64(block.timestamp);
        if (p.warmup.warmDays != 0) {
            // The seed starts on the hour (Singapore time's hours are UTC's) after the warm-up's days.
            uint256 end = block.timestamp + uint256(p.warmup.warmDays) * 1 days;
            // forge-lint: disable-next-line(unsafe-typecast)
            seedStart = uint64((end + 1 hours - 1) / 1 hours * 1 hours);
            address creator = r.creator;
            if (block.timestamp < warmingUntil[creator] || block.timestamp < warmBlockedUntil[creator]) {
                revert InvalidLaunch("warm-up");
            }
            warmingUntil[creator] = seedStart;
        }
        seed = Clones.cloneWithImmutableArgs(
            seedImplementation, PikaMintArgs.encode(address(this), token, quote, p, abi.encodePacked(seedStart, r.creator))
        );
        seedOf[token] = seed;
        PikaMintSeed(seed).initialize();
        IERC20(token).safeTransfer(seed, supply);
        uint256 dust = IERC20(quote).balanceOf(address(this));
        if (dust != 0) {
            address to = config.platformRecipient();
            IERC20(quote).safeTransfer(to, dust);
            emit CreationDust(token, to, dust);
        }
        emit LaunchCreated(token, seed, p, seedStart, PikaMintSeed(seed).deadline());
    }

    /// @notice A launch's seed reports its creator cancelled it during the warm-up: the creator may warm up another
    ///         launch only after `CANCEL_COOLDOWN`.
    function noteCancelled(address token) external {
        if (msg.sender != seedOf[token] || msg.sender == address(0)) revert Unauthorized();
        address creator = PikaMintSeed(msg.sender).creator();
        // forge-lint: disable-next-line(unsafe-typecast)
        uint64 until = uint64(block.timestamp + CANCEL_COOLDOWN);
        if (warmingUntil[creator] == PikaMintSeed(msg.sender).seedStart()) warmingUntil[creator] = 0;
        warmBlockedUntil[creator] = until;
        emit WarmupCancelled(token, creator, until);
    }

    /// @dev The launch's PancakeSwap pair is created here, in the token's creation transaction, and must be empty.
    ///      From now on it has code, so the token's venue guard keeps the token out of it until the opening. Left
    ///      for later, its address would have no code: tokens sent there (the creation's first buy leaves its buyer
    ///      some) with a little quote would mint the pair's first LP tokens at any price, and that holder could
    ///      take a share of the pool's tokens out after the opening.
    function _claimPair(address token) private {
        IMintV2Factory pairs = market.pairFactory();
        address pair = pairs.getPair(token, quote);
        if (pair == address(0)) pair = pairs.createPair(token, quote);
        if (IERC20(token).balanceOf(pair) != 0 || IMintV2Pair(pair).totalSupply() != 0) revert InvalidLaunch("pair");
    }

    /// @notice Core's runtime record of `token` (`OpenFourCore.tokens`).
    function coreRecord(address token) public view returns (OpenFourTypes.RuntimeConfig memory record) {
        (bool ok, bytes memory out) = core.staticcall(abi.encodeWithSignature("tokens(address)", token));
        if (!ok) revert Unauthorized();
        // The getter returns the record's fields as separate values: they encode exactly like the record as one tuple
        // after its offset word (as Pika's hub reads it).
        record = abi.decode(bytes.concat(bytes32(uint256(32)), out), (OpenFourTypes.RuntimeConfig));
    }

    // ---------------------------------------------------------------------------------------------------------
    // Opening
    // ---------------------------------------------------------------------------------------------------------

    /// @notice Called by a launch's seed contract when it opens: creates the tax splitter, registers the launch's
    ///         PancakeSwap pair with the Mint market (the seed funds and opens it), creates the Mint contract for
    ///         登阶门票 (the seed burns the rest of the supply into its allowance) and opens the token's market (its pair, own accounts, the venue
    ///         guard until the end of day 360, the dividend book).
    function openMarket(address token) external returns (address pair, address stair) {
        if (msg.sender != seedOf[token] || seedOf[token] == address(0)) revert Unauthorized();
        LaunchParams memory p = PikaMintSeed(msg.sender).launchParams();
        uint64 guardUntil = p.stair ? uint64(market.dayStart(market.today() + 360)) : 0;
        // The pair exists since the creation (`_claimPair`).
        address pair_ = market.pairFactory().getPair(token, quote);
        if (p.stair) {
            stair = Clones.cloneWithImmutableArgs(
                stairImplementation,
                PikaMintArgs.encode(
                    address(this), token, quote, p, abi.encodePacked(msg.sender, pair_, uint64(block.timestamp), guardUntil)
                )
            );
            stairOf[token] = stair;
        }
        address splitter = Clones.cloneWithImmutableArgs(
            splitterImplementation, PikaMintArgs.encode(address(this), token, quote, p, abi.encodePacked(pair_))
        );
        splitterOf[token] = splitter;
        pair = market.registerPool(
            token,
            PikaMintMarket.PoolConfig({
                quote: quote,
                taxSink: splitter,
                opener: msg.sender,
                minter: stair,
                buyTaxBps: p.buyTaxBps,
                sellTaxBps: p.sellTaxBps,
                limitUpBps: p.stair ? p.stairParams.limitUpBps : 0,
                guardUntil: guardUntil
            })
        );
        if (pair != pair_) revert InvalidLaunch("pair");
        PikaMintTaxSplitter(splitter).initialize();
        if (p.stair) PikaStairMint(stair).initialize();
        // The splitter keeps the dividend book only when there is a dividend to share.
        bool dividends = p.taxSplit.dividendBps != 0 && (p.buyTaxBps != 0 || p.sellTaxBps != 0);
        PikaMintToken(token).openMarket(msg.sender, stair, splitter, pair, guardUntil, dividends ? splitter : address(0));
        emit MarketOpened(token, msg.sender, stair, splitter, pair, guardUntil);
    }

    // ---------------------------------------------------------------------------------------------------------
    // Parameters
    // ---------------------------------------------------------------------------------------------------------

    /// @notice Reverts unless `p` is within the ranges new launches are held to now (需求 3.11.1, the config's bounds).
    function validateLaunch(LaunchParams calldata p) external view {
        _validate(p);
    }

    /// @notice A plain Mint's price (R28-29, 2026-12-04; 需求 3.14): fixed by its target and treasury share so that a
    ///         full raise hands out the whole 1B supply — the contributors' tokens (target ÷ price) plus the pool's
    ///         ((1 − treasury share) × target ÷ price) — i.e. target × (2 − treasury share) ÷ 1B USDT per token
    ///         (0.000018 at 10,000 and 20%).
    function plainPriceE18(uint256 seedTarget, uint256 treasuryBps) public pure returns (uint256) {
        return seedTarget * (20_000 - treasuryBps) / 10_000 * 1e18 / SUPPLY;
    }

    function _validate(LaunchParams memory p) private view {
        Bounds memory b = config.bounds();
        uint256 target = p.seedTarget;
        if (target < MIN_SEED_TARGET || target > MAX_SEED_TARGET) revert InvalidLaunch("target");
        if (p.capPerAddress < MIN_CAP_PER_ADDRESS || p.capPerAddress > target * MAX_CAP_BPS / 10_000) {
            revert InvalidLaunch("cap");
        }
        _validateWarmup(p.warmup, target);
        if (p.treasuryWallet == address(0)) revert InvalidLaunch("treasury wallet");
        if (p.treasuryBps > b.maxTreasuryBps) revert InvalidLaunch("treasury");
        if (
            p.stair
                ? p.openPriceE18 < b.minOpenPriceE18 || p.openPriceE18 > b.maxOpenPriceE18
                    || p.openPriceE18 < target / MIN_OPEN_PRICE_DIVISOR
                : p.openPriceE18 != plainPriceE18(target, p.treasuryBps)
        ) revert InvalidLaunch("price");
        if (p.durationDays != 3 && p.durationDays != 5 && p.durationDays != 7 && p.durationDays != 14) {
            revert InvalidLaunch("duration");
        }
        if (p.thresholdBps < b.minThresholdBps || p.thresholdBps > 10_000 || p.thresholdBps % 500 != 0) {
            revert InvalidLaunch("threshold");
        }
        if (p.stair && p.treasuryBps < b.minStairTreasuryBps) revert InvalidLaunch("treasury");
        if (p.buyTaxBps > b.maxTaxBps || p.sellTaxBps > b.maxTaxBps) revert InvalidLaunch("tax");
        TaxSplit memory t = p.taxSplit;
        if (uint256(t.dividendBps) + t.burnBps + t.liquidityBps + t.projectBps != 10_000) {
            revert InvalidLaunch("tax split");
        }
        if (t.minHoldingTokens > MAX_MIN_HOLDING_TOKENS) revert InvalidLaunch("min holding");
        if (!p.stair) return;
        StairParams memory s = p.stairParams;
        // 基础票量 and 每轮张数 scale with target ÷ 10,000 (需求 3.14 第一节); the lower end of the round size never
        // drops below the config's (review 2026-12-05: a round too small lets the floor run away).
        if (s.baseTickets > uint256(b.maxBaseTickets) * target / TARGET_UNIT) revert InvalidLaunch("base tickets");
        if (s.poolQuotaBps < b.minPoolQuotaBps || s.poolQuotaBps > b.maxPoolQuotaBps) revert InvalidLaunch("pool quota");
        if (s.startTicketPrice < b.minTicketPrice || s.startTicketPrice > b.maxTicketPrice) {
            revert InvalidLaunch("ticket price");
        }
        uint256 minRound = target > TARGET_UNIT ? uint256(b.minTicketsPerRound) * target / TARGET_UNIT : b.minTicketsPerRound;
        if (s.ticketsPerRound < minRound || s.ticketsPerRound > uint256(b.maxTicketsPerRound) * target / TARGET_UNIT) {
            revert InvalidLaunch("tickets per round");
        }
        if (s.ticketPriceStepBps > b.maxTicketStepBps) revert InvalidLaunch("ticket step");
        if (s.floorStepBps > b.maxFloorStepBps) revert InvalidLaunch("floor step");
        if (s.limitUpBps < b.minLimitUpBps || s.limitUpBps > b.maxLimitUpBps) revert InvalidLaunch("limit");
        if (s.alphaBps > b.maxAlphaBps) revert InvalidLaunch("alpha");
        if (s.walletCap < b.minWalletCap || s.walletCap > b.maxWalletCap || s.walletCap % 10 != 0) {
            revert InvalidLaunch("wallet cap");
        }
    }

    /// @dev 预热期 (需求 3.14 第二节): none (every field zero), or 1～90 days with the requirement's ranges.
    function _validateWarmup(WarmupParams memory w, uint256 target) private pure {
        if (w.warmDays == 0) {
            if (
                w.levels != 0 || w.directPoints != 0 || w.indirectPoints != 0 || w.jitterBps != 0 || w.pointValue != 0
                    || w.bonusCapX != 0 || w.inviteeBps != 0 || w.maxWeightBps != 0
            ) revert InvalidLaunch("warm-up");
            return;
        }
        if (
            w.warmDays > MAX_WARM_DAYS || (w.levels != 1 && w.levels != 2) || w.directPoints < 100
                || w.directPoints > 10_000 || w.indirectPoints > w.directPoints || (w.levels == 1 && w.indirectPoints != 0)
                || w.jitterBps > 2000 || w.pointValue < target / 10_000_000 || w.pointValue > target * 2 / 100_000
                || w.bonusCapX < 1 || w.bonusCapX > 10 || w.inviteeBps > 10_000 || w.maxWeightBps < 10_000
                || w.maxWeightBps > 20_000
        ) revert InvalidLaunch("warm-up");
    }
}
