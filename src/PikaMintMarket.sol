// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { IPikaMintMarket, FloorMove } from "./interfaces/IPikaMint.sol";
import { PikaMintFloor } from "./libraries/PikaMintFloor.sol";
import { PikaMintMath } from "./libraries/PikaMintMath.sol";
import { PikaMintV2, IMintV2Pair, IMintV2Factory } from "./libraries/PikaMintV2.sol";

/// @dev What the market checks of the liquidity contract it binds.
interface PikaMintLiquidityLike {
    function market() external view returns (address);
}

/// @notice The rules of every Pika Mint launch's market (docs/PIKA_MINT_DESIGN.md §16), shared by all Mint launches:
///         one PancakeSwap V2 pair per token, against its quote (USDT), opened by the token's seed contract. A Mint
///         token asks it on every transfer to or from that pair.
/// @dev The pair is PancakeSwap's own: every router, aggregator and wallet trades it. The rules live in the token's
///      transfers, and this contract decides them from what the pair looks like at the transfer:
///      - A transfer out of the pair is a buy when the pair's constant-product check (0.25% fee) already holds on
///        the balances it has: the quote was paid in first, as every router does. It is a liquidity removal when the
///        pair's LP supply fell since the token last looked (the pair burns the LP before it sends). Anything else
///        — a flash swap, a swap paid partly in its callback, a skim — is refused: its price could not be checked
///        when the token leaves. Two removals by others are refused the same way and have to wait: one smaller
///        than a liquidity add no transfer followed (until any trade, or `sync`), and one smaller than the
///        protocol-fee LP PancakeSwap mints at the start of a removal (until the next liquidity add or larger
///        removal by anyone realises that fee — the Mint contract's own adds do, on every Mint). The launch's own
///        liquidity is never removed.
///      - A transfer into the pair is a sale, a liquidity add or a gift; they cannot be told apart and are all
///        charged as a sale — except from the Mint liquidity contract (`liquidity`, R28-19), which only ever sends
///        the token side of a balanced add and mints the LP in the same call (`PikaMintLiquidity`): it pays
///        nothing. Its adds are full range (a V2 pair has no other) and move no price.
///      - Trade tax (需求 0%～5% each way) and the platform's 0.3% trade fee are taken together in the token: out
///        of what a buyer receives, out of what a seller sends. The token sends both to the launch's tax splitter,
///        which turns them into quote (`PikaMintTaxSplitter.settle`). The launch's Mint contract (需求: its own
///        buys are tax-free) and tax splitter pay neither; nor does the seed contract's opening liquidity, which
///        goes in before the pool is open. After the opening the seed contract pays like anyone: it sends a
///        contributor's tokens wherever the contributor says, the pair included (audit 2026-11-29b, L-1).
///        Wallet-to-wallet transfers never come here.
///      - The price limit (涨停), while the launch's guard lasts (登阶门票, days 1–360): no buy may leave the pair's
///        price above the day's base price plus the launch's rate. The base is the time-weighted average of the
///        previous day's last 30 minutes (23:30–24:00 UTC+8; the opening price on day 1), and never more than the
///        last base's own limit. No lower limit.
///        Quote given to the pair (a transfer and `sync`) lifts its price whatever a token does; above the limit
///        nobody can buy, the gift is the holders', and the cap on the base keeps it from lifting later days.
///      - Time-weighted prices come from the pair's own cumulative price (the reserves at the start of each block),
///        checkpointed here on every transfer: 64 checkpoints at least 60 seconds apart; between two the
///        accumulator is interpolated.
///      - 盈利税回收 (需求 3.11.4; docs/PIKA_PROFIT_TAX_DESIGN.md), for a launch with a reclaim pool: a transfer into the
///        pair also pays the profit tax, a fixed share of what the sale fetches at the pair's reserves — less the
///        sell tax, the platform's fee and the pair's not taken off — above what the seller's tokens cost (the
///        token's ledger). The token swaps that part for quote to the reclaim pool in the same transfer. Anybody's
///        liquidity add is charged as the sale it looks like, the Mint liquidity contract's too. Tokens the router
///        sends to the reclaim pool pay the sell tax and the platform's fee as on the pair.
///      It holds no funds and has no owner: nothing about it can be changed once its factory is bound.
contract PikaMintMarket is IPikaMintMarket {
    /// @notice Cap on either trade tax (需求: 0%～5%).
    uint16 public constant MAX_TAX_BPS = 500;
    /// @notice The platform's trade fee on every pair trade, on top of the tax (需求 3.11.1 第八节: 0.3%).
    uint16 public constant PLATFORM_FEE_BPS = 30;
    /// @notice Cap on the price limit (需求: 15%～30%).
    uint16 public constant MAX_LIMIT_UP_BPS = 3000;
    /// @notice Days roll over at 00:00 UTC+8 (北京时间).
    uint256 public constant TZ_OFFSET = 8 hours;
    uint256 public constant BASE_WINDOW = 30 minutes;
    uint32 public constant CHECKPOINT_SPACING = 60;
    uint256 public constant RING_SIZE = 64;
    uint256 private constant BPS = 10_000;

    /// @notice PancakeSwap V2's factory.
    IMintV2Factory public immutable pairFactory;
    address public immutable deployer;
    /// @notice The Mint factory, bound once by the deployer: the only account that registers pools.
    address public factory;
    /// @notice The Mint liquidity contract (R28-19): its transfers into a pair are liquidity adds, not sales. Bound
    ///         once by the deployer, before the factory; zero for none.
    address public liquidity;

    /// @notice Fixed at registration; the factory derives every field from the launch's parameters.
    struct PoolConfig {
        address quote;
        /// @notice Receives the trade tax and the platform fee in the token (the launch's tax splitter).
        address taxSink;
        /// @notice Adds the opening liquidity and opens the market (the launch's seed contract).
        address opener;
        /// @notice The launch's Mint contract. Zero for a plain Mint.
        address minter;
        uint16 buyTaxBps;
        uint16 sellTaxBps;
        /// @notice 涨停 rate; zero for none (plain Mint).
        uint16 limitUpBps;
        /// @notice When the guard ends (00:00 UTC+8 of day 361): the price limit stops (the token's venue
        ///         restriction runs to the same time). Zero for none.
        uint64 guardUntil;
        /// @notice 盈利税回收: the launch's reclaim pool and the tax on a sale's profit; zero without it.
        address reclaim;
        uint16 profitTaxBps;
    }

    enum PoolState {
        None,
        Registered,
        Open
    }

    struct Pool {
        PoolConfig c;
        address pair;
        PoolState state;
        bool tokenIs0;
        uint32 openDay;
        uint32 openTs;
        /// @dev The day of the last base price stored.
        uint32 baseDay;
        /// @dev The pair's LP supply when the token last moved to or from it.
        uint256 lpSupply;
        /// @notice The tax and the platform fee charged so far, in the token.
        uint128 taxLevied;
        uint128 feeLevied;
    }

    struct Checkpoint {
        uint32 ts;
        uint256 cumulative;
    }

    struct Ring {
        uint8 newest;
        uint8 count;
        Checkpoint[64] at;
    }

    mapping(address token => Pool) private pools;
    mapping(address token => Ring) private rings;
    /// @dev The day's base price (quote per token × 1e18), stored by the day's first transfer.
    mapping(address token => mapping(uint256 day => uint256)) private bases;

    error Unauthorized();
    error InvalidConfiguration();
    error UnknownPool();
    error NotOpen();
    /// @notice The token left its pair without the pair's price being settled: a flash swap, a swap paid partly
    ///         afterwards, a skim. Pay first, as routers do.
    error UnpaidSwap();
    error PriceLimit(uint256 priceE18, uint256 limitE18);

    event FactoryBound(address factory);
    event LiquidityBound(address liquidity);
    event PoolRegistered(address indexed token, address indexed pair, PoolConfig config);
    event PoolOpened(address indexed token, address indexed pair, uint256 priceE18);
    /// @notice A transfer between the pair and `account` that paid the launch's tax and the platform's fee, both in
    ///         the token (`buy`: the pair sent `amount` and the account received it less both).
    event Levied(address indexed token, address indexed account, bool buy, uint256 amount, uint256 tax, uint256 fee);
    /// @notice 盈利税回收: a sale's profit tax. `proceeds` less `basis` is the profit; `skim` of the tokens are swapped
    ///         for `taxQuote`, which the reclaim pool receives.
    event ProfitTaxed(
        address indexed token, address indexed account, uint256 amount, uint256 proceeds, uint256 basis, uint256 skim, uint256 taxQuote
    );

    constructor(IMintV2Factory pairFactory_) {
        if (address(pairFactory_).code.length == 0) revert InvalidConfiguration();
        pairFactory = pairFactory_;
        deployer = msg.sender;
    }

    function bindFactory(address factory_) external {
        if (msg.sender != deployer || factory != address(0) || factory_.code.length == 0) revert Unauthorized();
        factory = factory_;
        emit FactoryBound(factory_);
    }

    /// @notice The deployer binds the liquidity contract once, before the factory: once the factory is bound
    ///         nothing here changes.
    function bindLiquidity(address liquidity_) external {
        if (
            msg.sender != deployer || factory != address(0) || liquidity != address(0) || liquidity_.code.length == 0
                || PikaMintLiquidityLike(liquidity_).market() != address(this)
        ) revert Unauthorized();
        liquidity = liquidity_;
        emit LiquidityBound(liquidity_);
    }

    // ---------------------------------------------------------------------------------------------------------
    // Pools
    // ---------------------------------------------------------------------------------------------------------

    /// @notice The factory registers a launch's pool before its seed contract funds it: the token's PancakeSwap pair
    ///         against the quote (created if nobody has yet). Fixed afterwards.
    function registerPool(address token, PoolConfig calldata c) external returns (address pair) {
        if (msg.sender != factory) revert Unauthorized();
        if (
            pools[token].state != PoolState.None || token == c.quote || token == address(0) || c.quote == address(0)
                || c.taxSink == address(0) || c.opener == address(0) || c.buyTaxBps > MAX_TAX_BPS
                || c.sellTaxBps > MAX_TAX_BPS || c.limitUpBps > MAX_LIMIT_UP_BPS
                || (c.limitUpBps != 0 && c.guardUntil <= block.timestamp)
                || (c.reclaim != address(0) && c.minter != address(0)) || c.profitTaxBps >= BPS
                || (c.reclaim == address(0) && c.profitTaxBps != 0)
        ) revert InvalidConfiguration();
        pair = pairFactory.getPair(token, c.quote);
        if (pair == address(0)) pair = pairFactory.createPair(token, c.quote);
        Pool storage p = pools[token];
        p.c = c;
        p.pair = pair;
        p.state = PoolState.Registered;
        p.tokenIs0 = IMintV2Pair(pair).token0() == token;
        emit PoolRegistered(token, pair, c);
    }

    /// @notice The launch's seed contract opens the market once it has added the opening liquidity: the pair's
    ///         price now is day 1's base.
    function open(address token) external {
        Pool storage p = pools[token];
        if (p.state != PoolState.Registered || msg.sender != p.c.opener) revert Unauthorized();
        IMintV2Pair pair = IMintV2Pair(p.pair);
        (uint256 t, uint256 q) = PikaMintV2.reserves(pair, p.tokenIs0);
        if (t == 0 || q == 0) revert NotOpen();
        p.state = PoolState.Open;
        uint256 day = today();
        // Days since 1970 and seconds fit 32 bits for a long time yet.
        // forge-lint: disable-next-line(unsafe-typecast)
        p.openDay = uint32(day);
        // forge-lint: disable-next-line(unsafe-typecast)
        p.openTs = uint32(block.timestamp);
        // forge-lint: disable-next-line(unsafe-typecast)
        p.baseDay = uint32(day);
        p.lpSupply = pair.totalSupply();
        uint256 price = PikaMintV2.priceE18(t, q);
        bases[token][day] = price;
        Ring storage r = rings[token];
        r.count = 1;
        // forge-lint: disable-next-line(unsafe-typecast)
        r.at[0] = Checkpoint({ ts: uint32(block.timestamp), cumulative: PikaMintV2.cumulativePrice(pair, p.tokenIs0) });
        emit PoolOpened(token, p.pair, price);
    }

    function poolConfig(address token) external view returns (PoolConfig memory) {
        return pools[token].c;
    }

    function poolState(address token) external view returns (PoolState) {
        return pools[token].state;
    }

    /// @notice The launch's pair and which side of it the token is.
    function pairOf(address token) public view returns (address pair, bool tokenIs0) {
        Pool storage p = pools[token];
        if (p.state == PoolState.None) revert UnknownPool();
        return (p.pair, p.tokenIs0);
    }

    /// @notice The tax and the platform fee charged so far on `token`'s pair, in the token.
    function levied(address token) external view returns (uint256 tax, uint256 fee) {
        Pool storage p = pools[token];
        return (p.taxLevied, p.feeLevied);
    }

    /// @notice Whether the launch's guard (the price limit) is in effect.
    function guarded(address token) public view returns (bool) {
        return block.timestamp < pools[token].c.guardUntil;
    }

    /// @notice The launch's day 1 and the time its pool opened.
    function opening(address token) external view returns (uint256 openDay, uint256 openTs) {
        Pool storage p = pools[token];
        return (p.openDay, p.openTs);
    }

    // ---------------------------------------------------------------------------------------------------------
    // The token's transfers to and from its pair
    // ---------------------------------------------------------------------------------------------------------

    /// @inheritdoc IPikaMintMarket
    function onPairTransfer(address from, address to, uint256 amount) external returns (uint256 tax, uint256 fee) {
        (tax, fee,) = _onPair(msg.sender, pools[msg.sender], from, to, amount);
    }

    /// @inheritdoc IPikaMintMarket
    function onFloorTransfer(address from, address to, uint256 amount, uint256 basis)
        external
        returns (FloorMove memory m)
    {
        address token = msg.sender;
        Pool storage p = pools[token];
        if (p.c.reclaim == address(0)) revert UnknownPool();
        if (from != p.pair && to == p.c.reclaim) {
            // Tokens for the reclaim pool: a sale to it, which the router pays for (`PikaMintReclaim.redeem`).
            if (!_exempt(p.c, from)) (m.tax, m.fee) = _levy(token, p, from, false, amount);
            return m;
        }
        Kind kind;
        (m.tax, m.fee, kind) = _onPair(token, p, from, to, amount);
        (uint256 t, uint256 q) = PikaMintV2.reserves(IMintV2Pair(p.pair), p.tokenIs0);
        if (kind == Kind.Buy) {
            // What the buy took, not more than its tokens need at the pair's reserves: quote left over is a gift.
            m.paid = Math.min(
                IERC20(p.c.quote).balanceOf(p.pair) - q, PikaMintFloor.amountIn(amount, q, t)
            );
        } else if (kind == Kind.Sale && p.c.profitTaxBps != 0) {
            uint256 proceeds = PikaMintFloor.proceeds(amount - m.tax, t, q);
            m.skimQuote = PikaMintFloor.profitTax(proceeds, basis, p.c.profitTaxBps);
            if (m.skimQuote == 0) return m;
            // At most 95% of the proceeds: always fewer tokens than the platform's fee and the pair's leave of them.
            m.skim = PikaMintFloor.amountIn(m.skimQuote, t, q);
            emit ProfitTaxed(token, from, amount, proceeds, basis, m.skim, m.skimQuote);
        }
    }

    /// @dev What a transfer to or from the pair is. `None`: the opening liquidity, a liquidity removal, or the launch's
    ///      own tax splitter, Mint contract or reclaim pool.
    enum Kind {
        None,
        Buy,
        Sale
    }

    function _onPair(address token, Pool storage p, address from, address to, uint256 amount)
        private
        returns (uint256 tax, uint256 fee, Kind kind)
    {
        address pair = p.pair;
        if (p.state != PoolState.Open) {
            // Before the opening only the seed contract's opening liquidity goes in.
            if (p.state != PoolState.Registered || from != p.c.opener || to != pair) revert NotOpen();
            return (0, 0, Kind.None);
        }
        if (from == to) revert UnpaidSwap();
        _touch(token, p);
        uint256 supply = IMintV2Pair(pair).totalSupply();
        bool buy = from == pair;
        if (buy) {
            // The pair burns the LP before it sends: a lower supply is a liquidity removal, which moves no price.
            if (supply < p.lpSupply) {
                p.lpSupply = supply;
                return (0, 0, Kind.None);
            }
            _checkBuy(token, p, amount);
        } else if (from == liquidity && from != address(0) && p.c.reclaim == address(0)) {
            // The token side of a balanced add; the LP is minted right after (and `sync` records the new supply).
            p.lpSupply = supply;
            return (0, 0, Kind.None);
        }
        p.lpSupply = supply;
        address account = buy ? to : from;
        if (_exempt(p.c, account)) return (0, 0, Kind.None);
        kind = buy ? Kind.Buy : Kind.Sale;
        (tax, fee) = _levy(token, p, account, buy, amount);
    }

    /// @notice The launch's tax and the platform's fee on `amount` of its tokens bought or sold.
    function levyOn(address token, uint256 amount, bool buy) external view returns (uint256 tax, uint256 fee) {
        return _split(pools[token].c, amount, buy);
    }

    function _split(PoolConfig storage c, uint256 amount, bool buy) private view returns (uint256 tax, uint256 fee) {
        uint256 rate = uint256(buy ? c.buyTaxBps : c.sellTaxBps) + PLATFORM_FEE_BPS;
        uint256 levy = PikaMintMath.feeAt(amount, rate);
        fee = levy * PLATFORM_FEE_BPS / rate;
        tax = levy - fee;
    }

    /// @dev Charges the tax and the fee and counts them for the tax splitter.
    function _levy(address token, Pool storage p, address account, bool buy, uint256 amount)
        private
        returns (uint256 tax, uint256 fee)
    {
        (tax, fee) = _split(p.c, amount, buy);
        // A token's supply is far below 2^128.
        // forge-lint: disable-next-line(unsafe-typecast)
        p.taxLevied += uint128(tax);
        // forge-lint: disable-next-line(unsafe-typecast)
        p.feeLevied += uint128(fee);
        emit Levied(token, account, buy, amount, tax, fee);
    }

    /// @dev A transfer out of the pair that is not a liquidity removal: it must be a buy already paid for, and while
    ///      the guard lasts it must not leave the price above today's limit.
    function _checkBuy(address token, Pool storage p, uint256 amount) private view {
        IMintV2Pair pair = IMintV2Pair(p.pair);
        (uint256 t, uint256 q) = PikaMintV2.reserves(pair, p.tokenIs0);
        uint256 tokenBalance = IERC20(token).balanceOf(address(pair));
        uint256 quoteBalance = IERC20(p.c.quote).balanceOf(address(pair));
        if (!PikaMintV2.paid(tokenBalance, quoteBalance, t, q, amount)) revert UnpaidSwap();
        if (p.c.limitUpBps == 0 || block.timestamp >= p.c.guardUntil) return;
        uint256 limit = _limit(bases[token][today()], p.c.limitUpBps);
        uint256 price = Math.mulDiv(quoteBalance, 1e18, tokenBalance - amount);
        if (price > limit) revert PriceLimit(price, limit);
    }

    /// @dev The launch's tax splitter, Mint contract and reclaim pool (which only buys): none moves tokens to the pair on anyone's instruction
    ///      (the splitter pays dividends in the token to any address but the pair: audit 2026-12-03, M-L1).
    ///      The seed contract (`opener`) is not exempt once the pool is open: `PikaMintSeed.claim` sends a
    ///      contributor's tokens to any address, and to the pair that is a sale (audit 2026-11-29b, L-1).
    function _exempt(PoolConfig storage c, address account) private view returns (bool) {
        return account == c.taxSink || (account == c.minter && account != address(0))
            || (account == c.reclaim && account != address(0));
    }

    /// @notice Brings what this contract remembers of `token`'s pair up to date: the LP supply (after a liquidity
    ///         add no transfer followed, a smaller removal would otherwise be taken for an unpaid swap), today's
    ///         base price and a price checkpoint. Anyone may call it.
    function sync(address token) external {
        Pool storage p = pools[token];
        if (p.state != PoolState.Open) revert NotOpen();
        _touch(token, p);
        p.lpSupply = IMintV2Pair(p.pair).totalSupply();
    }

    /// @dev Before anything moves: the day's base price is fixed (from the checkpoints as they stood before today's
    ///      first transfer) and a checkpoint is taken.
    function _touch(address token, Pool storage p) private {
        if (p.c.limitUpBps != 0 && block.timestamp < p.c.guardUntil) {
            uint256 day = today();
            if (bases[token][day] == 0) {
                bases[token][day] = _baseOf(token, p, day);
                // forge-lint: disable-next-line(unsafe-typecast)
                p.baseDay = uint32(day);
            }
        }
        Ring storage r = rings[token];
        // forge-lint: disable-next-line(unsafe-typecast)
        uint32 nowTs = uint32(block.timestamp);
        if (nowTs - r.at[r.newest].ts < CHECKPOINT_SPACING) return;
        // Below RING_SIZE (64).
        // forge-lint: disable-next-line(unsafe-typecast)
        uint8 next = uint8((uint256(r.newest) + 1) % RING_SIZE);
        r.at[next] = Checkpoint({ ts: nowTs, cumulative: PikaMintV2.cumulativePrice(IMintV2Pair(p.pair), p.tokenIs0) });
        r.newest = next;
        if (r.count < RING_SIZE) r.count++;
    }

    // ---------------------------------------------------------------------------------------------------------
    // Days, prices, the limit
    // ---------------------------------------------------------------------------------------------------------

    /// @notice The day number (UTC+8) of a timestamp; the opening day is the launch's day 1.
    function dayOf(uint256 ts) public pure returns (uint256) {
        return (ts + TZ_OFFSET) / 1 days;
    }

    function today() public view returns (uint256) {
        return dayOf(block.timestamp);
    }

    /// @notice 00:00 UTC+8 of `day`, as a timestamp.
    function dayStart(uint256 day) public pure returns (uint256) {
        return day * 1 days - TZ_OFFSET;
    }

    /// @notice The pair's price now (quote per token × 1e18), from its reserves.
    function spotPriceE18(address token) public view returns (uint256) {
        (address pair, bool tokenIs0) = pairOf(token);
        (uint256 t, uint256 q) = PikaMintV2.reserves(IMintV2Pair(pair), tokenIs0);
        return PikaMintV2.priceE18(t, q);
    }

    /// @notice Today's base price: stored by today's first transfer, or what it would store now.
    function basePriceE18(address token) public view returns (uint256) {
        Pool storage p = pools[token];
        if (p.state != PoolState.Open) revert NotOpen();
        uint256 day = today();
        uint256 b = bases[token][day];
        return b != 0 ? b : _baseOf(token, p, day);
    }

    /// @notice Today's price limit (the highest price a buy may leave), or zero when none applies.
    function limitPriceE18(address token) public view returns (uint256) {
        Pool storage p = pools[token];
        if (p.c.limitUpBps == 0 || block.timestamp >= p.c.guardUntil) return 0;
        return _limit(basePriceE18(token), p.c.limitUpBps);
    }

    /// @notice The most quote a buy may still put into the pair today, counting what already sits in it unswapped;
    ///         `type(uint256).max` when no limit applies, zero when the price is at the limit.
    function quoteToLimit(address token) external view returns (uint256) {
        uint256 limit = limitPriceE18(token);
        if (limit == 0) return type(uint256).max;
        Pool storage p = pools[token];
        IMintV2Pair pair = IMintV2Pair(p.pair);
        (uint256 t, uint256 q) = PikaMintV2.reserves(pair, p.tokenIs0);
        return PikaMintV2.quoteToPrice(
            IERC20(token).balanceOf(address(pair)), IERC20(p.c.quote).balanceOf(address(pair)), t, q, limit
        );
    }

    /// @notice The time-weighted average price over the last `window` seconds (from the opening at most). The
    ///         pair accumulates the price its reserves held at the start of each block, so a price moved in the
    ///         current block has no weight yet.
    function twapPriceE18(address token, uint256 window) public view returns (uint256) {
        Pool storage p = pools[token];
        if (p.state != PoolState.Open || window == 0) revert NotOpen();
        uint256 end = block.timestamp;
        uint256 start = end > window ? end - window : 0;
        if (start < p.openTs) start = p.openTs;
        if (end == start) return spotPriceE18(token);
        return _average(token, p, start, end);
    }

    function _limit(uint256 baseE18, uint256 limitUpBps) private pure returns (uint256) {
        return baseE18 * (BPS + limitUpBps) / BPS;
    }

    /// @dev The previous day's 23:30–24:00 average (only its part after the opening); the last base if there is no
    ///      such window. Never above the last base's own limit, however many days passed since: a base is stored on
    ///      every day with a transfer, so days without one had no buy either and the price could not have risen on
    ///      them — except by quote given to the pair, which lifts its price past the limit and must not lift later
    ///      days' limits with it.
    function _baseOf(address token, Pool storage p, uint256 day) private view returns (uint256) {
        uint256 last = bases[token][p.baseDay];
        if (day <= p.baseDay) return last;
        uint256 end = dayStart(day);
        uint256 start = end - BASE_WINDOW;
        if (start < p.openTs) start = p.openTs;
        if (end <= start) return last;
        uint256 average = _average(token, p, start, end);
        if (average == 0) return last;
        return Math.min(average, _limit(last, p.c.limitUpBps));
    }

    function _average(address token, Pool storage p, uint256 start, uint256 end) private view returns (uint256) {
        uint256 delta;
        unchecked {
            delta = _cumulativeAt(token, p, end) - _cumulativeAt(token, p, start);
        }
        return PikaMintV2.averagePriceE18(delta, end - start);
    }

    /// @dev The pair's cumulative price at time `t`: exact now; before, interpolated between the checkpoints around
    ///      `t` (the newest and now, past the newest). Before the oldest checkpoint, the oldest.
    function _cumulativeAt(address token, Pool storage p, uint256 t) private view returns (uint256) {
        uint256 current = PikaMintV2.cumulativePrice(IMintV2Pair(p.pair), p.tokenIs0);
        if (t >= block.timestamp) return current;
        Ring storage r = rings[token];
        uint256 oldest = (uint256(r.newest) + RING_SIZE + 1 - r.count) % RING_SIZE;
        if (t <= r.at[oldest].ts) return r.at[oldest].cumulative;
        // Binary search for the last checkpoint at or before t, over logical positions 0 (oldest) .. count-1.
        uint256 lo = 0;
        uint256 hi = uint256(r.count) - 1;
        while (lo < hi) {
            uint256 mid = (lo + hi + 1) / 2;
            if (r.at[(oldest + mid) % RING_SIZE].ts <= t) lo = mid;
            else hi = mid - 1;
        }
        Checkpoint memory a = r.at[(oldest + lo) % RING_SIZE];
        Checkpoint memory b = lo + 1 < r.count
            ? r.at[(oldest + lo + 1) % RING_SIZE]
            // forge-lint: disable-next-line(unsafe-typecast)
            : Checkpoint({ ts: uint32(block.timestamp), cumulative: current });
        if (t == a.ts || b.ts == a.ts) return a.cumulative;
        unchecked {
            // The accumulator wraps; a difference between two checkpoints does not.
            return a.cumulative + Math.mulDiv(b.cumulative - a.cumulative, t - a.ts, b.ts - a.ts);
        }
    }
}
