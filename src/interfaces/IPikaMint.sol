// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @notice What a Mint token asks the Mint market on every transfer to or from its PancakeSwap pair (see
///         `PikaMintMarket`).
interface IPikaMintMarket {
    /// @notice The caller (the token) is about to move `amount` between `from` and `to`, one of which is its pair.
    ///         Reverts when the move is not allowed (an unpaid swap out of the pair, a buy above the day's price
    ///         limit, anything before the opening but the opening liquidity). Returns what the token must send to
    ///         the launch's tax splitter out of `amount`: the launch's tax and the platform's fee.
    function onPairTransfer(address from, address to, uint256 amount) external returns (uint256 tax, uint256 fee);

    /// @notice The same for a launch with 盈利税回收, and for its tokens sent to its reclaim pool. `basis`: what the
    ///         tokens cost `from` (a sale's). The token sends `tax + fee` to the tax splitter, swaps `skim` tokens on
    ///         the pair for `skimQuote` to the reclaim pool, and books `paid` as what the recipient of a buy paid.
    function onFloorTransfer(address from, address to, uint256 amount, uint256 basis)
        external
        returns (FloorMove memory);
}

/// @notice What the Mint market makes of one transfer of a 盈利税回收 launch's token.
struct FloorMove {
    uint256 tax;
    uint256 fee;
    /// @notice A buy: the quote paid for it (zero for a liquidity removal).
    uint256 paid;
    /// @notice A sale with a profit: the tokens to swap for the profit tax, and the quote they must give.
    uint256 skim;
    uint256 skimQuote;
}

/// @notice A 盈利税回收 launch's reclaim pool, as the token, the market's other contracts and the router use it.
interface IPikaMintReclaim {
    function support() external returns (uint256 spent, uint256 burned);
    function redeem(address account, uint256 amount, uint256 taxable, uint256 basis, address to)
        external
        returns (uint256 paid, uint256 profitTax);
    function state() external view returns (uint256 backing, uint256 circulating);
}

/// @notice The dividend book a Mint token reports balances to (same interface as Pika's `IPikaHolderBook`).
interface IPikaMintHolderBook {
    function setShares(address from, uint256 fromBalance, address to, uint256 toBalance) external;
}
