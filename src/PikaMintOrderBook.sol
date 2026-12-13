// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { ReentrancyGuardTransient } from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import { PikaMintMarket } from "./PikaMintMarket.sol";
import { PikaMintToken } from "./PikaMintToken.sol";
import { PikaMintV2, IMintV2Pair } from "./libraries/PikaMintV2.sol";

/// @notice Limit orders for Mint launches (ui-design V3.0.10 R28-19「限价」; docs/PIKA_MINT_LIMIT_LIQUIDITY.md),
///         shared by every launch of one Mint market. A launch's only pool is a PancakeSwap V2 pair, which cannot
///         hold a range order (需求「池子里不能挂区间单」): the order waits here and fills on the pair once its
///         price allows it, by anyone's `fill` (the platform's keeper in practice).
/// @dev The limit is what the owner gets, net of everything: the launch's trade tax, the platform's 0.3% fee, the
///      pair's 0.25% and, for a 盈利税回收 launch, the tax on the sale's profit over what the owner's tokens cost. A buy at `priceE18` receives at least `spent × 1e18 ÷ priceE18` tokens; a sell receives at
///      least `tokens × priceE18 ÷ 1e18` quote. `fill` works out the largest part of the order the pair takes at
///      that price or better (and, for a buy, below the day's 涨停) and checks the result, so no filler can fill an
///      order worse than its limit, only partly or not at all.
///      - A buy order escrows its quote (USDT) here, the only funds this contract holds: each order's remainder,
///        returned to its owner by `cancel` (the owner, any time) or `refund` (anyone, after its expiry).
///      - A sell order escrows nothing: the tokens stay in the owner's wallet (and earn its dividends) until a fill
///        moves them straight to the pair, under the owner's allowance to this contract. An owner who moves them
///        away or lowers the allowance leaves the order unfillable, or fillable in part.
///      Fills are the owner's own trades as far as the pair and the market can tell: a buy's tokens leave the pair
///      to the owner, a sell's tokens reach it from the owner, so the tax, the platform fee and the 涨停 apply as to
///      any trade. It has no owner and cannot be upgraded; nothing but the order's owner, or its expiry, releases
///      escrowed quote, and only to the owner.
contract PikaMintOrderBook is ReentrancyGuardTransient {
    using SafeERC20 for IERC20;

    /// @notice The smallest order, in quote (1 USDT): the keeper watches every open order.
    uint256 public constant MIN_ORDER_QUOTE = 1e18;
    /// @notice The longest expiry an order may set (zero for none).
    uint256 public constant MAX_DURATION = 365 days;
    /// @dev Fills are sized 0.01% short of the exact limit, for the integer rounding of the tax and the pair.
    uint256 private constant SHAVE_BPS = 1;
    /// @dev A sale with a profit tax reaches the pair in two swaps, which together fetch a little less than one.
    uint256 private constant PROFIT_SHAVE_BPS = 50;
    uint256 private constant BPS = 10_000;

    PikaMintMarket public immutable market;

    struct Order {
        address owner;
        /// @notice Zero for none.
        uint64 expiry;
        bool sell;
        bool closed;
        address token;
        /// @notice The limit: quote per whole token, net of every charge, × 1e18.
        uint256 priceE18;
        /// @notice What the order was placed for: quote for a buy, tokens for a sell.
        uint256 amount;
        /// @notice What is still to fill (a buy's remainder is what this contract holds for it).
        uint256 remaining;
    }

    Order[] private orders;
    /// @notice The quote this contract holds for open buy orders, per quote asset.
    mapping(address quote => uint256) public escrowed;

    error NotOpen();
    error InvalidOrder();
    error Unauthorized();
    error Closed();
    error OrderExpired();
    error NotExpired();
    error NothingToFill();
    error LimitMissed(uint256 received, uint256 minimum);

    event MintOrderPlaced(
        uint256 indexed orderId, address indexed owner, address indexed token, bool sell, uint256 amount, uint256 priceE18, uint64 expiry
    );
    /// @notice `amountIn` of the order filled (quote for a buy, tokens for a sell) for `amountOut` delivered to the
    ///         owner (tokens after the levy, or quote).
    event MintOrderFilled(
        uint256 indexed orderId, address indexed owner, address indexed token, address filler, uint256 amountIn, uint256 amountOut, uint256 remaining
    );
    /// @notice `refunded`: the buy order's quote returned to its owner. `expired`: by `refund`, else by its owner.
    event MintOrderClosed(uint256 indexed orderId, address indexed owner, address indexed token, uint256 refunded, bool expired);

    constructor(PikaMintMarket market_) {
        market = market_;
    }

    // -----------------------------------------------------------------------------------------------------------
    // Placing and closing
    // -----------------------------------------------------------------------------------------------------------

    /// @notice A buy order: `quoteAmount` USDT, taken from the caller now, buys `token` at `priceE18` or better.
    function placeBuy(address token, uint256 quoteAmount, uint256 priceE18, uint64 expiry)
        external
        nonReentrant
        returns (uint256 orderId)
    {
        address quote = _check(token, priceE18, expiry);
        if (quoteAmount < MIN_ORDER_QUOTE) revert InvalidOrder();
        uint256 before = IERC20(quote).balanceOf(address(this));
        IERC20(quote).safeTransferFrom(msg.sender, address(this), quoteAmount);
        if (IERC20(quote).balanceOf(address(this)) - before != quoteAmount) revert InvalidOrder();
        escrowed[quote] += quoteAmount;
        orderId = _place(token, false, quoteAmount, priceE18, expiry);
    }

    /// @notice A sell order: `tokenAmount` of the caller's `token` sells at `priceE18` or better. The tokens stay
    ///         with the caller; approve this contract for them.
    function placeSell(address token, uint256 tokenAmount, uint256 priceE18, uint64 expiry)
        external
        nonReentrant
        returns (uint256 orderId)
    {
        _check(token, priceE18, expiry);
        if (tokenAmount == 0 || Math.mulDiv(tokenAmount, priceE18, 1e18) < MIN_ORDER_QUOTE) revert InvalidOrder();
        orderId = _place(token, true, tokenAmount, priceE18, expiry);
    }

    /// @notice The owner closes an order at any time; a buy's remaining quote returns to the owner.
    function cancel(uint256 orderId) external nonReentrant {
        Order storage o = _open(orderId);
        if (msg.sender != o.owner) revert Unauthorized();
        _close(orderId, o, false);
    }

    /// @notice Anyone closes an expired order; a buy's remaining quote returns to its owner.
    function refund(uint256 orderId) external nonReentrant {
        Order storage o = _open(orderId);
        if (o.expiry == 0 || block.timestamp <= o.expiry) revert NotExpired();
        _close(orderId, o, true);
    }

    // -----------------------------------------------------------------------------------------------------------
    // Filling
    // -----------------------------------------------------------------------------------------------------------

    /// @notice Fills as much of an order as the pair takes at its limit or better, `maxAmount` at most (quote for a
    ///         buy, tokens for a sell); reverts when nothing can fill now. Anyone may call it.
    function fill(uint256 orderId, uint256 maxAmount) external nonReentrant returns (uint256 amountIn, uint256 amountOut) {
        Order storage o = _open(orderId);
        if (o.expiry != 0 && block.timestamp > o.expiry) revert OrderExpired();
        amountIn = fillable(orderId);
        if (maxAmount < amountIn) amountIn = maxAmount;
        if (amountIn == 0) revert NothingToFill();
        (address p, bool tokenIs0) = market.pairOf(o.token);
        IMintV2Pair pair = IMintV2Pair(p);
        address quote = market.poolConfig(o.token).quote;
        address owner = o.owner;
        o.remaining -= amountIn;
        uint256 minimum;
        if (o.sell) {
            uint256 before = IERC20(quote).balanceOf(owner);
            IERC20(o.token).safeTransferFrom(owner, p, amountIn);
            PikaMintV2.sellPaid(pair, o.token, tokenIs0, owner);
            amountOut = IERC20(quote).balanceOf(owner) - before;
            minimum = Math.mulDiv(amountIn, o.priceE18, 1e18, Math.Rounding.Ceil);
        } else {
            escrowed[quote] -= amountIn;
            uint256 before = IERC20(o.token).balanceOf(owner);
            PikaMintV2.buy(pair, quote, tokenIs0, owner, amountIn);
            amountOut = IERC20(o.token).balanceOf(owner) - before;
            minimum = Math.mulDiv(amountIn, 1e18, o.priceE18, Math.Rounding.Ceil);
        }
        if (amountOut < minimum) revert LimitMissed(amountOut, minimum);
        if (o.remaining == 0) o.closed = true;
        emit MintOrderFilled(orderId, owner, o.token, msg.sender, amountIn, amountOut, o.remaining);
    }

    /// @notice How much of an order would fill now (quote for a buy, tokens for a sell): zero when its limit is not
    ///         reached, it is closed or expired, or — for a buy — the price sits at the day's 涨停; for a sell, no
    ///         more than the owner's balance and allowance.
    function fillable(uint256 orderId) public view returns (uint256 amount) {
        Order storage o = orders[orderId];
        if (o.closed || (o.expiry != 0 && block.timestamp > o.expiry)) return 0;
        if (market.poolState(o.token) != PikaMintMarket.PoolState.Open) return 0;
        (address p, bool tokenIs0) = market.pairOf(o.token);
        (uint256 t, uint256 q) = PikaMintV2.reserves(IMintV2Pair(p), tokenIs0);
        PikaMintMarket.PoolConfig memory c = market.poolConfig(o.token);
        uint256 rate = uint256(o.sell ? c.sellTaxBps : c.buyTaxBps) + market.PLATFORM_FEE_BPS();
        amount = o.sell ? _sellCap(t, q, rate, _beforeProfitTax(o, c)) : _buyCap(t, q, rate, o.priceE18);
        amount = amount * (BPS - (o.sell && c.profitTaxBps != 0 ? PROFIT_SHAVE_BPS : SHAVE_BPS)) / BPS;
        if (amount > o.remaining) amount = o.remaining;
        if (o.sell) {
            amount = Math.min(amount, IERC20(o.token).balanceOf(o.owner));
            amount = Math.min(amount, IERC20(o.token).allowance(o.owner, address(this)));
        } else {
            amount = Math.min(amount, market.quoteToLimit(o.token));
        }
    }

    /// @dev The price a sell order must fetch before the tax on its profit so that its limit is left after it. With
    ///      g the sale's average price net of the levy and the pair's fee, c its tokens' average cost and r the tax
    ///      rate, the tax is r·(g' − c), where g' — the price the profit is measured on, without the platform's and
    ///      the pair's fees — is at most g × m, m = (1 − sell tax) ÷ ((1 − sell tax − fee) × 0.9975); so the owner
    ///      gets at least g·(1 − r·m) + r·c, which is the limit at g = (limit − r·c) ÷ (1 − r·m).
    function _beforeProfitTax(Order storage o, PikaMintMarket.PoolConfig memory c) private view returns (uint256) {
        uint256 r = c.profitTaxBps;
        if (r == 0) return o.priceE18;
        uint256 balance = IERC20(o.token).balanceOf(o.owner);
        if (balance == 0) return o.priceE18;
        uint256 kept = r * Math.mulDiv(PikaMintToken(o.token).costOf(o.owner), 1e18, balance);
        uint256 limit = o.priceE18 * BPS;
        if (kept >= limit) return o.priceE18;
        uint256 net = BPS - c.sellTaxBps;
        uint256 f = PikaMintV2.FEE_BASE - PikaMintV2.FEE;
        // r·m in 1e18.
        uint256 rm = Math.mulDiv(
            r * 1e18, net * PikaMintV2.FEE_BASE, BPS * (net - market.PLATFORM_FEE_BPS()) * f, Math.Rounding.Ceil
        );
        return Math.max(o.priceE18, Math.mulDiv(limit - kept, 1e18, (1e18 - rm) * BPS, Math.Rounding.Ceil));
    }

    /// @dev The most quote y a buy may spend so that the tokens received after the levy, (1 − r)·out(y), are at
    ///      least y ÷ L: out(y) = f·y·t ÷ (q + f·y) with f = 0.9975, so y ≤ ((1 − r)·f·t·L − q) ÷ f, in whole units.
    function _buyCap(uint256 t, uint256 q, uint256 rate, uint256 priceE18) private pure returns (uint256) {
        uint256 f = PikaMintV2.FEE_BASE - PikaMintV2.FEE;
        // (1 − r)·f·t·L, scaled by FEE_BASE (f's denominator).
        uint256 a = Math.mulDiv(t * (BPS - rate) * f, priceE18, 1e18 * BPS);
        uint256 b = q * PikaMintV2.FEE_BASE;
        return a <= b ? 0 : (a - b) / f;
    }

    /// @dev The most tokens x a sell may send so that the quote received is at least x·L: the pair receives
    ///      x' = (1 − r)·x and pays f·x'·q ÷ (t + f·x'), so x ≤ ((1 − r)·f·q − t·L) ÷ ((1 − r)·f·L).
    function _sellCap(uint256 t, uint256 q, uint256 rate, uint256 priceE18) private pure returns (uint256) {
        uint256 f = PikaMintV2.FEE_BASE - PikaMintV2.FEE;
        // Both sides scaled by FEE_BASE·BPS.
        uint256 a = q * (BPS - rate) * f;
        uint256 b = Math.mulDiv(t * PikaMintV2.FEE_BASE * BPS, priceE18, 1e18);
        if (a <= b) return 0;
        return Math.mulDiv(a - b, 1e18, (BPS - rate) * f * priceE18);
    }

    // -----------------------------------------------------------------------------------------------------------
    // Views
    // -----------------------------------------------------------------------------------------------------------

    function orderCount() external view returns (uint256) {
        return orders.length;
    }

    function order(uint256 orderId) external view returns (Order memory) {
        return orders[orderId];
    }

    // -----------------------------------------------------------------------------------------------------------
    // Internals
    // -----------------------------------------------------------------------------------------------------------

    function _check(address token, uint256 priceE18, uint64 expiry) private view returns (address quote) {
        if (market.poolState(token) != PikaMintMarket.PoolState.Open) revert NotOpen();
        if (priceE18 == 0 || priceE18 > type(uint128).max) revert InvalidOrder();
        if (expiry != 0 && (expiry <= block.timestamp || expiry > block.timestamp + MAX_DURATION)) {
            revert InvalidOrder();
        }
        quote = market.poolConfig(token).quote;
    }

    function _place(address token, bool sell, uint256 amount, uint256 priceE18, uint64 expiry)
        private
        returns (uint256 orderId)
    {
        orderId = orders.length;
        orders.push(
            Order({
                owner: msg.sender,
                expiry: expiry,
                sell: sell,
                closed: false,
                token: token,
                priceE18: priceE18,
                amount: amount,
                remaining: amount
            })
        );
        emit MintOrderPlaced(orderId, msg.sender, token, sell, amount, priceE18, expiry);
    }

    function _open(uint256 orderId) private view returns (Order storage o) {
        if (orderId >= orders.length) revert InvalidOrder();
        o = orders[orderId];
        if (o.closed) revert Closed();
    }

    function _close(uint256 orderId, Order storage o, bool expired) private {
        o.closed = true;
        uint256 refunded;
        if (!o.sell) {
            refunded = o.remaining;
            o.remaining = 0;
            if (refunded != 0) {
                address quote = market.poolConfig(o.token).quote;
                escrowed[quote] -= refunded;
                IERC20(quote).safeTransfer(o.owner, refunded);
            }
        }
        emit MintOrderClosed(orderId, o.owner, o.token, refunded, expired);
    }
}
