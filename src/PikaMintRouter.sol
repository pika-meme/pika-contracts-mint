// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { ReentrancyGuardTransient } from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import { PikaMintMarket } from "./PikaMintMarket.sol";
import { PikaMintToken } from "./PikaMintToken.sol";
import { PikaMintFloor } from "./libraries/PikaMintFloor.sol";
import { PikaMintV2, IMintV2Pair } from "./libraries/PikaMintV2.sol";
import { IPikaMintReclaim } from "./interfaces/IPikaMint.sol";

/// @notice Buy and sell entry for Mint launches' PancakeSwap pairs (design §16): a buy runs up to the day's price
///         limit (涨停) and stops there — the part of the payment the pair could not take at or below the limit is
///         never charged — instead of failing whole as on PancakeSwap's own router.
/// @dev Swaps straight on the launch's pair (`PikaMintMarket.pairOf`). The payer's funds go from the payer to the
///      pair and the output from the pair to the recipient: the router holds nothing and has no owner. Both sides
///      pay the launch's tax and the platform's fee inside the token's transfer, like any other trade: a buyer
///      receives the pair's output less both, a seller's tokens reach the pair less both. Slippage on a partial buy
///      is checked pro rata: the tokens received must be at least `minTokensOut` scaled by the share of `quoteIn`
///      spent, so it bounds the average price whatever the fill.
///      A launch with 盈利税回收 (需求 3.11.4; docs/PIKA_PROFIT_TAX_DESIGN.md): a sale goes to the pair down to where the
///      pair would pay less for the next token than the launch's reclaim pool, and the rest is taken back by that pool
///      at its price; both parts pay the sell tax, the platform's fee and the tax on their profit.
contract PikaMintRouter is ReentrancyGuardTransient {
    using SafeERC20 for IERC20;

    PikaMintMarket public immutable market;

    error Expired();
    error InvalidAmount();
    error InvalidRecipient();
    error PriceAtLimit();
    error Slippage(uint256 out, uint256 minOut);

    event MintPoolBuy(
        address indexed token, address indexed payer, address indexed recipient, uint256 quoteIn, uint256 spent, uint256 tokensOut
    );
    event MintPoolSell(
        address indexed token, address indexed payer, address indexed recipient, uint256 tokensIn, uint256 quoteOut
    );

    /// @notice What a sale would do now: the part for the pair and the part the reclaim pool takes back, the sell tax
    ///         and the platform's fee (in the token), what the tokens cost the seller, the profit they are sold at
    ///         (before its tax), the tax on it, and what the seller receives.
    struct SellQuote {
        uint256 toPair;
        uint256 toReclaim;
        uint256 tax;
        uint256 fee;
        uint256 basis;
        uint256 profit;
        uint256 profitTax;
        uint256 quoteOut;
    }

    constructor(PikaMintMarket market_) {
        market = market_;
    }

    /// @notice What a buy of `quoteIn` would spend now (the rest stays with the payer) — capped by today's limit.
    function buyable(address token, uint256 quoteIn) public view returns (uint256 spend) {
        uint256 room = market.quoteToLimit(token);
        return quoteIn < room ? quoteIn : room;
    }

    /// @notice Buys `token` with up to `quoteIn` USDT. Stops at today's price limit: returns what was `spent` and the
    ///         tokens the recipient received (after the launch's tax and the platform's fee). Reverts when the price
    ///         already sits at the limit.
    function buy(address token, uint256 quoteIn, uint256 minTokensOut, address recipient, uint256 deadline)
        external
        nonReentrant
        returns (uint256 spent, uint256 tokensOut)
    {
        (IMintV2Pair pair, bool tokenIs0, address quote) = _order(token, quoteIn, recipient, deadline);
        spent = buyable(token, quoteIn);
        if (spent == 0) revert PriceAtLimit();
        uint256 before = IERC20(token).balanceOf(recipient);
        IERC20(quote).safeTransferFrom(msg.sender, address(pair), spent);
        PikaMintV2.buyPaid(pair, quote, tokenIs0, recipient);
        tokensOut = IERC20(token).balanceOf(recipient) - before;
        // Pro rata: at least `minTokensOut × spent ÷ quoteIn` (rounded up).
        uint256 minOut = (minTokensOut * spent + quoteIn - 1) / quoteIn;
        if (tokensOut < minOut) revert Slippage(tokensOut, minOut);
        emit MintPoolBuy(token, msg.sender, recipient, quoteIn, spent, tokensOut);
    }

    /// @notice Sells `tokensIn` of `token` for at least `minQuoteOut` USDT (what the pair pays for the tokens that
    ///         reach it after the launch's sell tax and the platform's fee).
    function sell(address token, uint256 tokensIn, uint256 minQuoteOut, address recipient, uint256 deadline)
        external
        nonReentrant
        returns (uint256 quoteOut)
    {
        (IMintV2Pair pair, bool tokenIs0, address quote) = _order(token, tokensIn, recipient, deadline);
        uint256 before = IERC20(quote).balanceOf(recipient);
        address reclaim = market.poolConfig(token).reclaim;
        uint256 toPair = reclaim == address(0) ? tokensIn : _toPair(token, pair, tokenIs0, reclaim, tokensIn);
        if (toPair != 0) {
            IERC20(token).safeTransferFrom(msg.sender, address(pair), toPair);
            PikaMintV2.sellPaid(pair, token, tokenIs0, recipient);
        }
        if (toPair != tokensIn) _redeem(token, reclaim, tokensIn - toPair, recipient);
        quoteOut = IERC20(quote).balanceOf(recipient) - before;
        if (quoteOut < minQuoteOut) revert Slippage(quoteOut, minQuoteOut);
        emit MintPoolSell(token, msg.sender, recipient, tokensIn, quoteOut);
    }

    /// @notice What `account` would get for selling `tokensIn` of `token` through this router now (盈利税回收 launches
    ///         included; for the others the last part is the pair's alone).
    function quoteSell(address token, address account, uint256 tokensIn) external view returns (SellQuote memory s) {
        Floor memory f;
        PikaMintMarket.PoolConfig memory c = market.poolConfig(token);
        f.bps = c.profitTaxBps;
        (address p, bool tokenIs0) = market.pairOf(token);
        s.toPair = tokensIn;
        if (c.reclaim != address(0)) {
            (f.backing, f.circulating) = IPikaMintReclaim(c.reclaim).state();
            s.basis = PikaMintToken(token).basisOf(account, tokensIn);
            s.toPair = _toPair(token, IMintV2Pair(p), tokenIs0, c.reclaim, tokensIn);
            s.toReclaim = tokensIn - s.toPair;
        }
        uint256 basis = tokensIn == 0 ? 0 : Math.mulDiv(s.basis, s.toPair, tokensIn);
        if (s.toPair != 0) _quotePair(token, IMintV2Pair(p), tokenIs0, s, f, basis);
        if (s.toReclaim != 0) _quoteReclaim(token, s, f, s.basis - basis);
        if (c.reclaim == address(0)) s.profit = 0;
    }

    /// @dev A quote's reclaim pool: what it holds, the circulating supply and the profit tax.
    struct Floor {
        uint256 backing;
        uint256 circulating;
        uint256 bps;
    }

    function _quotePair(
        address token,
        IMintV2Pair pair,
        bool tokenIs0,
        SellQuote memory s,
        Floor memory f,
        uint256 basis
    ) private view {
        (uint256 t, uint256 q) = PikaMintV2.reserves(pair, tokenIs0);
        (s.tax, s.fee) = market.levyOn(token, s.toPair, false);
        uint256 rest = s.toPair - s.tax - s.fee;
        uint256 proceeds = PikaMintFloor.proceeds(s.toPair - s.tax, t, q);
        if (proceeds > basis) s.profit = proceeds - basis;
        s.profitTax = PikaMintFloor.profitTax(proceeds, basis, f.bps);
        if (s.profitTax != 0) {
            uint256 skim = PikaMintFloor.amountIn(s.profitTax, t, q);
            (t, q, rest) = (t + skim, q - s.profitTax, rest - skim);
            f.backing += s.profitTax;
        }
        s.quoteOut = PikaMintV2.amountOut(rest, t, q);
    }

    function _quoteReclaim(address token, SellQuote memory s, Floor memory f, uint256 basis) private view {
        (uint256 tax, uint256 fee) = market.levyOn(token, s.toReclaim, false);
        uint256 value = Math.mulDiv(f.backing, s.toReclaim - tax - fee, f.circulating);
        uint256 proceeds = Math.mulDiv(f.backing, s.toReclaim - tax, f.circulating);
        uint256 kept = Math.min(PikaMintFloor.profitTax(proceeds, basis, f.bps), value);
        s.tax += tax;
        s.fee += fee;
        if (proceeds > basis) s.profit += proceeds - basis;
        s.profitTax += kept;
        s.quoteOut += value - kept;
    }

    /// @dev The part of a sale that fetches more on the pair than at the reclaim pool: what reaches the pair after the
    ///      levy brings its price, less its fee, down to the pool's. A part below 0.1% of the sale goes with the
    ///      other: near that price it makes no difference, and a few wei alone would fetch nothing.
    function _toPair(address token, IMintV2Pair pair, bool tokenIs0, address reclaim, uint256 tokensIn)
        private
        view
        returns (uint256)
    {
        (uint256 backing, uint256 circulating) = IPikaMintReclaim(reclaim).state();
        (uint256 t, uint256 q) = PikaMintV2.reserves(pair, tokenIs0);
        uint256 most = PikaMintFloor.tokensAbove(t, q, backing, circulating);
        (uint256 tax, uint256 fee) = market.levyOn(token, tokensIn, false);
        uint256 reach = tokensIn - tax - fee;
        if (reach <= most) return tokensIn;
        uint256 split = Math.mulDiv(tokensIn, most, reach);
        if (split < tokensIn / 1000) return 0;
        return tokensIn - split < tokensIn / 1000 ? tokensIn : split;
    }

    /// @dev Hands `amount` of the caller's tokens to the reclaim pool, which pays `recipient` for them.
    function _redeem(address token, address reclaim, uint256 amount, address recipient) private {
        uint256 basis = PikaMintToken(token).basisOf(msg.sender, amount);
        (uint256 tax, uint256 fee) = market.levyOn(token, amount, false);
        IERC20(token).safeTransferFrom(msg.sender, reclaim, amount);
        uint256 arrived = amount - tax - fee;
        if (arrived != 0) IPikaMintReclaim(reclaim).redeem(msg.sender, arrived, amount - tax, basis, recipient);
    }

    function _order(address token, uint256 amount, address recipient, uint256 deadline)
        private
        view
        returns (IMintV2Pair pair, bool tokenIs0, address quote)
    {
        if (block.timestamp > deadline) revert Expired();
        if (amount == 0) revert InvalidAmount();
        address p;
        (p, tokenIs0) = market.pairOf(token);
        if (recipient == address(0) || recipient == address(this) || recipient == p) revert InvalidRecipient();
        pair = IMintV2Pair(p);
        quote = market.poolConfig(token).quote;
    }
}
