// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { ReentrancyGuardTransient } from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import { PikaMintMarket } from "./PikaMintMarket.sol";
import { PikaMintV2, IMintV2Pair } from "./libraries/PikaMintV2.sol";

/// @dev The LP side of a PancakeSwap V2 pair.
interface IMintV2LpPair is IMintV2Pair {
    function transferFrom(address from, address to, uint256 value) external returns (bool);
    function burn(address to) external returns (uint256 amount0, uint256 amount1);
}

/// @notice Adds and removes liquidity on Mint launches' PancakeSwap V2 pairs without the sale charge (ui-design
///         V3.0.10 R28-19「添加流动性」; docs/PIKA_MINT_LIMIT_LIQUIDITY.md). The Mint market charges every token
///         transfer into a pair as a sale (it cannot tell a sale from an add), except this contract's: it sends the
///         token side of a balanced add and mints the LP in the same call, so nothing it sends can be swapped.
/// @dev A V2 pair's liquidity spans the whole price range (0 ～ ∞): the 登阶门票 rule「开池后 360 天内只能添加全区间
///      流动性」holds by construction, for plain Mint launches too. The amounts are fitted to the pair's reserves as
///      PancakeSwap's router fits them, the token side rounded down and the quote side up, so the token side never
///      exceeds what the quote side pairs with: nothing is left in the pair for a swap to take. The LP goes to the
///      recipient (not to 0xdead as the launch's own liquidity does) and is the recipient's to remove.
///      Removal is tax-free anyway (the market sees the LP burn); `removeLiquidity` first brings the market's record
///      of the pair's LP supply up to date, which a removal right after another account's add would otherwise lack.
///      It holds nothing between calls and has no owner.
contract PikaMintLiquidity is ReentrancyGuardTransient {
    using SafeERC20 for IERC20;

    PikaMintMarket public immutable market;

    error Expired();
    error NotOpen();
    /// @notice 盈利税回收: an untaxed add would take the pair's quote out past the profit tax (需求 3.11.4 第五节).
    error Unavailable();
    error InvalidAmount();
    error InvalidRecipient();
    error Slippage();

    event MintLiquidityAdded(
        address indexed token, address indexed provider, address indexed recipient, uint256 tokenAmount, uint256 quoteAmount, uint256 liquidity
    );
    event MintLiquidityRemoved(
        address indexed token, address indexed provider, address indexed recipient, uint256 liquidity, uint256 tokenAmount, uint256 quoteAmount
    );

    constructor(PikaMintMarket market_) {
        market = market_;
    }

    /// @notice The amounts an add of up to (`tokenDesired`, `quoteDesired`) would use now, and the LP it would mint.
    function quoteAdd(address token, uint256 tokenDesired, uint256 quoteDesired)
        public
        view
        returns (uint256 tokenAmount, uint256 quoteAmount, uint256 lp)
    {
        (IMintV2LpPair pair, bool tokenIs0,) = _pool(token);
        (uint256 t, uint256 q) = PikaMintV2.reserves(pair, tokenIs0);
        if (t == 0 || q == 0) return (0, 0, 0);
        uint256 quoteFor = Math.mulDiv(tokenDesired, q, t, Math.Rounding.Ceil);
        if (quoteFor <= quoteDesired) {
            (tokenAmount, quoteAmount) = (tokenDesired, quoteFor);
        } else {
            (tokenAmount, quoteAmount) = (Math.mulDiv(quoteDesired, t, q), quoteDesired);
        }
        lp = PikaMintV2.liquidityFor(pair, tokenIs0, tokenAmount, quoteAmount);
    }

    /// @notice Adds up to `tokenDesired` tokens and `quoteDesired` quote (USDT) to `token`'s pair at its current
    ///         price, from the caller (who approves this contract for both), the LP to `recipient`. Only what the
    ///         pair takes is pulled.
    function addLiquidity(
        address token,
        uint256 tokenDesired,
        uint256 quoteDesired,
        uint256 tokenMin,
        uint256 quoteMin,
        address recipient,
        uint256 deadline
    ) external nonReentrant returns (uint256 tokenAmount, uint256 quoteAmount, uint256 lp) {
        if (block.timestamp > deadline) revert Expired();
        if (market.poolConfig(token).reclaim != address(0)) revert Unavailable();
        (IMintV2LpPair pair,, address quote) = _pool(token);
        if (recipient == address(0) || recipient == address(this) || recipient == address(pair)) {
            revert InvalidRecipient();
        }
        (tokenAmount, quoteAmount,) = quoteAdd(token, tokenDesired, quoteDesired);
        if (tokenAmount == 0 || quoteAmount == 0) revert InvalidAmount();
        if (tokenAmount < tokenMin || quoteAmount < quoteMin) revert Slippage();
        lp = _add(token, pair, quote, tokenAmount, quoteAmount, recipient);
        emit MintLiquidityAdded(token, msg.sender, recipient, tokenAmount, quoteAmount, lp);
    }

    /// @notice Removes `lp` of the caller's LP tokens of `token`'s pair (approved to this contract), both sides to
    ///         `recipient`.
    function removeLiquidity(
        address token,
        uint256 lp,
        uint256 tokenMin,
        uint256 quoteMin,
        address recipient,
        uint256 deadline
    ) external nonReentrant returns (uint256 tokenAmount, uint256 quoteAmount) {
        if (block.timestamp > deadline) revert Expired();
        (IMintV2LpPair pair,, address quote) = _pool(token);
        if (lp == 0) revert InvalidAmount();
        if (recipient == address(0) || recipient == address(this) || recipient == address(pair)) {
            revert InvalidRecipient();
        }
        market.sync(token);
        uint256 tokenBefore = IERC20(token).balanceOf(recipient);
        uint256 quoteBefore = IERC20(quote).balanceOf(recipient);
        if (!pair.transferFrom(msg.sender, address(pair), lp)) revert InvalidAmount();
        pair.burn(recipient);
        tokenAmount = IERC20(token).balanceOf(recipient) - tokenBefore;
        quoteAmount = IERC20(quote).balanceOf(recipient) - quoteBefore;
        if (tokenAmount < tokenMin || quoteAmount < quoteMin) revert Slippage();
        emit MintLiquidityRemoved(token, msg.sender, recipient, lp, tokenAmount, quoteAmount);
    }

    /// @dev The token side passes through here (a wallet-to-wallet move, uncharged) so that it reaches the pair
    ///      from this contract, which the market recognises; the quote goes straight to the pair.
    function _add(address token, IMintV2LpPair pair, address quote, uint256 tokenAmount, uint256 quoteAmount, address to)
        private
        returns (uint256 lp)
    {
        uint256 before = IERC20(token).balanceOf(address(this));
        IERC20(token).safeTransferFrom(msg.sender, address(this), tokenAmount);
        if (IERC20(token).balanceOf(address(this)) - before != tokenAmount) revert InvalidAmount();
        IERC20(token).safeTransfer(address(pair), tokenAmount);
        IERC20(quote).safeTransferFrom(msg.sender, address(pair), quoteAmount);
        lp = pair.mint(to);
        market.sync(token);
    }

    function _pool(address token) private view returns (IMintV2LpPair pair, bool tokenIs0, address quote) {
        if (market.poolState(token) != PikaMintMarket.PoolState.Open) revert NotOpen();
        address p;
        (p, tokenIs0) = market.pairOf(token);
        pair = IMintV2LpPair(p);
        quote = market.poolConfig(token).quote;
    }
}
