// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @notice What a Mint token asks the Mint market on every transfer to or from its PancakeSwap pair (see
///         `PikaMintMarket`). Kept free of other types so the token builds under OpenFour's compiler settings.
interface IPikaMintMarket {
    /// @notice The caller (the token) is about to move `amount` between `from` and `to`, one of which is its pair.
    ///         Reverts when the move is not allowed (an unpaid swap out of the pair, a buy above the day's price
    ///         limit, anything before the opening but the opening liquidity). Returns what the token must send to
    ///         the launch's tax splitter out of `amount`: the launch's tax and the platform's fee.
    function onPairTransfer(address from, address to, uint256 amount) external returns (uint256 tax, uint256 fee);
}

/// @notice The dividend book a Mint token reports balances to (same interface as Pika's `IPikaHolderBook`).
interface IPikaMintHolderBook {
    function setShares(address from, uint256 fromBalance, address to, uint256 toBalance) external;
}
