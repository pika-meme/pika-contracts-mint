// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { ReentrancyGuardTransient } from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import { ECDSA } from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import { EIP712 } from "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import { PikaMintMarket } from "./PikaMintMarket.sol";
import { PikaMintToken } from "./PikaMintToken.sol";
import { PikaMintMath } from "./libraries/PikaMintMath.sol";
import { PikaMintV2, IMintV2Pair } from "./libraries/PikaMintV2.sol";
import { StairParams } from "./interfaces/IPikaMintLaunch.sol";
import { PikaMintArgs as Args } from "./libraries/PikaMintArgs.sol";

interface IMintFactoryForStair {
    function config() external view returns (IMintConfigForStair);
}

interface IMintConfigForStair {
    function signer() external view returns (address);
    function platformRecipient() external view returns (address);
}

/// @notice 登阶门票: the 360-day ticket Mint of one launch (design §6; 需求 3.11.1 三、规则与计算, 第八节).
/// @dev One ticket costs the current round's ticket price in USDT and gives `ticket price ÷ execution price` tokens.
///      Tokens are minted on demand (R28-30, 2026-12-04): the opening burns what of the 1B supply the seed phase and the
///      pool do not need into this contract's allowance on the token (`PikaMintToken.mintable`), and each Mint mints
///      what the buyer and the liquidity need beyond what it holds, so the total ever minted stays within 1B and the
///      on-chain supply is what was minted. `reserve` is that allowance plus what it holds.
///      Per Mint:
///      1. Checks: the server's signature for the wallet's tickets today, the wallet's lifetime cap, the day's global
///         quota (基础票量 + the quote in this launch's own liquidity — the opening's and every Mint's — at today's
///         base price × 底池额度比例 ÷ ticket price, fixed by the day's first Mint), the pause rule (no Mint while the
///         pool price is more than 3% below the 10-minute TWAP; a price below the round's floor no longer pauses,
///         R23-22, 2026-11-29) and the reserve.
///      2. The payment splits: the treasury share (20% of it to the platform, 80% to the launch's wallet, at once);
///         of the pool share, α buys on the pool up to the day's price limit (free of tax and fee); the rest, with
///         whatever α did not spend, is paired with reserve tokens at the pool price and added to the pair, the LP
///         tokens to 0xdead.
///      3. The execution price is the pool price after α's buy (never below the floor); the buyer gets what α bought
///         plus reserve tokens for the rest, and sets the least it accepts (`minTokensOut`).
///      Rounds advance every `ticketsPerRound` tickets, mid-day if so: the ticket price rises by its step and the floor
///      by one step; 30 days without a new round lower the floor one step (never below the opening price). The Mint
///      ends early once the allowance cannot cover another ticket (铸满提前结束); day 361 (UTC+8) closes it for good:
///      the allowance left is void, and anyone may send the few tokens and the quote dust still here on (`finish`).
///      It keeps no funds between Mints (but the pool's rounding dust, which goes into the next
///      Mint's liquidity) and has no owner. Quote sent to it from outside is not its pool money: beyond
///      `CARRY_CAP` it is left alone until `finish` (audit 2026-11-28, L-1).
///      Gas (2026-12-03, docs/PIKA_MINT_LIMIT_LIQUIDITY.md §5): the launch's fixed settings are the clone's immutable
///      arguments (`PikaMintArgs`: the common head, then the seed, the pair, the start and the end).
contract PikaStairMint is EIP712, ReentrancyGuardTransient {
    using SafeERC20 for IERC20;

    bytes32 public constant QUOTA_TYPEHASH =
        keccak256("Quota(address account,uint256 day,uint256 maxTickets,address inviter)");
    uint256 public constant PLATFORM_CUT_BPS = 2000;
    uint256 public constant TWAP_WINDOW = 10 minutes;
    /// @notice No Mint while the price is more than this below the TWAP (3%).
    uint256 public constant TWAP_GUARD_BPS = 300;
    uint256 public constant FLOOR_DECAY = 30 days;
    /// @notice The most quote held before a Mint that goes into its liquidity with it: 0.001 USDT, far above the
    ///         rounding dust earlier Mints and the seed phase leave. What is held beyond it was sent in from outside
    ///         and would use up the reserve as liquidity (audit 2026-11-28, L-1).
    uint256 public constant CARRY_CAP = 1e15;
    address public constant DEAD = 0x000000000000000000000000000000000000dEaD;
    uint256 private constant BPS = 10_000;

    /// @dev This contract's own arguments, after the common head.
    uint256 private constant A_SEED = Args.TAIL;
    uint256 private constant A_PAIR = Args.TAIL + 20;
    uint256 private constant A_START = Args.TAIL + 40;
    uint256 private constant A_END = Args.TAIL + 48;
    // Offsets in the packed 登阶门票 parameters (PikaMintArgs.stairParams).
    uint256 private constant S_BASE_TICKETS = 0;
    uint256 private constant S_POOL_QUOTA_BPS = 4;
    uint256 private constant S_TICKETS_PER_ROUND = 38;
    uint256 private constant S_TICKET_PRICE_STEP_BPS = 42;
    uint256 private constant S_FLOOR_STEP_BPS = 44;
    uint256 private constant S_ALPHA_BPS = 48;
    uint256 private constant S_WALLET_CAP = 50;

    PikaMintMarket public immutable market;
    /// @dev The implementation itself (never used: every clone checks it is not this).
    address private immutable self;

    /// @notice The current round (1-based), its tickets sold and its ticket price.
    uint256 public round;
    uint256 public soldInRound;
    uint256 public ticketPrice;
    uint256 public totalSold;
    /// @dev The floor step reached at the last new round, and when; `floorTier` applies the decay since.
    uint256 private tierAtAdvance;
    uint64 private lastAdvanceTs;
    mapping(uint256 day => uint256) private quotaPlusOne;
    mapping(uint256 day => uint256) public soldOnDay;
    mapping(address account => mapping(uint256 day => uint256)) public usedOnDay;
    mapping(address account => uint256) public walletTickets;
    /// @notice This launch's own liquidity in its pool: the opening's and every Mint's (all owned by 0xdead). The
    ///         day's quota counts the quote in it, not in anyone else's positions (需求 第八节).
    uint256 public ownLiquidity;
    /// @notice Whether `finish` ran after day 360.
    bool public finished;

    error InvalidState();
    error InvalidAmount();
    error Expired();
    error MintClosed();
    error MintPaused();
    error InvalidSignature();
    error PersonalQuota();
    error WalletCap();
    error DailyQuota();
    error ReserveExhausted();
    error Slippage(uint256 tokensOut, uint256 minTokensOut);
    error CostExceeded(uint256 cost, uint256 maxCost);

    event Minted(
        address indexed account,
        address indexed inviter,
        uint256 indexed day,
        uint256 tickets,
        uint256 paid,
        uint256 tokensOut,
        uint256 execPriceE18,
        uint256 roundAfter
    );
    event RoundAdvanced(uint256 round, uint256 ticketPrice, uint256 floorTier);
    event DayQuotaSet(uint256 indexed day, uint256 tickets, uint256 poolQuote);
    event OpeningLiquidity(uint256 liquidity);
    /// @notice After day 360: the tokens still held went to 0xdead, the quote dust to the launch's wallet.
    event Finished(uint256 tokens, uint256 quoteDust);

    constructor(PikaMintMarket market_) EIP712("PikaStairMint", "1") {
        market = market_;
        self = address(this);
        round = 1; // the implementation itself is never used
    }

    /// @notice Starts round 1, once, by the factory when the launch opens, in the transaction that creates this clone
    ///         (its arguments: `PikaMintArgs.encode(factory, token, quote, params, abi.encodePacked(seed, pair,
    ///         uint64 start, uint64 end))`).
    function initialize() external {
        if (address(this) == self || round != 0 || msg.sender != factory()) revert InvalidState();
        round = 1;
        ticketPrice = Args.stairParams().startTicketPrice;
        lastAdvanceTs = uint64(block.timestamp);
    }

    function factory() public view returns (address) {
        return Args.factory();
    }

    /// @notice The launch's seed contract: reports the opening's liquidity once.
    function seed() public view returns (address) {
        return Args.addressAt(A_SEED);
    }

    function token() public view returns (address) {
        return Args.token();
    }

    function quote() public view returns (address) {
        return Args.quote();
    }

    /// @notice The launch's PancakeSwap pair and which side of it the token is (a V2 pair sorts its tokens).
    function pair() public view returns (address) {
        return Args.addressAt(A_PAIR);
    }

    function tokenIs0() public view returns (bool) {
        return token() < quote();
    }

    function treasuryWallet() public view returns (address) {
        return Args.addressAt(Args.PARAMS + Args.P_TREASURY_WALLET);
    }

    function treasuryBps() public view returns (uint16) {
        return uint16(Args.param(Args.P_TREASURY_BPS, 2));
    }

    function openPriceE18() public view returns (uint256) {
        return Args.param(Args.P_OPEN_PRICE, 32);
    }

    function startTs() external view returns (uint64) {
        return uint64(Args.number(A_START, 8));
    }

    function endTs() public view returns (uint64) {
        return uint64(Args.number(A_END, 8));
    }

    function stairParams() external view returns (StairParams memory) {
        return Args.stairParams();
    }

    /// @dev A field of the 登阶门票 parameters (`S_…`, `size` bytes).
    function _sp(uint256 field, uint256 size) private view returns (uint256) {
        return Args.param(Args.P_STAIR_PARAMS + field, size);
    }

    /// @notice The seed contract reports the opening's liquidity (it is this launch's own from the start).
    function noteOpening(uint256 liquidity) external {
        if (msg.sender != seed() || ownLiquidity != 0) revert InvalidState();
        ownLiquidity = liquidity;
        emit OpeningLiquidity(liquidity);
    }

    /// @notice The reserve: what this contract may still mint for the tickets to come (zero from day 361), plus
    ///         tokens it holds.
    function reserve() public view returns (uint256) {
        address token_ = token();
        return PikaMintToken(token_).mintable() + IERC20(token_).balanceOf(address(this));
    }

    /// @dev Makes sure this contract holds `amount` tokens, minting the shortfall from its allowance.
    function _hold(address token_, uint256 amount) private {
        uint256 held = IERC20(token_).balanceOf(address(this));
        if (held >= amount) return;
        if (PikaMintToken(token_).mintable() < amount - held) revert ReserveExhausted();
        PikaMintToken(token_).stairMint(address(this), amount - held);
    }

    /// @notice Whether the reserve can no longer cover a ticket: the buyer's tokens and the liquidity's, each at most
    ///         the ticket price at the floor, with a margin (需求: 储备用完就提前结束 Mint).
    function exhausted() public view returns (bool) {
        return reserve() < Math.mulDiv(ticketPrice * 2, 1e18, floorPriceE18()) + 1e18;
    }

    /// @notice Whether the ticket Mint is over: after day 360, or with the reserve used up.
    function ended() external view returns (bool) {
        return block.timestamp >= endTs() || exhausted();
    }

    // ---------------------------------------------------------------------------------------------------------
    // Prices, floor, quota
    // ---------------------------------------------------------------------------------------------------------

    /// @notice The floor step in effect: one per new round, minus one per 30 days without one, never below zero.
    function floorTier() public view returns (uint256) {
        uint256 decay = (block.timestamp - lastAdvanceTs) / FLOOR_DECAY;
        return tierAtAdvance > decay ? tierAtAdvance - decay : 0;
    }

    /// @notice The round's floor price (quote per token × 1e18): the opening price raised by the floor step per tier.
    function floorPriceE18() public view returns (uint256) {
        return Math.mulDiv(openPriceE18(), PikaMintMath.powE18(1e18 + uint256(_sp(S_FLOOR_STEP_BPS, 2)) * 1e14, floorTier()), 1e18);
    }

    /// @notice The pool price now (quote per token × 1e18).
    function spotPriceE18() public view returns (uint256) {
        return market.spotPriceE18(token());
    }

    /// @notice The 10-minute time-weighted price (quote per token × 1e18).
    function twapPriceE18() public view returns (uint256) {
        return market.twapPriceE18(token(), TWAP_WINDOW);
    }

    /// @notice Whether Mint is paused now (需求: 现价比 10 分钟 TWAP 低 3% 以上). Since R23-22 (2026-11-29) a price
    ///         below the round's floor does not pause: Mint goes on, still at no less than the floor (the page warns).
    function paused() public view returns (bool) {
        return _paused(spotPriceE18());
    }

    function _paused(uint256 spot) private view returns (bool) {
        return spot * BPS < twapPriceE18() * (BPS - TWAP_GUARD_BPS);
    }

    /// @notice The day's global tickets: fixed by the day's first Mint, or what it would fix now.
    function dayQuota(uint256 day) public view returns (uint256 tickets, uint256 poolQuote) {
        uint256 stored = quotaPlusOne[day];
        if (stored != 0) return (stored - 1, 0);
        address token_ = token();
        poolQuote = PikaMintV2.quoteAt(IMintV2Pair(pair()), tokenIs0(), ownLiquidity, market.basePriceE18(token_));
        // The pool's quote read back from its liquidity is rounded down by a few wei; one millionth of a USDT makes an
        // exact amount count as itself (需求's example: 30 + 8,000 × 5% ÷ 10 = 70).
        tickets = _sp(S_BASE_TICKETS, 4) + (poolQuote + 1e12) * _sp(S_POOL_QUOTA_BPS, 2) / BPS / ticketPrice;
    }

    /// @notice What `tickets` more tickets cost now, across rounds.
    function costOf(uint256 tickets) external view returns (uint256 cost) {
        uint256 sold = soldInRound;
        uint256 price = ticketPrice;
        uint256 perRound = _sp(S_TICKETS_PER_ROUND, 4);
        uint256 step = _sp(S_TICKET_PRICE_STEP_BPS, 2);
        while (tickets != 0) {
            uint256 take = _min(tickets, perRound - sold);
            cost += take * price;
            tickets -= take;
            sold += take;
            if (sold == perRound) {
                sold = 0;
                price = price * (BPS + step) / BPS;
            }
        }
    }

    // ---------------------------------------------------------------------------------------------------------
    // Mint
    // ---------------------------------------------------------------------------------------------------------

    /// @notice Mint `tickets` tickets. `maxTickets` and `inviter` are what the server signed for the caller today
    ///         (`signature`); `maxCost` is the most quote the caller pays and `minTokensOut` the least it accepts
    ///         (滑点保护).
    /// @dev The two bounds do not stand in for each other: a round filled by others while the transaction waits
    ///      raises the ticket price, and at an unchanged delivery price the larger payment also delivers more tokens,
    ///      so `minTokensOut` alone lets the payment grow up to the caller's allowance (review 2026-12-05 M1).
    function mint(
        uint256 tickets,
        uint256 maxTickets,
        address inviter,
        bytes calldata signature,
        uint256 maxCost,
        uint256 minTokensOut,
        uint256 deadline
    ) external nonReentrant returns (uint256 tokensOut) {
        if (block.timestamp > deadline) revert Expired();
        if (address(this) == self || block.timestamp >= endTs()) revert MintClosed();
        if (tickets == 0) revert InvalidAmount();
        if (exhausted()) revert ReserveExhausted();
        uint256 day = _admit(tickets, maxTickets, inviter, signature);
        uint256 cost = _sell(tickets);
        if (cost > maxCost) revert CostExceeded(cost, maxCost);
        uint256 exec;
        (tokensOut, exec) = _execute(cost, minTokensOut);
        emit Minted(msg.sender, inviter, day, tickets, cost, tokensOut, exec, round);
    }

    /// @dev Signature, the wallet's day and lifetime tickets, the pause rule and the day's global quota; then counts
    ///      the tickets.
    function _admit(uint256 tickets, uint256 maxTickets, address inviter, bytes calldata signature)
        private
        returns (uint256 day)
    {
        day = market.today();
        _verify(msg.sender, day, maxTickets, inviter, signature);
        if (usedOnDay[msg.sender][day] + tickets > maxTickets) revert PersonalQuota();
        if (walletTickets[msg.sender] + tickets > _sp(S_WALLET_CAP, 4)) revert WalletCap();
        if (_paused(spotPriceE18())) revert MintPaused();
        uint256 quota = quotaPlusOne[day];
        if (quota == 0) {
            uint256 poolQuote;
            (quota, poolQuote) = dayQuota(day);
            quotaPlusOne[day] = quota + 1;
            emit DayQuotaSet(day, quota, poolQuote);
        } else {
            quota -= 1;
        }
        if (soldOnDay[day] + tickets > quota) revert DailyQuota();
        usedOnDay[msg.sender][day] += tickets;
        walletTickets[msg.sender] += tickets;
        soldOnDay[day] += tickets;
        totalSold += tickets;
    }

    /// @dev Takes the payment, pays the treasury share, buys α, delivers the buyer's tokens and adds the rest to the
    ///      pool.
    function _execute(uint256 cost, uint256 minTokensOut) private returns (uint256 tokensOut, uint256 exec) {
        IERC20 q = IERC20(quote());
        uint256 aside = q.balanceOf(address(this));
        aside = aside > CARRY_CAP ? aside - CARRY_CAP : 0;
        q.safeTransferFrom(msg.sender, address(this), cost);
        uint256 treasury = cost * treasuryBps() / BPS;
        uint256 platform = treasury * PLATFORM_CUT_BPS / BPS;
        if (platform != 0) q.safeTransfer(IMintFactoryForStair(factory()).config().platformRecipient(), platform);
        if (treasury > platform) q.safeTransfer(treasuryWallet(), treasury - platform);

        _buy((cost - treasury) * _sp(S_ALPHA_BPS, 2) / BPS);
        exec = spotPriceE18();
        uint256 floor = floorPriceE18();
        if (exec < floor) exec = floor;
        tokensOut = cost * 1e18 / exec;
        // A payment always delivers tokens, whatever the caller accepts. It also keeps the floor inside uint256: a
        // round is only reached by a Mint that pays at least one wei of token at its floor (review 2026-12-05).
        if (tokensOut == 0) revert InvalidAmount();
        if (tokensOut < minTokensOut) revert Slippage(tokensOut, minTokensOut);
        // What α bought is held here; the buyer's tokens beyond it are minted.
        address token_ = token();
        _hold(token_, tokensOut);
        IERC20(token_).safeTransfer(msg.sender, tokensOut);
        _addLiquidity(aside);
    }

    function _verify(address account, uint256 day, uint256 maxTickets, address inviter, bytes calldata signature)
        private
        view
    {
        bytes32 digest = _hashTypedDataV4(keccak256(abi.encode(QUOTA_TYPEHASH, account, day, maxTickets, inviter)));
        address signer = IMintFactoryForStair(factory()).config().signer();
        (address recovered, ECDSA.RecoverError err,) = ECDSA.tryRecover(digest, signature);
        if (err != ECDSA.RecoverError.NoError || recovered != signer || signer == address(0)) revert InvalidSignature();
    }

    /// @dev Charges `tickets` at the round prices, advancing rounds as they fill.
    function _sell(uint256 tickets) private returns (uint256 cost) {
        uint256 perRound = _sp(S_TICKETS_PER_ROUND, 4);
        uint256 step = _sp(S_TICKET_PRICE_STEP_BPS, 2);
        while (tickets != 0) {
            uint256 sold = soldInRound;
            uint256 take = _min(tickets, perRound - sold);
            cost += take * ticketPrice;
            tickets -= take;
            sold += take;
            if (sold == perRound) {
                soldInRound = 0;
                round += 1;
                ticketPrice = ticketPrice * (BPS + step) / BPS;
                tierAtAdvance = floorTier() + 1;
                lastAdvanceTs = uint64(block.timestamp);
                emit RoundAdvanced(round, ticketPrice, tierAtAdvance);
            } else {
                soldInRound = sold;
            }
        }
    }

    /// @dev α: buys with `amount` quote on the pair, tax-free, as far as today's price limit lets it (the
    ///      constant-product closed form, `PikaMintMarket.quoteToLimit`). Skipped when the price already sits at the
    ///      limit or the amount buys nothing: all of it goes to the pool.
    function _buy(uint256 amount) private returns (uint256 bought) {
        if (amount == 0) return 0;
        address token_ = token();
        address quote_ = quote();
        bool is0 = token_ < quote_;
        uint256 room = market.quoteToLimit(token_);
        if (room < amount) amount = room;
        IMintV2Pair p = IMintV2Pair(pair());
        if (amount == 0 || PikaMintV2.quoteBuy(p, quote_, is0, amount) == 0) return 0;
        uint256 before = IERC20(token_).balanceOf(address(this));
        PikaMintV2.buy(p, quote_, is0, address(this), amount);
        bought = IERC20(token_).balanceOf(address(this)) - before;
    }

    /// @dev Pairs the quote held but `aside` (this Mint's pool share left after α, plus earlier rounding dust up to
    ///      `CARRY_CAP`) with reserve tokens at the pair's price and adds it, the LP tokens to 0xdead. `aside` is
    ///      quote somebody sent here: pairing it would spend the reserve on it, or, beyond what the reserve can pair,
    ///      fail every Mint.
    function _addLiquidity(uint256 aside) private {
        address token_ = token();
        address quote_ = quote();
        bool is0 = token_ < quote_;
        uint256 q = IERC20(quote_).balanceOf(address(this)) - aside;
        if (q == 0) return;
        IMintV2Pair p = IMintV2Pair(pair());
        (uint256 t, uint256 qr) = PikaMintV2.reserves(p, is0);
        uint256 need = PikaMintV2.tokensFor(q, t, qr);
        if (need > reserve()) revert ReserveExhausted();
        // Too little to mint any LP token: it waits here as dust for the next Mint.
        if (PikaMintV2.liquidityFor(p, is0, need, q) == 0) return;
        _hold(token_, need);
        ownLiquidity += PikaMintV2.addToDead(p, token_, quote_, need, q);
        // The market's view of the LP supply follows, so that others' liquidity removals are recognised.
        market.sync(token_);
    }

    /// @notice After day 360 (需求 第八节, R28-30): the allowance left is void already (the token mints no more); the
    ///         tokens still held here (sent in from outside, rounding) go to 0xdead and the quote dust (and any quote
    ///         sent here from outside) to the launch's wallet. Anyone may call it, once.
    function finish() external nonReentrant returns (uint256 tokens, uint256 dust) {
        if (address(this) == self || block.timestamp < endTs() || finished) revert InvalidState();
        finished = true;
        IERC20 t = IERC20(token());
        IERC20 q = IERC20(quote());
        tokens = t.balanceOf(address(this));
        if (tokens != 0) t.safeTransfer(DEAD, tokens);
        dust = q.balanceOf(address(this));
        if (dust != 0) q.safeTransfer(treasuryWallet(), dust);
        emit Finished(tokens, dust);
    }

    function _min(uint256 a, uint256 b) private pure returns (uint256) {
        return a < b ? a : b;
    }
}
