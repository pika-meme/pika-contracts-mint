// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

/// @notice What the Mint contracts use of a PancakeSwap V2 pair.
interface IMintV2Pair {
    function token0() external view returns (address);
    function getReserves() external view returns (uint112 reserve0, uint112 reserve1, uint32 blockTimestampLast);
    function totalSupply() external view returns (uint256);
    function price0CumulativeLast() external view returns (uint256);
    function price1CumulativeLast() external view returns (uint256);
    function mint(address to) external returns (uint256 liquidity);
    function swap(uint256 amount0Out, uint256 amount1Out, address to, bytes calldata data) external;
}

interface IMintV2Factory {
    function getPair(address a, address b) external view returns (address);
    function createPair(address a, address b) external returns (address);
}

/// @notice Constant-product arithmetic and direct pair calls for a Mint launch's PancakeSwap V2 pair (the launch's
///         token against its quote, USDT). PancakeSwap V2 charges 0.25% on a swap's input.
library PikaMintV2 {
    using SafeERC20 for IERC20;

    address internal constant DEAD = 0x000000000000000000000000000000000000dEaD;
    uint256 internal constant FEE_BASE = 10_000;
    /// @dev The input kept by the pair as its fee, out of `FEE_BASE`.
    uint256 internal constant FEE = 25;
    uint256 private constant Q112 = 1 << 112;

    /// @dev The pair's reserves as (token, quote).
    function reserves(IMintV2Pair pair, bool tokenIs0) internal view returns (uint256 tokenReserve, uint256 quoteReserve) {
        (uint112 r0, uint112 r1,) = pair.getReserves();
        (tokenReserve, quoteReserve) = tokenIs0 ? (uint256(r0), uint256(r1)) : (uint256(r1), uint256(r0));
    }

    /// @dev Quote per whole token, scaled by 1e18 (both have 18 decimals).
    function priceE18(uint256 tokenAmount, uint256 quoteAmount) internal pure returns (uint256) {
        return tokenAmount == 0 ? 0 : Math.mulDiv(quoteAmount, 1e18, tokenAmount);
    }

    /// @dev What the pair gives for `amountIn` (PancakeSwap's formula, 0.25% fee, rounded down).
    function amountOut(uint256 amountIn, uint256 reserveIn, uint256 reserveOut) internal pure returns (uint256) {
        uint256 net = amountIn * (FEE_BASE - FEE);
        return Math.mulDiv(net, reserveOut, reserveIn * FEE_BASE + net);
    }

    /// @dev Whether the pair's own constant-product check would already pass when `tokenOut` leaves, with the
    ///      balances it holds now (`tokenBalance` before `tokenOut` leaves): what PancakePair.swap requires at its
    ///      end, fee included. A balance beyond its reserve counts as input, as the pair counts it.
    function paid(uint256 tokenBalance, uint256 quoteBalance, uint256 tokenReserve, uint256 quoteReserve, uint256 tokenOut)
        internal
        pure
        returns (bool)
    {
        if (quoteBalance <= quoteReserve || tokenBalance < tokenReserve || tokenOut >= tokenReserve) return false;
        uint256 adjustedToken = (tokenBalance - tokenOut) * FEE_BASE - (tokenBalance - tokenReserve) * FEE;
        uint256 adjustedQuote = quoteBalance * FEE_BASE - (quoteBalance - quoteReserve) * FEE;
        // adjustedToken × adjustedQuote ≥ tokenReserve × quoteReserve × FEE_BASE², through a 512-bit product: the
        // right side divided by tokenReserve is a whole number, so flooring the left side's quotient loses nothing.
        return Math.mulDiv(adjustedToken, adjustedQuote, tokenReserve) >= quoteReserve * FEE_BASE * FEE_BASE;
    }

    /// @dev The most quote a buy may put into the pair, counting `quoteBalance − quoteReserve` already there, so that
    ///      the price after it — (quote balance) ÷ (token balance left), as the Mint market checks it — is at most
    ///      `limitE18`. The constant-product closed form (需求 3.11.1「α 买入的恒定乘积闭式解」): with f = 0.9975 and
    ///      y the whole input, the price after is (r + y)(r + f·y) ÷ (t·r); solved for y and then walked down to
    ///      what the integer arithmetic actually gives. Zero when the price is already at or above the limit.
    function quoteToPrice(uint256 tokenBalance, uint256 quoteBalance, uint256 tokenReserve, uint256 quoteReserve, uint256 limitE18)
        internal
        pure
        returns (uint256 more)
    {
        if (tokenReserve == 0 || quoteReserve == 0 || tokenBalance < tokenReserve || quoteBalance < quoteReserve) return 0;
        uint256 already = quoteBalance - quoteReserve;
        uint256 y = _closedForm(tokenReserve, quoteReserve, limitE18);
        // Walk down until the market's own arithmetic agrees (a few wei of rounding at most).
        for (uint256 i; i < 64 && y > already; ++i) {
            if (_fits(y, tokenBalance, tokenReserve, quoteReserve, limitE18)) return y - already;
            uint256 step = y / 1e12 + 1;
            y = y > step ? y - step : 0;
        }
        return 0;
    }

    /// @dev The whole input y at which (r + y)(r + f·y) = L·t·r, f = 0.9975: the positive root of
    ///      f·y² + (1 + f)·r·y − r·(L·t − r) = 0, rounded down. Zero when the price is at or above L already.
    function _closedForm(uint256 tokenReserve, uint256 quoteReserve, uint256 limitE18) private pure returns (uint256) {
        uint256 target = Math.mulDiv(limitE18, tokenReserve, 1e18);
        if (target <= quoteReserve) return 0;
        uint256 c = quoteReserve * (target - quoteReserve);
        uint256 b = (2 * FEE_BASE - FEE) * quoteReserve;
        uint256 root = Math.sqrt(b * b + 4 * (FEE_BASE - FEE) * FEE_BASE * c);
        return root <= b ? 0 : (root - b) / (2 * (FEE_BASE - FEE));
    }

    /// @dev Whether a whole input of `y` leaves the price — as the Mint market computes it — at or below the limit.
    function _fits(uint256 y, uint256 tokenBalance, uint256 tokenReserve, uint256 quoteReserve, uint256 limitE18)
        private
        pure
        returns (bool)
    {
        uint256 out = amountOut(y, quoteReserve, tokenReserve);
        return out < tokenBalance && Math.mulDiv(quoteReserve + y, 1e18, tokenBalance - out) <= limitE18;
    }

    /// @dev The pair's cumulative price of the token in quote (UQ112x112 × seconds, wrapping), brought up to now.
    function cumulativePrice(IMintV2Pair pair, bool tokenIs0) internal view returns (uint256 cumulative) {
        (uint112 r0, uint112 r1, uint32 last) = pair.getReserves();
        cumulative = tokenIs0 ? pair.price0CumulativeLast() : pair.price1CumulativeLast();
        unchecked {
            // As the pair does: 32-bit timestamps, and the accumulator is meant to wrap.
            // forge-lint: disable-next-line(unsafe-typecast)
            uint32 elapsed = uint32(block.timestamp) - last;
            if (elapsed != 0 && r0 != 0 && r1 != 0) {
                (uint256 t, uint256 q) = tokenIs0 ? (uint256(r0), uint256(r1)) : (uint256(r1), uint256(r0));
                cumulative += (q * Q112 / t) * elapsed;
            }
        }
    }

    /// @dev A cumulative-price difference over `span` seconds as quote per whole token, scaled by 1e18.
    function averagePriceE18(uint256 cumulativeDelta, uint256 span) internal pure returns (uint256) {
        return Math.mulDiv(cumulativeDelta / span, 1e18, Q112);
    }

    /// @dev The tokens the pair would give for `quoteIn` more, counting the quote already in it unswapped.
    function quoteBuy(IMintV2Pair pair, address quote, bool tokenIs0, uint256 quoteIn) internal view returns (uint256) {
        (uint256 t, uint256 q) = reserves(pair, tokenIs0);
        return amountOut(IERC20(quote).balanceOf(address(pair)) + quoteIn - q, q, t);
    }

    /// @dev Pays `quoteIn` from this contract into the pair and takes what it gives to `to`. Whatever quote already
    ///      sat in the pair beyond its reserve is swapped with it. Returns the tokens the pair sent (before the
    ///      token's own levy, if the recipient pays one).
    function buy(IMintV2Pair pair, address quote, bool tokenIs0, address to, uint256 quoteIn) internal returns (uint256 out) {
        IERC20(quote).safeTransfer(address(pair), quoteIn);
        out = _swapQuoteIn(pair, quote, tokenIs0, to);
    }

    /// @dev The same when the quote was already sent to the pair (by a payer, straight from its wallet).
    function buyPaid(IMintV2Pair pair, address quote, bool tokenIs0, address to) internal returns (uint256 out) {
        out = _swapQuoteIn(pair, quote, tokenIs0, to);
    }

    function _swapQuoteIn(IMintV2Pair pair, address quote, bool tokenIs0, address to) private returns (uint256 out) {
        (uint256 t, uint256 q) = reserves(pair, tokenIs0);
        out = amountOut(IERC20(quote).balanceOf(address(pair)) - q, q, t);
        pair.swap(tokenIs0 ? out : 0, tokenIs0 ? 0 : out, to, "");
    }

    /// @dev Swaps the tokens already sent to the pair (what it holds beyond its reserve) for quote to `to`.
    function sellPaid(IMintV2Pair pair, address token, bool tokenIs0, address to) internal returns (uint256 out) {
        (uint256 t, uint256 q) = reserves(pair, tokenIs0);
        out = amountOut(IERC20(token).balanceOf(address(pair)) - t, t, q);
        pair.swap(tokenIs0 ? 0 : out, tokenIs0 ? out : 0, to, "");
    }

    /// @dev The tokens that pair with `quoteAmount` at the pair's reserves, rounded up.
    function tokensFor(uint256 quoteAmount, uint256 tokenReserve, uint256 quoteReserve) internal pure returns (uint256) {
        return Math.mulDiv(quoteAmount, tokenReserve, quoteReserve, Math.Rounding.Ceil);
    }

    /// @dev The LP tokens the pair would mint for these amounts on top of what it holds (zero for an empty pair:
    ///      its first mint is the opening's).
    function liquidityFor(IMintV2Pair pair, bool tokenIs0, uint256 tokenAmount, uint256 quoteAmount)
        internal
        view
        returns (uint256)
    {
        uint256 supply = pair.totalSupply();
        (uint256 t, uint256 q) = reserves(pair, tokenIs0);
        if (supply == 0 || t == 0 || q == 0) return 0;
        return Math.min(Math.mulDiv(tokenAmount, supply, t), Math.mulDiv(quoteAmount, supply, q));
    }

    /// @dev Adds liquidity from this contract's balances, the LP tokens to 0xdead (需求「LP 打入黑洞」).
    function addToDead(IMintV2Pair pair, address token, address quote, uint256 tokenAmount, uint256 quoteAmount)
        internal
        returns (uint256 liquidity)
    {
        IERC20(token).safeTransfer(address(pair), tokenAmount);
        IERC20(quote).safeTransfer(address(pair), quoteAmount);
        liquidity = pair.mint(DEAD);
    }

    /// @dev The quote that `liquidity` LP tokens of the pair would hold if the pair's price were `priceE18_`
    ///      (their share of the pair's constant product, at that price).
    function quoteAt(IMintV2Pair pair, bool tokenIs0, uint256 liquidity, uint256 priceE18_) internal view returns (uint256) {
        uint256 supply = pair.totalSupply();
        if (supply == 0 || liquidity == 0) return 0;
        (uint256 t, uint256 q) = reserves(pair, tokenIs0);
        // sqrt(t × q × price): the quote side of the whole pair at that price.
        uint256 whole = Math.sqrt(Math.mulDiv(t, priceE18_, 1e18) * q);
        return Math.mulDiv(whole, Math.min(liquidity, supply), supply);
    }
}
