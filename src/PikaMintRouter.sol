// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { ReentrancyGuardTransient } from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import { PikaMintMarket } from "./PikaMintMarket.sol";
import { PikaMintV2, IMintV2Pair } from "./libraries/PikaMintV2.sol";

/// @notice Buy and sell entry for Mint launches' PancakeSwap pairs (design §16): a buy runs up to the day's price
///         limit (涨停) and stops there — the part of the payment the pair could not take at or below the limit is
///         never charged — instead of failing whole as on PancakeSwap's own router.
/// @dev Swaps straight on the launch's pair (`PikaMintMarket.pairOf`). The payer's funds go from the payer to the
///      pair and the output from the pair to the recipient: the router holds nothing and has no owner. Both sides
///      pay the launch's tax and the platform's fee inside the token's transfer, like any other trade: a buyer
///      receives the pair's output less both, a seller's tokens reach the pair less both. Slippage on a partial buy
///      is checked pro rata: the tokens received must be at least `minTokensOut` scaled by the share of `quoteIn`
///      spent, so it bounds the average price whatever the fill.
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
        IERC20(token).safeTransferFrom(msg.sender, address(pair), tokensIn);
        PikaMintV2.sellPaid(pair, token, tokenIs0, recipient);
        quoteOut = IERC20(quote).balanceOf(recipient) - before;
        if (quoteOut < minQuoteOut) revert Slippage(quoteOut, minQuoteOut);
        emit MintPoolSell(token, msg.sender, recipient, tokensIn, quoteOut);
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
