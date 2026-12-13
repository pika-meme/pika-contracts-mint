// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { ReentrancyGuardTransient } from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import { PikaMintToken } from "./PikaMintToken.sol";
import { PikaMintV2, IMintV2Pair } from "./libraries/PikaMintV2.sol";
import { PikaMintFloor } from "./libraries/PikaMintFloor.sol";
import { PikaMintArgs as Args } from "./libraries/PikaMintArgs.sol";
import { IPikaMintReclaim } from "./interfaces/IPikaMint.sol";

/// @notice 回收池 of one 盈利税回收 launch (需求 3.11.4; docs/PIKA_PROFIT_TAX_DESIGN.md): holds the profit tax of the
///         launch's sales, and what its opening injected, in quote (USDT); takes tokens back at 回收价 — this USDT ÷ the
///         circulating supply (the total less 0xdead's and this contract's) — and burns them.
/// @dev One clone per launch, created by the factory at the opening. No owner, no withdrawal, nothing to set: quote
///      leaves in two ways only, and each pays at most 回收价 for every token it burns, checked here whatever the
///      caller says. So 回收价 never falls, and every token outside could always be taken back at it.
///      - `support` (anyone; the token itself before each sale; the platform's keeper): once the pair's price is
///        below 回收价, buys on the pair up to the point where the next token would cost more than 回收价, the pair's
///        0.25% included, and burns what it bought (并轨承接).
///      - `redeem` (the Mint router only, which has charged the sell tax and the platform's fee): pays a seller
///        回收价 for the part of a sale the pair would pay less for, less the tax on its profit, which stays here.
///      Tokens somebody sends here count as out of circulation at once and are burned with the next of either.
contract PikaMintReclaim is ReentrancyGuardTransient, IPikaMintReclaim {
    using SafeERC20 for IERC20;

    /// @notice `support` waits until it has at least this much to buy (1 USDT).
    uint256 public constant MIN_SUPPORT = 1e18;
    address private constant DEAD = 0x000000000000000000000000000000000000dEaD;

    /// @dev This contract's own argument, after the common head.
    uint256 private constant A_PAIR = Args.TAIL;

    /// @notice The Mint router, the only caller of `redeem`.
    address public immutable router;

    error Unauthorized();
    error InvalidAmount();
    /// @notice A purchase that would have paid more than 回收价.
    error AbovePrice();

    event Supported(address indexed caller, uint256 spent, uint256 burned);
    /// @notice `account` had `amount` tokens taken back for `paid`, after `profitTax` was kept; `basis`: their cost.
    event Redeemed(address indexed account, address indexed to, uint256 amount, uint256 paid, uint256 profitTax, uint256 basis);

    constructor(address router_) {
        if (router_ == address(0)) revert Unauthorized();
        router = router_;
    }

    function token() public view returns (address) {
        return Args.token();
    }

    function quote() public view returns (address) {
        return Args.quote();
    }

    function pair() public view returns (address) {
        return Args.addressAt(A_PAIR);
    }

    function profitTaxBps() public view returns (uint256) {
        return Args.param(Args.P_PROFIT_TAX_BPS, 2);
    }

    /// @notice The quote held and the circulating supply: 回收价 is the first over the second.
    function state() public view returns (uint256 backing, uint256 circulating) {
        IERC20 t = IERC20(token());
        backing = IERC20(quote()).balanceOf(address(this));
        circulating = t.totalSupply() - t.balanceOf(DEAD) - t.balanceOf(address(this));
    }

    /// @notice 回收价 in quote per whole token × 1e18 (zero while the pool is empty).
    function priceE18() public view returns (uint256) {
        (uint256 backing, uint256 circulating) = state();
        return PikaMintV2.priceE18(circulating, backing);
    }

    /// @notice What `support` would spend now; zero while the pair's price is at 回收价 or above, or for too little.
    function supportable() public view returns (uint256 spend) {
        (uint256 backing, uint256 circulating) = state();
        if (backing == 0 || circulating == 0) return 0;
        // The pair's price after the purchase is at most 回收价 less the pair's fee, so its last token costs 回收价.
        uint256 limit = Math.mulDiv(backing, 1e18 * (PikaMintV2.FEE_BASE - PikaMintV2.FEE), circulating * PikaMintV2.FEE_BASE);
        (IERC20 t, IERC20 q, address p) = (IERC20(token()), IERC20(quote()), pair());
        (uint256 tokens, uint256 quotes) = PikaMintV2.reserves(IMintV2Pair(p), address(t) < address(q));
        spend = Math.min(PikaMintV2.quoteToPrice(t.balanceOf(p), q.balanceOf(p), tokens, quotes, limit), backing);
        if (spend < MIN_SUPPORT) spend = 0;
    }

    /// @notice 并轨承接 on the pair: buys what is offered there below 回收价 and burns it. Does nothing when there is
    ///         nothing to buy. Anyone may call it.
    function support() external nonReentrant returns (uint256 spent, uint256 burned) {
        spent = supportable();
        if (spent == 0) return (0, 0);
        (uint256 backing, uint256 circulating) = state();
        address token_ = token();
        address quote_ = quote();
        uint256 before = IERC20(token_).balanceOf(address(this));
        PikaMintV2.buy(IMintV2Pair(pair()), quote_, token_ < quote_, address(this), spent);
        uint256 held = IERC20(token_).balanceOf(address(this));
        burned = held - before;
        // spent ÷ burned ≤ backing ÷ circulating.
        if (Math.mulDiv(spent, circulating, backing, Math.Rounding.Ceil) > burned) revert AbovePrice();
        PikaMintToken(token_).burn(held);
        emit Supported(msg.sender, spent, burned);
    }

    /// @notice The Mint router hands over `amount` tokens of `account`'s it just sent here (after the levy): they are
    ///         burned and paid for at 回收价 as it was before they came, to `to`, less the tax on their profit.
    /// @param taxable The sale's tokens less the sell tax alone: what its profit is measured on (the platform's fee
    ///        counts as received: 费用口径只算交易税).
    /// @param basis What they cost `account`.
    function redeem(address account, uint256 amount, uint256 taxable, uint256 basis, address to)
        external
        nonReentrant
        returns (uint256 paid, uint256 tax)
    {
        if (msg.sender != router) revert Unauthorized();
        address token_ = token();
        uint256 held = IERC20(token_).balanceOf(address(this));
        if (amount == 0 || amount > held) revert InvalidAmount();
        (uint256 backing, uint256 circulating) = state();
        circulating += amount;
        uint256 value = Math.mulDiv(backing, amount, circulating);
        tax = Math.min(PikaMintFloor.profitTax(Math.mulDiv(backing, taxable, circulating), basis, profitTaxBps()), value);
        paid = value - tax;
        PikaMintToken(token_).burn(held);
        IERC20(quote()).safeTransfer(to, paid);
        emit Redeemed(account, to, amount, paid, tax, basis);
    }
}
