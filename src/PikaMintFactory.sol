// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { Clones } from "@openzeppelin/contracts/proxy/Clones.sol";
import { EIP712 } from "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import { ECDSA } from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import { PikaMintArgs } from "./libraries/PikaMintArgs.sol";
import { PikaMintMarket } from "./PikaMintMarket.sol";
import { IMintV2Factory, IMintV2Pair } from "./libraries/PikaMintV2.sol";
import { PikaMintConfig, Bounds } from "./PikaMintConfig.sol";
import { PikaMintToken } from "./PikaMintToken.sol";
import { PikaMintSeed } from "./PikaMintSeed.sol";
import { PikaStairMint } from "./PikaStairMint.sol";
import { PikaMintTaxSplitter } from "./PikaMintTaxSplitter.sol";
import { PikaMintReclaim } from "./PikaMintReclaim.sol";
import { LaunchParams, StairParams, TaxSplit, WarmupParams } from "./interfaces/IPikaMintLaunch.sol";

/// @notice The hub of the Mint mode (design §3, §17): creates each launch in one transaction — the token (a clone of
///         the one `PikaMintToken` implementation this factory deployed), its empty PancakeSwap pair and its seed
///         contract, which receives the whole supply; at the opening registers the pair with the Mint market and
///         creates its Mint contract (登阶门票) and tax splitter, then opens the token's market. It never holds
///         anyone's funds.
/// @dev Standalone since 2026-12-12: no OpenFour Core, Registry, preset, curve or technical first buy stands between
///      the creator and the launch, so nobody holds a token before the opening and no third party can change which
///      token code a launch gets (audits 2026-11-28 H-1, 2026-11-29b M-1).
///
///      Launch parameters are checked against the requirement's ranges (需求 3.11.1 参数总表) and fixed: nobody can
///      change a launch afterwards. The ranges are the platform config's bounds (`PikaMintConfig.bounds`), which the
///      platform may only narrow inside the requirement's hard limits (需求 第八节).
///
///      Creations carry the platform's signature over the creator, the salt, the name, the symbol and the
///      parameters: the server reviews names before it signs, and it hands out salts it searched beforehand so that
///      the token's address ends in 6666. A salt does not depend on the creator (that is what lets it be searched in
///      advance); the signature is what binds it to one, so a pending creation's salt is of no use to anyone else.
contract PikaMintFactory is EIP712 {
    /// @notice Every Mint token is created with the requirement's fixed 1B supply (minted once, at creation).
    uint256 public constant SUPPLY = 1_000_000_000e18;
    /// @notice The platform's signature for a creation; `launch` is `keccak256(abi.encode(name, symbol, params))`.
    bytes32 public constant CREATE_TYPEHASH =
        keccak256("Create(address creator,bytes32 salt,bytes32 launch,uint256 deadline)");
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

    /// @notice 盈利税回收 (需求 3.11.4 第六节): 盈利税率 at most 95%, 开盘注入 at most 10% of what the seed raised.
    uint16 public constant MAX_PROFIT_TAX_BPS = 9500;
    uint16 public constant MAX_INJECT_BPS = 1000;

    PikaMintMarket public immutable market;
    PikaMintConfig public immutable config;
    /// @notice The only quote asset (USDT, decision D10).
    address public immutable quote;
    /// @notice The `PikaMintToken` implementation every launch's token is a clone of, deployed by this factory's
    ///         constructor; nothing can change it.
    address public immutable tokenImplementation;
    address public immutable seedImplementation;
    address public immutable stairImplementation;
    address public immutable splitterImplementation;
    address public immutable reclaimImplementation;

    mapping(address token => address) public seedOf;
    mapping(address token => address) public stairOf;
    mapping(address token => address) public splitterOf;
    /// @notice A 盈利税回收 launch's reclaim pool, from its opening.
    mapping(address token => address) public reclaimOf;
    /// @notice A creator's warm-up in progress ends (its seed starts) then: until then it may not create another
    ///         launch with a warm-up (需求 3.14 第七节: 同一钱包同时最多 1 个预热中项目). Cleared by a cancel.
    mapping(address creator => uint64) public warmingUntil;
    /// @notice After a cancel, a creator's next launch with a warm-up waits until then.
    mapping(address creator => uint64) public warmBlockedUntil;

    error Unauthorized();
    error InvalidLaunch(string reason);
    error CreationPaused();
    error Expired();
    error InvalidSignature();

    event LaunchCreated(
        address indexed token,
        address indexed seed,
        address indexed creator,
        string name,
        string symbol,
        LaunchParams params,
        uint64 seedStart,
        uint64 deadline
    );
    event ReclaimCreated(address indexed token, address indexed reclaim, uint16 profitTaxBps, uint16 injectBps);
    event WarmupCancelled(address indexed token, address indexed creator, uint64 blockedUntil);
    event MarketOpened(
        address indexed token, address indexed seed, address indexed stair, address splitter, address pair, uint64 guardUntil
    );

    constructor(
        PikaMintMarket market_,
        PikaMintConfig config_,
        address quote_,
        address seedImplementation_,
        address stairImplementation_,
        address splitterImplementation_,
        address reclaimImplementation_
    ) EIP712("PikaMintFactory", "1") {
        market = market_;
        config = config_;
        quote = quote_;
        seedImplementation = seedImplementation_;
        stairImplementation = stairImplementation_;
        splitterImplementation = splitterImplementation_;
        reclaimImplementation = reclaimImplementation_;
        tokenImplementation = address(new PikaMintToken(address(market_), address(this)));
    }

    // ---------------------------------------------------------------------------------------------------------
    // Creation
    // ---------------------------------------------------------------------------------------------------------

    /// @notice The address a creation with `salt` gives its token, whoever creates it.
    function predictToken(bytes32 salt) external view returns (address) {
        return Clones.predictDeterministicAddress(tokenImplementation, salt);
    }

    /// @notice Creates a launch, the caller being its creator: its token at the salt's address, its PancakeSwap pair
    ///         (empty until the opening) and its seed contract with the whole supply. Costs the creator gas only.
    /// @param signature The platform's signature for the caller, valid until `deadline` (`CREATE_TYPEHASH`).
    function createLaunch(
        string calldata name,
        string calldata symbol,
        LaunchParams calldata p,
        bytes32 salt,
        uint256 deadline,
        bytes calldata signature
    ) external returns (address token, address seed) {
        if (config.creationPaused()) revert CreationPaused();
        if (block.timestamp > deadline) revert Expired();
        _verify(keccak256(abi.encode(CREATE_TYPEHASH, msg.sender, salt, keccak256(abi.encode(name, symbol, p)), deadline)), signature);
        _validate(p);
        uint64 seedStart = _schedule(p.warmup.warmDays);
        token = Clones.cloneDeterministic(tokenImplementation, salt); // reverts if the salt was used
        _claimPair(token);
        seed = Clones.cloneWithImmutableArgs(
            seedImplementation, PikaMintArgs.encode(address(this), token, quote, p, abi.encodePacked(seedStart, msg.sender))
        );
        seedOf[token] = seed;
        PikaMintSeed(seed).initialize();
        PikaMintToken(token).initialize(name, symbol, seed);
        emit LaunchCreated(token, seed, msg.sender, name, symbol, p, seedStart, PikaMintSeed(seed).deadline());
    }

    function _verify(bytes32 structHash, bytes calldata signature) private view {
        address signer = config.signer();
        (address recovered, ECDSA.RecoverError err,) = ECDSA.tryRecover(_hashTypedDataV4(structHash), signature);
        if (err != ECDSA.RecoverError.NoError || recovered != signer || signer == address(0)) revert InvalidSignature();
    }

    /// @dev When the seed starts: now, or the first hour (Singapore time's hours are UTC's) after the warm-up's days.
    ///      A creator has one warm-up at a time, and none for a while after it cancelled one.
    function _schedule(uint256 warmDays) private returns (uint64 seedStart) {
        // forge-lint: disable-next-line(unsafe-typecast)
        if (warmDays == 0) return uint64(block.timestamp);
        if (block.timestamp < warmingUntil[msg.sender] || block.timestamp < warmBlockedUntil[msg.sender]) {
            revert InvalidLaunch("warm-up");
        }
        // forge-lint: disable-next-line(unsafe-typecast)
        seedStart = uint64((block.timestamp + warmDays * 1 days + 1 hours - 1) / 1 hours * 1 hours);
        warmingUntil[msg.sender] = seedStart;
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

    /// @dev The launch's PancakeSwap pair is created here, in the token's creation transaction, before any token
    ///      exists. From now on it has code, so the token's venue guard keeps the token out of it until the opening.
    ///      Someone may have created it for the token's address beforehand; without tokens it cannot have liquidity.
    function _claimPair(address token) private {
        IMintV2Factory pairs = market.pairFactory();
        address pair = pairs.getPair(token, quote);
        if (pair == address(0)) pair = pairs.createPair(token, quote);
        if (IMintV2Pair(pair).totalSupply() != 0) revert InvalidLaunch("pair");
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
        (address splitter, address reclaim) = _accounts(token, pair_, p);
        pair = _register(token, stair, splitter, reclaim, guardUntil, p);
        if (pair != pair_) revert InvalidLaunch("pair");
        PikaMintTaxSplitter(splitter).initialize();
        if (p.stair) PikaStairMint(stair).initialize();
        // The splitter keeps the dividend book only when there is a dividend to share.
        bool dividends = p.taxSplit.dividendBps != 0 && (p.buyTaxBps != 0 || p.sellTaxBps != 0);
        PikaMintToken(token).openMarket(msg.sender, stair, splitter, pair, guardUntil, dividends ? splitter : address(0));
        // A plain Mint's price: at most 0.002 USDT, far below 2^96.
        // forge-lint: disable-next-line(unsafe-typecast)
        if (reclaim != address(0)) PikaMintToken(token).enableProfitTax(reclaim, uint96(p.openPriceE18));
        emit MarketOpened(token, msg.sender, stair, splitter, pair, guardUntil);
    }

    /// @dev The launch's tax splitter and, with 盈利税回收, its reclaim pool.
    function _accounts(address token, address pair, LaunchParams memory p)
        private
        returns (address splitter, address reclaim)
    {
        bytes memory args = PikaMintArgs.encode(address(this), token, quote, p, abi.encodePacked(pair));
        splitter = Clones.cloneWithImmutableArgs(splitterImplementation, args);
        splitterOf[token] = splitter;
        if (!p.floor.enabled) return (splitter, address(0));
        reclaim = Clones.cloneWithImmutableArgs(reclaimImplementation, args);
        reclaimOf[token] = reclaim;
        emit ReclaimCreated(token, reclaim, p.floor.profitTaxBps, p.floor.injectBps);
    }

    function _register(
        address token,
        address stair,
        address splitter,
        address reclaim,
        uint64 guardUntil,
        LaunchParams memory p
    ) private returns (address) {
        return market.registerPool(
            token,
            PikaMintMarket.PoolConfig({
                quote: quote,
                taxSink: splitter,
                opener: msg.sender,
                minter: stair,
                buyTaxBps: p.buyTaxBps,
                sellTaxBps: p.sellTaxBps,
                limitUpBps: p.stair ? p.stairParams.limitUpBps : 0,
                guardUntil: guardUntil,
                reclaim: reclaim,
                profitTaxBps: p.floor.profitTaxBps
            })
        );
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
        if (p.floor.enabled) {
            // An app of the plain Mint: one app per launch. With neither a tax nor an injection it would do nothing.
            if (
                p.stair || p.floor.profitTaxBps > MAX_PROFIT_TAX_BPS || p.floor.injectBps > MAX_INJECT_BPS
                    || p.floor.injectBps > p.treasuryBps || (p.floor.profitTaxBps == 0 && p.floor.injectBps == 0)
            ) revert InvalidLaunch("floor");
        } else if (p.floor.profitTaxBps != 0 || p.floor.injectBps != 0) {
            revert InvalidLaunch("floor");
        }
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
