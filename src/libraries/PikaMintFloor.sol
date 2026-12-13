// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import { PikaMintV2 } from "./PikaMintV2.sol";

/// @notice 盈利税回收 arithmetic (需求 3.11.4; docs/PIKA_PROFIT_TAX_DESIGN.md), shared by the Mint market, the reclaim
///         pool, the router and the order book.
library PikaMintFloor {
    uint256 private constant BPS = 10_000;
    uint256 private constant F = PikaMintV2.FEE_BASE - PikaMintV2.FEE;

    /// @dev 成交 USDT less the sell tax, what a sale's profit is measured on: the constant product's output for
    ///      `taxable` tokens (the sale less its sell tax), neither the platform's fee nor the pair's taken off.
    function proceeds(uint256 taxable, uint256 tokenReserve, uint256 quoteReserve) internal pure returns (uint256) {
        return taxable == 0 ? 0 : Math.mulDiv(quoteReserve, taxable, tokenReserve + taxable);
    }

    /// @dev The tax on a sale's profit: nothing at or below what the tokens cost.
    function profitTax(uint256 proceeds_, uint256 basis, uint256 bps) internal pure returns (uint256) {
        return proceeds_ <= basis ? 0 : Math.mulDiv(proceeds_ - basis, bps, BPS);
    }

    /// @dev The input the pair needs to give `amountOut`, its 0.25% included, rounded up as PancakeSwap's library does.
    function amountIn(uint256 amountOut, uint256 reserveIn, uint256 reserveOut) internal pure returns (uint256) {
        return Math.mulDiv(reserveIn * PikaMintV2.FEE_BASE, amountOut, (reserveOut - amountOut) * F) + 1;
    }

    /// @dev The tokens a sale may put into the pair before the next one would fetch less there, the pair's fee
    ///      included, than `backing ÷ circulating` from the reclaim pool: with f = 0.9975, the z at which
    ///      f·Q·T ÷ ((T + f·z)(T + z)) = backing ÷ circulating, rounded down; everything when the pool is empty.
    function tokensAbove(uint256 tokenReserve, uint256 quoteReserve, uint256 backing, uint256 circulating)
        internal
        pure
        returns (uint256)
    {
        if (backing == 0 || circulating == 0) return type(uint256).max;
        // f·Q ÷ price, in tokens: the pair's tokens at which its price, less its fee, would be the pool's.
        uint256 even = Math.mulDiv(quoteReserve * F, circulating, backing) / PikaMintV2.FEE_BASE;
        if (even <= tokenReserve) return 0;
        // f·z² + (1 + f)·T·z − T·(even − T) = 0, scaled by the fee base. Far past any supply, the pair takes all.
        if (even > type(uint112).max) return type(uint256).max;
        uint256 b = (PikaMintV2.FEE_BASE + F) * tokenReserve;
        uint256 root = Math.sqrt(b * b + 4 * F * PikaMintV2.FEE_BASE * tokenReserve * (even - tokenReserve));
        return root <= b ? 0 : (root - b) / (2 * F);
    }
}
