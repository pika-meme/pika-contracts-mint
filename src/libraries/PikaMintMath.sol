// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";

/// @notice Fee and power arithmetic shared by the Mint market and the Mint contracts.
library PikaMintMath {
    uint256 internal constant BPS = 10_000;

    /// @dev The fee inside a gross amount: `floor(gross × bps / 10000)`.
    function feeAt(uint256 gross, uint256 bps) internal pure returns (uint256) {
        return Math.mulDiv(gross, bps, BPS);
    }

    /// @dev The fee on top of a net amount, so that the gross carries the rate: `ceil(net × 10000 / (10000 − bps)) − net`.
    function feeOnNet(uint256 net, uint256 bps) internal pure returns (uint256) {
        return Math.mulDiv(net, BPS, BPS - bps, Math.Rounding.Ceil) - net;
    }

    /// @dev `baseE18 ^ n` in 1e18 fixed point (exponentiation by squaring; each step rounds down).
    function powE18(uint256 baseE18, uint256 n) internal pure returns (uint256 z) {
        z = 1e18;
        uint256 x = baseE18;
        while (n != 0) {
            if (n & 1 == 1) z = Math.mulDiv(z, x, 1e18);
            n >>= 1;
            if (n != 0) x = Math.mulDiv(x, x, 1e18);
        }
    }
}
