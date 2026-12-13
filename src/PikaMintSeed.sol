// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { ReentrancyGuardTransient } from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import { ECDSA } from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import { EIP712 } from "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import { PikaMintToken } from "./PikaMintToken.sol";
import { PikaMintV2, IMintV2Pair } from "./libraries/PikaMintV2.sol";
import { LaunchParams } from "./interfaces/IPikaMintLaunch.sol";
import { PikaMintArgs as Args } from "./libraries/PikaMintArgs.sol";

interface IMintFactoryForSeed {
    function openMarket(address token) external returns (address pair, address stair);
    function noteCancelled(address token) external;
    function reclaimOf(address token) external view returns (address);
    function config() external view returns (IMintConfigForSeed);
    function market() external view returns (IMintMarketForSeed);
}

interface IMintConfigForSeed {
    function platformRecipient() external view returns (address);
    function signer() external view returns (address);
}

interface IMintMarketForSeed {
    function open(address token) external;
}

interface IStairForSeed {
    function noteOpening(uint256 liquidity) external;
}

/// @notice A Mint launch's seed phase (种子期, design §5; 需求 3.11.1 规则 8, 第八节): a fixed-price sale of the launch's
///         target (1,000～1,000,000 USDT, 需求 3.14), then the opening of its pool, or a full refund. With a warm-up
///         (预热期, 需求 3.14 第二节) contributions open only at the seed's start, fixed at creation; until then the
///         creator may cancel the launch for good.
/// @dev Contributions need the platform server's signature for the contributor (需求 第八节: 每次 Mint 含种子期认购都要
///      服务端签名, which carries the launch's eligibility); refunds and claims never do. Two ways to raise, fixed at
///      creation (募集方式):
///      - 先到先得: the last contribution is filled up to the target and only that much is taken; once full the seed
///        can open at once. The deadline only decides refunds.
///      - 允许超募: contributions until the deadline with no total cap (each address still under its cap). At the
///        deadline, with the total above the target, everyone is filled at the same rate (target ÷ total) or, with a
///        warm-up, at a rate weighted by its points (需求 3.14 第三节 4: fill = contribution × weight × r, at most the
///        contribution, r such that the fills add up to the target) and gets the rest back; between the threshold
///        and the target everyone is filled in full.
///      Each address may contribute up to the launch's base cap; with a warm-up the platform's signature may raise
///      it (募集积分's bonus, at most the base × `bonusCapX` more and never above 10% of the target) and give the
///      address a weight (1×～`maxWeightBps`, in 1% steps), fixed by its first contribution.
///      Funds:
///      - Every contribution is recorded per address; until the opening this contract holds exactly their sum.
///      - The opening (anyone, once `canOpen`) works on the filled amount (the total, at most the target): its
///        treasury share is paid (80% to the launch's wallet, 20% to the platform), the rest goes into the pool with
///        tokens at the open price, the pair's LP tokens to 0xdead; the contributors' tokens are kept here, and the rest
///        of the supply goes to 0xdead (plain Mint) or is burned into the Mint contract's allowance (登阶门票, which
///        mints on demand: R28-30). What oversubscription leaves unfilled stays here for its owners.
///      A plain Mint's price is fixed by its treasury share so that a full raise hands out the whole 1B (R28-29:
///      contributors' tokens + pool tokens = 1B); the pool then gets what is left after the contributors' tokens if
///      that is a little less (the price is rounded down), opening a hair above the open price.
///      - No threshold by the deadline, or no opening within `OPEN_GRACE` after it whatever the reason: every
///        contributor gets their USDT back in full.
///      - Tokens and refunds are pushed in batches by anyone (the platform keeper); a recipient that cannot receive is
///        skipped and can pull its own later (`claim`), so nobody can hold up the others.
///      There is no owner and no other way out for the funds.
///      Gas (2026-12-03, docs/PIKA_MINT_LIMIT_LIQUIDITY.md §5): the factory, token, quote, parameters and deadline are
///      the clone's immutable arguments (`PikaMintArgs`), and each contributor's amount and settlement flags share one
///      storage slot, so a push writes no fresh slot of its own.
contract PikaMintSeed is EIP712, ReentrancyGuardTransient {
    using SafeERC20 for IERC20;

    bytes32 public constant CONTRIBUTE_TYPEHASH =
        keccak256("Contribute(address account,uint256 cap,uint256 weightBps,uint256 deadline)");
    /// @notice 单地址最高可认购: whatever the signature says, at most 10% of the target (需求 3.14 第一节).
    uint256 public constant MAX_CAP_BPS = 1000;
    /// @notice Weights are kept in 1% steps from 1× (bucket 0) to 2× (bucket 100).
    uint256 public constant WEIGHT_STEP_BPS = 100;
    uint256 private constant BUCKETS = 101;
    /// @notice Smallest contribution (unless less is left under a cap): keeps the contributor list bounded.
    uint256 public constant MIN_CONTRIBUTION = 1e18;
    /// @notice The platform's share of the treasury share (需求: 平台费 = 国库份额的 20%).
    uint256 public constant PLATFORM_CUT_BPS = 2000;
    /// @notice After the deadline, how long an opening may still come before refunds start anyway.
    uint256 public constant OPEN_GRACE = 3 days;
    address public constant DEAD = 0x000000000000000000000000000000000000dEaD;
    uint256 private constant BPS = 10_000;


    enum Status {
        None,
        Open,
        Opened,
        Refunding,
        /// @notice Cancelled by its creator during the warm-up: nobody contributed, the supply is burned.
        Cancelled
    }

    /// @dev This seed's own arguments, after the common head: when contributions open and the launch's creator.
    uint256 private constant A_SEED_START = Args.TAIL;
    uint256 private constant A_CREATOR = Args.TAIL + 8;

    /// @dev The implementation itself (never used: every clone checks it is not this).
    address private immutable self;

    Status public status;
    /// @notice Everything contributed.
    uint256 public totalRaised;
    /// @notice What the opening filled: the total, at most the target (zero before the opening).
    uint256 public filled;
    /// @notice The contributors' tokens kept at the opening: `filled × 1e18 ÷ open price`.
    uint256 public tokensReserved;
    /// @notice The opening's LP NFT (owned by 0xdead).
    /// @notice The launch's PancakeSwap pair and the LP tokens the opening minted (to 0xdead).
    address public pair;
    uint256 public openingLiquidity;
    /// @notice The launch's Mint contract (登阶门票), set at the opening.
    address public stair;
    /// @dev A contributor: what it contributed (at most its cap), its weight bucket, whether it has everything it is
    ///      owed, and which parts were sent (after an oversubscribed opening the two parts may arrive separately: a push
    ///      can skip one). One slot, written first by the contribution.
    struct Contributor {
        uint128 contributed;
        uint8 bucket;
        bool settled;
        bool tokensSent;
        bool refundSent;
    }

    mapping(address account => Contributor) private _contributors;
    /// @notice What was contributed at each weight (bucket `i`: 1× + i%).
    mapping(uint256 bucket => uint256) public bucketRaised;
    /// @dev Bit `i` set once bucket `i` has a contribution.
    uint256 private _buckets;
    /// @notice An oversubscribed opening's fill rate: a contributor at weight `w` (bps) is filled
    ///         min(contribution, contribution × w × fillNum ÷ fillDen). Zero until such an opening.
    uint256 public fillNum;
    uint256 public fillDen;
    address[] public contributors;
    /// @notice The next contributor a batch push looks at.
    uint256 public cursor;
    uint256 public settledCount;

    error InvalidState();
    error InvalidAmount();
    error SeedClosed();
    error SeedFull();
    error AboveCap();
    error Expired();
    error InvalidSignature();
    error NotOpenable();
    error PairNotEmpty();
    error NoRefunds();
    error NothingToClaim();
    error NotCreator();

    /// @notice A contribution: what was taken (the last 先到先得 contribution may be filled partly), the total since and
    ///         the contributor's weight (bps of 1×, fixed by its first contribution).
    event Contributed(address indexed account, uint256 amount, uint256 total, uint256 weightBps);
    /// @notice An oversubscribed opening's fill rate (see `fillNum`).
    event Allocated(uint256 fillNum, uint256 fillDen);
    /// @notice The creator cancelled the launch during its warm-up.
    event Cancelled(address indexed creator);
    event Opened(uint256 raised, uint256 poolQuote, uint256 poolTokens, uint256 tokensReserved, uint256 liquidity);
    /// @notice The opening's fill: what counts (at most the target) out of the total; the reserve handed on and where.
    event Filled(uint256 filled, uint256 total, uint256 reserve, address reserveTo);
    event RefundsStarted(uint256 raised);
    /// @notice The refunds started without burning the supply held here (`burnRefunded` burns it later).
    event BurnDeferred(uint256 supply);
    /// @notice One part settled: tokens (`refund` false) or USDT (`refund` true: a refund, or the unfilled part of an
    ///         oversubscribed contribution).
    event Settled(address indexed account, address indexed to, uint256 amount, bool refund);
    event PushSkipped(address indexed account);
    /// @notice 盈利税回收 开盘注入: `amount` of the treasury share went to the launch's reclaim pool.
    event ReclaimInjected(address indexed reclaim, uint256 amount);

    constructor() EIP712("PikaMintSeed", "1") {
        self = address(this);
        status = Status.Opened; // the implementation itself is never used
    }

    /// @notice Starts the launch, once, by the factory in the transaction that creates this clone (its arguments:
    ///         `PikaMintArgs.encode(factory, token, quote, params, abi.encodePacked(uint64 seedStart, creator))`).
    ///         Contributions open at `seedStart`.
    function initialize() external {
        if (address(this) == self || status != Status.None || msg.sender != factory()) revert InvalidState();
        status = Status.Open;
    }

    function factory() public view returns (address) {
        return Args.factory();
    }

    function token() public view returns (address) {
        return Args.token();
    }

    function quote() public view returns (address) {
        return Args.quote();
    }

    /// @notice When contributions open: the creation without a warm-up, else the end of the warm-up.
    function seedStart() public view returns (uint64) {
        return uint64(Args.number(A_SEED_START, 8));
    }

    /// @notice The end of the contributions: the seed's start plus its days.
    function deadline() public view returns (uint64) {
        return uint64(seedStart() + Args.param(Args.P_DURATION_DAYS, 4) * 1 days);
    }

    /// @notice The launch's creator (who called the factory), who alone may cancel it during the warm-up.
    function creator() public view returns (address) {
        return Args.addressAt(A_CREATOR);
    }

    /// @notice 种子期目标.
    function target() public view returns (uint256) {
        return Args.param(Args.P_SEED_TARGET, 16);
    }

    /// @notice 每地址基础认购上限: the cap without (or before) any warm-up bonus.
    function capPerAddress() public view returns (uint256) {
        return Args.param(Args.P_CAP_PER_ADDRESS, 16);
    }

    function warmDays() public view returns (uint256) {
        return Args.param(Args.P_WARMUP + Args.W_DAYS, 2);
    }

    function launchParams() external view returns (LaunchParams memory) {
        return Args.params();
    }

    function oversubscribe() public view returns (bool) {
        return Args.flag(Args.PARAMS + Args.P_OVERSUBSCRIBE);
    }

    function threshold() public view returns (uint256) {
        return target() * Args.param(Args.P_THRESHOLD_BPS, 2) / BPS;
    }

    /// @notice An address's cap under a signed cap: the base cap without a warm-up; with one, the signed cap but at
    ///         least the base, at most the base × (1 + `bonusCapX`) and at most 10% of the target.
    function capFor(uint256 signedCap) public view returns (uint256) {
        uint256 base = capPerAddress();
        if (warmDays() == 0 || signedCap <= base) return base;
        uint256 most = _min(base * (1 + Args.param(Args.P_WARMUP + Args.W_BONUS_CAP_X, 1)), target() * MAX_CAP_BPS / BPS);
        return _max(base, _min(signedCap, most));
    }

    /// @notice A weight's bucket: 1× (bucket 0) unless the launch has a warm-up and 允许超募, else the signed weight
    ///         between 1× and the launch's `maxWeightBps`, rounded down to a 1% step.
    function bucketFor(uint256 weightBps) public view returns (uint256) {
        if (warmDays() == 0 || !oversubscribe() || weightBps <= BPS) return 0;
        uint256 w = _min(weightBps, Args.param(Args.P_WARMUP + Args.W_MAX_WEIGHT_BPS, 2));
        return w <= BPS ? 0 : (w - BPS) / WEIGHT_STEP_BPS;
    }

    /// @notice An account's weight (bps of 1×), fixed by its first contribution.
    function weightOf(address account) public view returns (uint256) {
        return BPS + _contributors[account].bucket * WEIGHT_STEP_BPS;
    }

    function _openPrice() private view returns (uint256) {
        return Args.param(Args.P_OPEN_PRICE, 32);
    }

    /// @notice What an account contributed.
    function contributed(address account) public view returns (uint256) {
        return _contributors[account].contributed;
    }

    /// @notice Whether an account has everything it is owed: its tokens and any unfilled part (after an opening), or
    ///         its refund.
    function settled(address account) external view returns (bool) {
        return _contributors[account].settled;
    }

    function contributorCount() external view returns (uint256) {
        return contributors.length;
    }

    /// @notice What of an account's contribution is filled: all of it, unless the opening was oversubscribed (then
    ///         min(contribution, contribution × weight × fillNum ÷ fillDen), rounded down: `contributed × target ÷
    ///         total` when everyone weighs 1×). Before the opening: what it would be now.
    function filledOf(address account) public view returns (uint256) {
        Contributor storage c = _contributors[account];
        uint256 total = totalRaised;
        uint256 t = target();
        if (total <= t) return c.contributed;
        (uint256 num, uint256 den) = status == Status.Opened ? (fillNum, fillDen) : allocation();
        return _min(c.contributed, uint256(c.contributed) * (BPS + c.bucket * WEIGHT_STEP_BPS) * num / den);
    }

    /// @notice The fill rate of an oversubscribed raise (zeros when not): filling the heaviest weights in full while
    ///         their weighted share reaches their contribution, then everyone else at contribution × weight × num ÷
    ///         den, so that the fills add up to the target (rounded down, each fill at most a wei short).
    /// @dev Water-filling over at most 101 buckets, heaviest first. A bucket is filled in full iff weight × (target −
    ///      those filled so far) ≥ the weighted sum of the rest; filling one only raises the rate for the others, so
    ///      the first bucket that is not ends the search. Not every bucket can be filled in full (the total is above
    ///      the target), so the search ends with den > 0 and num ≤ target.
    function allocation() public view returns (uint256 num, uint256 den) {
        uint256 t = target();
        if (totalRaised <= t) return (0, 0);
        uint256 used = _buckets;
        for (uint256 i; i < BUCKETS; ++i) {
            // forge-lint: disable-next-line(incorrect-shift)
            if (used & (1 << i) != 0) den += bucketRaised[i] * (BPS + i * WEIGHT_STEP_BPS);
        }
        num = t;
        for (uint256 i = BUCKETS; i > 0;) {
            --i;
            // forge-lint: disable-next-line(incorrect-shift)
            if (used & (1 << i) == 0) continue;
            uint256 w = BPS + i * WEIGHT_STEP_BPS;
            uint256 a = bucketRaised[i];
            if (w * num < den) break;
            num -= a;
            den -= a * w;
        }
    }

    /// @notice An account's tokens after an opening: its filled part at the open price.
    function tokensFor(address account) public view returns (uint256) {
        return filledOf(account) * 1e18 / _openPrice();
    }

    /// @notice The USDT an account gets back after an opening: the unfilled part of its contribution.
    function unfilledOf(address account) public view returns (uint256) {
        return _contributors[account].contributed - filledOf(account);
    }

    // ---------------------------------------------------------------------------------------------------------
    // Contributions
    // ---------------------------------------------------------------------------------------------------------

    /// @notice 认购: pay up to `amount` USDT at the open price, between the seed's start and its deadline, with the
    ///         platform's signature for the caller (valid until `sigDeadline`) naming its cap and weight (`capFor`,
    ///         `bucketFor`: without a warm-up the base cap and 1×). 先到先得 takes only what is left of the target.
    ///         Returns what was taken.
    function contribute(uint256 amount, uint256 cap, uint256 weightBps, uint256 sigDeadline, bytes calldata signature)
        external
        nonReentrant
        returns (uint256 taken)
    {
        if (status != Status.Open || block.timestamp < seedStart() || block.timestamp >= deadline()) {
            revert SeedClosed();
        }
        if (block.timestamp > sigDeadline) revert Expired();
        _verify(msg.sender, cap, weightBps, sigDeadline, signature);
        Contributor storage c = _contributors[msg.sender];
        uint256 had = c.contributed;
        uint256 most = capFor(cap);
        if (had + amount > most) revert AboveCap();
        uint256 total = totalRaised;
        uint256 t = target();
        taken = amount;
        uint256 room = most - had;
        if (!oversubscribe()) {
            if (total >= t) revert SeedFull();
            uint256 left = t - total;
            if (taken > left) taken = left; // 部分成交: only the rest of the target is taken
            room = _min(room, left);
        }
        if (taken == 0 || (taken < MIN_CONTRIBUTION && taken < room)) revert InvalidAmount();
        uint256 bucket = c.bucket;
        if (had == 0) {
            contributors.push(msg.sender);
            bucket = bucketFor(weightBps);
            // At most 100.
            // forge-lint: disable-next-line(unsafe-typecast)
            c.bucket = uint8(bucket);
            // forge-lint: disable-next-line(incorrect-shift)
            _buckets |= 1 << bucket;
        }
        // At most 10% of a target of at most 1,000,000 USDT (the factory's bounds): far below 2^128.
        // forge-lint: disable-next-line(unsafe-typecast)
        c.contributed = uint128(had + taken);
        totalRaised = total + taken;
        bucketRaised[bucket] += taken;
        IERC20(quote()).safeTransferFrom(msg.sender, address(this), taken);
        emit Contributed(msg.sender, taken, total + taken, BPS + bucket * WEIGHT_STEP_BPS);
    }

    function _verify(address account, uint256 cap, uint256 weightBps, uint256 sigDeadline, bytes calldata signature)
        private
        view
    {
        bytes32 digest =
            _hashTypedDataV4(keccak256(abi.encode(CONTRIBUTE_TYPEHASH, account, cap, weightBps, sigDeadline)));
        address signer = IMintFactoryForSeed(factory()).config().signer();
        (address recovered, ECDSA.RecoverError err,) = ECDSA.tryRecover(digest, signature);
        if (err != ECDSA.RecoverError.NoError || recovered != signer || signer == address(0)) revert InvalidSignature();
    }

    // ---------------------------------------------------------------------------------------------------------
    // Opening
    // ---------------------------------------------------------------------------------------------------------

    /// @notice Whether the pool can open now (and refunds have not started): 先到先得 once the target is full, or
    ///         after the deadline with the threshold met; 允许超募 only after the deadline, with the threshold met.
    ///         An opening and the refunds exclude each other: after `OPEN_GRACE` past the deadline only refunds remain.
    function canOpen() public view returns (bool) {
        uint256 end = deadline();
        if (status != Status.Open || block.timestamp >= end + OPEN_GRACE) return false;
        uint256 total = totalRaised;
        bool due = block.timestamp >= end && total >= threshold();
        return due || (!oversubscribe() && total >= target());
    }

    /// @notice 开池. Anyone may call it once `canOpen`.
    function open() external nonReentrant {
        if (!canOpen()) revert NotOpenable();
        uint256 total = totalRaised;
        uint256 f = _min(total, target());
        if (total > f) {
            (uint256 num, uint256 den) = allocation();
            (fillNum, fillDen) = (num, den);
            emit Allocated(num, den);
        }
        status = Status.Opened;
        filled = f;
        // Oversubscribed: each contributor is filled at its rate rounded down, so what they are filled with together
        // is at most f and at least f minus one wei each. The opening spends that lower bound; the contributors' USDT
        // back (their contributions less their fills) stays here, with a few wei to spare.
        uint256 spend = total > f ? f - _min(f, contributors.length) : f;
        uint256 treasury = spend * Args.param(Args.P_TREASURY_BPS, 2) / BPS;
        tokensReserved = f * 1e18 / _openPrice();
        (uint256 poolTokens, uint256 id) = _openPool(spend - treasury);
        _payTreasury(treasury - _inject(spend), total - spend);
        _handOnReserve(f, total);
        emit Opened(total, spend - treasury, poolTokens, tokensReserved, id);
    }

    /// @dev Has the factory open the market (it names the launch's PancakeSwap pair), adds the opening liquidity at
    ///      the open price with the LP tokens to 0xdead, and opens trading; the Mint contract learns the liquidity as
    ///      its own. Quote somebody gave the pair beforehand stays in it: the pair then opens above the open price,
    ///      at the giver's cost (the token itself cannot reach the pair before this).
    function _openPool(uint256 poolQuote) private returns (uint256 poolTokens, uint256 liquidity) {
        address token_ = token();
        poolTokens = _min(poolQuote * 1e18 / _openPrice(), IERC20(token_).balanceOf(address(this)) - tokensReserved);
        IMintFactoryForSeed f = IMintFactoryForSeed(factory());
        (address pair_, address stair_) = f.openMarket(token_);
        pair = pair_;
        stair = stair_;
        // The pair must be the launch's to start: no LP tokens out and none of the token in it. (The token cannot
        // reach it before the opening; were it ever otherwise, the opening fails and the refunds take over.)
        if (IMintV2Pair(pair_).totalSupply() != 0 || IERC20(token_).balanceOf(pair_) != 0) revert PairNotEmpty();
        liquidity = PikaMintV2.addToDead(IMintV2Pair(pair_), token_, quote(), poolTokens, poolQuote);
        openingLiquidity = liquidity;
        f.market().open(token_);
        if (stair_ != address(0)) IStairForSeed(stair_).noteOpening(liquidity);
    }

    /// @dev 盈利税回收 开盘注入 (需求 3.11.4): its share of what was raised, out of the treasury share (the factory checked it
    ///      is no more), to the launch's reclaim pool; the rest of the treasury share is split as ever.
    function _inject(uint256 spend) private returns (uint256 amount) {
        amount = spend * Args.param(Args.P_INJECT_BPS, 2) / BPS;
        if (amount == 0) return 0;
        address reclaim = IMintFactoryForSeed(factory()).reclaimOf(token());
        IERC20(quote()).safeTransfer(reclaim, amount);
        emit ReclaimInjected(reclaim, amount);
    }

    /// @dev Treasury share: 20% to the platform, the rest (and the pool's rounding dust) to the launch's wallet. The
    ///      contributors' unfilled USDT (`keep`) stays.
    function _payTreasury(uint256 treasury, uint256 keep) private {
        IERC20 q = IERC20(quote());
        uint256 platform = treasury * PLATFORM_CUT_BPS / BPS;
        if (platform != 0) q.safeTransfer(IMintFactoryForSeed(factory()).config().platformRecipient(), platform);
        uint256 rest = q.balanceOf(address(this)) - keep;
        if (rest != 0) q.safeTransfer(_treasuryWallet(), rest);
    }

    /// @dev Keeps exactly the contributors' tokens; the rest of the 1B supply goes to 0xdead for a plain Mint, or is
    ///      burned into the Mint contract's allowance for 登阶门票 (R28-30: `reserveTo` is then the Mint contract).
    function _handOnReserve(uint256 f, uint256 total) private {
        address s = stair;
        uint256 surplus = IERC20(token()).balanceOf(address(this)) - tokensReserved;
        _retire(s, surplus);
        emit Filled(f, total, surplus, s != address(0) ? s : DEAD);
    }

    /// @dev Tokens this contract no longer needs: burned into the Mint contract's allowance (登阶门票), or sent to
    ///      0xdead (plain Mint).
    function _retire(address s, uint256 amount) private {
        if (amount == 0) return;
        if (s != address(0)) PikaMintToken(token()).retire(amount);
        else IERC20(token()).safeTransfer(DEAD, amount);
    }

    // ---------------------------------------------------------------------------------------------------------
    // Refunds
    // ---------------------------------------------------------------------------------------------------------

    /// @notice Whether refunds may start: the deadline passed below the threshold, or no opening came within
    ///         `OPEN_GRACE` after it.
    function refundable() public view returns (bool) {
        uint256 end = deadline();
        if (status != Status.Open || block.timestamp < end) return false;
        return totalRaised < threshold() || block.timestamp >= end + OPEN_GRACE;
    }

    /// @notice Starts the refunds (anyone): the whole token supply held here is burned; every contribution is owed
    ///         back in full.
    function startRefunds() public nonReentrant {
        _startRefunds();
    }

    /// @dev The refunds do not wait on the burn (audit 2026-11-28, L-3): if the token refuses it, the supply stays
    ///      here, where nothing can move it once refunds started, and anyone may burn it later (`burnRefunded`).
    function _startRefunds() private {
        if (!refundable()) revert NoRefunds();
        status = Status.Refunding;
        address token_ = token();
        uint256 supply = IERC20(token_).balanceOf(address(this));
        if (supply != 0) {
            try PikaMintToken(token_).burn(supply) { }
            catch {
                emit BurnDeferred(supply);
            }
        }
        emit RefundsStarted(totalRaised);
    }

    /// @notice The creator cancels the launch during its warm-up (需求 3.14 第七节): before the seed's start, when
    ///         nobody can have contributed. The supply is burned (or left here for `burnRefunded`), the factory lets
    ///         the creator's next warm-up wait a cooldown, and nothing can be done with the launch any more.
    function cancel() external nonReentrant {
        if (msg.sender != creator()) revert NotCreator();
        if (status != Status.Open || block.timestamp >= seedStart()) revert InvalidState();
        status = Status.Cancelled;
        address token_ = token();
        uint256 supply = IERC20(token_).balanceOf(address(this));
        if (supply != 0) {
            try PikaMintToken(token_).burn(supply) { }
            catch {
                emit BurnDeferred(supply);
            }
        }
        IMintFactoryForSeed(factory()).noteCancelled(token_);
        emit Cancelled(msg.sender);
    }

    /// @notice Burns the supply still held here after the refunds started (or the launch was cancelled), if the burn
    ///         then failed. Anyone may call it.
    function burnRefunded() external nonReentrant {
        if (status != Status.Refunding && status != Status.Cancelled) revert InvalidState();
        address token_ = token();
        PikaMintToken(token_).burn(IERC20(token_).balanceOf(address(this)));
    }

    // ---------------------------------------------------------------------------------------------------------
    // Settlement: pushed in batches, pulled as a fallback
    // ---------------------------------------------------------------------------------------------------------

    /// @notice Pushes up to `count` contributors what they are owed: their tokens and any unfilled USDT (after an
    ///         opening), or their refund. Anyone may call it. A part the recipient cannot receive is skipped and stays
    ///         owed (it can `claim` it to another address).
    function distribute(uint256 count) external nonReentrant returns (uint256 done) {
        Status s = status;
        if (s != Status.Opened && s != Status.Refunding) revert InvalidState();
        address token_ = token();
        address quote_ = quote();
        uint256 i = cursor;
        uint256 end = _min(contributors.length, i + count);
        for (; i < end; ++i) {
            address account = contributors[i];
            Contributor storage c = _contributors[account];
            if (c.settled) continue;
            bool complete = true;
            if (s == Status.Refunding) {
                if (!c.refundSent) complete = _pushRefund(c, account, quote_, c.contributed);
            } else {
                if (!c.tokensSent) {
                    c.tokensSent = true;
                    if (!_push(account, token_, tokensFor(account), false)) complete = c.tokensSent = false;
                }
                uint256 back = unfilledOf(account);
                if (back != 0 && !c.refundSent) complete = _pushRefund(c, account, quote_, back) && complete;
            }
            if (complete) {
                c.settled = true;
                ++done;
            } else {
                emit PushSkipped(account);
            }
        }
        settledCount += done;
        cursor = i;
    }

    /// @dev Sends a contributor's USDT part, marked sent first and unmarked if the transfer fails.
    function _pushRefund(Contributor storage c, address account, address quote_, uint256 amount)
        private
        returns (bool ok)
    {
        c.refundSent = true;
        ok = _push(account, quote_, amount, true);
        if (!ok) c.refundSent = false;
    }

    /// @dev Sends one part (the caller marks it sent first and unmarks it on failure); a transfer that fails leaves it
    ///      owed.
    function _push(address account, address asset, uint256 amount, bool refund) private returns (bool ok) {
        if (amount == 0) return true;
        try IERC20(asset).transfer(account, amount) returns (bool success) {
            ok = success;
        } catch { }
        if (ok) emit Settled(account, account, amount, refund);
    }

    /// @notice A contributor takes what it is still owed (its tokens and any unfilled USDT after an opening, or its
    ///         refund) to `to`. Starts the refunds first if they are due. Returns the tokens and the USDT sent.
    function claim(address to) external nonReentrant returns (uint256 tokens, uint256 usdt) {
        if (status == Status.Open && refundable()) _startRefunds();
        Status s = status;
        if (s != Status.Opened && s != Status.Refunding) revert InvalidState();
        Contributor storage c = _contributors[msg.sender];
        if (c.contributed == 0 || c.settled) revert NothingToClaim();
        c.settled = true;
        ++settledCount;
        if (s == Status.Refunding) {
            if (!c.refundSent) {
                c.refundSent = true;
                usdt = c.contributed;
            }
        } else {
            if (!c.tokensSent) {
                c.tokensSent = true;
                tokens = tokensFor(msg.sender);
            }
            if (!c.refundSent) {
                c.refundSent = true;
                usdt = unfilledOf(msg.sender);
            }
        }
        if (tokens != 0) {
            IERC20(token()).safeTransfer(to, tokens);
            emit Settled(msg.sender, to, tokens, false);
        }
        if (usdt != 0) {
            IERC20(quote()).safeTransfer(to, usdt);
            emit Settled(msg.sender, to, usdt, true);
        }
    }

    /// @notice Once every contributor has everything, the rounding dust left goes on (代币取整向下，零头留在底池):
    ///         tokens into the Mint contract's allowance (0xdead for a plain Mint), USDT to the Mint contract, which
    ///         adds it to the pool with its next Mint (the launch's wallet for a plain Mint).
    function burnDust() external nonReentrant {
        if (status != Status.Opened || settledCount != contributors.length) revert InvalidState();
        address s = stair;
        IERC20 q = IERC20(quote());
        _retire(s, IERC20(token()).balanceOf(address(this)));
        uint256 usdt = q.balanceOf(address(this));
        if (usdt != 0) q.safeTransfer(s != address(0) ? s : _treasuryWallet(), usdt);
    }

    function _treasuryWallet() private view returns (address) {
        return Args.addressAt(Args.PARAMS + Args.P_TREASURY_WALLET);
    }

    function _min(uint256 a, uint256 b) private pure returns (uint256) {
        return a < b ? a : b;
    }

    function _max(uint256 a, uint256 b) private pure returns (uint256) {
        return a > b ? a : b;
    }
}
