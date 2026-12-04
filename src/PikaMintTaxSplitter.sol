// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import { SafeCast } from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { ReentrancyGuardTransient } from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import { PikaMintMarket } from "./PikaMintMarket.sol";
import { PikaMintToken } from "./PikaMintToken.sol";
import { PikaMintV2, IMintV2Pair } from "./libraries/PikaMintV2.sol";
import { TaxSplit } from "./interfaces/IPikaMintLaunch.sol";
import { PikaMintArgs as Args } from "./libraries/PikaMintArgs.sol";
import { IPikaMintHolderBook } from "./interfaces/IPikaMint.sol";

interface IMintFactoryForSplitter {
    function config() external view returns (IMintConfigForSplitter);
}

interface IMintConfigForSplitter {
    function platformRecipient() external view returns (address);
}

/// @notice 资金分配 of one Mint launch (需求 0.4; design §7.3, §16.4): receives the launch's trade tax and the
///         platform's trade fee, both in the token, from the token's transfers with its pair, and shares them out —
///         the tax by the launch's fixed split (持有者分红, 销毁, 增加流动性, 项目资金钱包), the fee to the platform.
/// @dev One clone per launch, created by the factory at the opening; no owner, nothing anyone can redirect.
///      - `settle` (anyone; the platform keeper) works on what the Mint market charged since the last time
///        (`PikaMintMarket.levied`): the burn share is burned as it is; half the liquidity share is kept as tokens;
///        the rest — the fee, the dividend and project shares and the other half of the liquidity share — is sold on
///        the pair for quote in one swap, which is then shared out in the same proportions: the fee to the platform
///        and the project share to the launch's treasury wallet at once (kept and retried should a transfer fail),
///        the dividend share booked to the holders, the liquidity share paired with the tokens kept and added to the
///        pair, the LP tokens to 0xdead. The sale is tax-free (the market exempts the tax splitter).
///      - It never sells into a falling price or much at once, so a sandwich gains little: nothing is sold while the
///        pair's price is more than `MAX_DEVIATION_BPS` below its 10-minute average, and one call sells at most
///        `MAX_SELL_BPS` of the pair's tokens; what is left waits for the next call.
///      - 分红代币 (ui-design R28-20): the dividends are paid in quote (报价币, the default: the dividend share is sold
///        with the rest) or, when the launch chose `dividendInToken`, in the token itself (本币): the dividend share
///        is then booked as the tokens the market charged, never sold, so a settlement also sells less. Everything
///        about the book (`dividendAsset`, `dividendHeld`, claims, the stranded fallback) is in that asset.
///      - 持有者分红 (the token's dividend book when the share is non-zero): shares are balances at or above the
///        launch's minimum holding; the launch's own accounts hold none (the token reports them as zero), nor does a
///        contract the token recognises as a trading venue once its guard is over (a pool's dividends would be stuck
///        or skimmed). Each booking is released over `RELEASE_WINDOW` and earned per second held, as Pika's
///        dividend app does (audit 2026-10-29b L-1: buy, push, claim, sell must not pay). Holders claim (anyone may
///        push to wallets); a book nobody can join for `STRANDED_DELAY` sends what is unreleased to the project
///        wallet (Pika's dividend app, audit 2026-11-08b M-1).
///      Gas (2026-12-03, docs/PIKA_MINT_LIMIT_LIQUIDITY.md §5): the launch's fixed settings are the clone's immutable
///      arguments (`PikaMintArgs`: the common head, then the pair).
contract PikaMintTaxSplitter is ReentrancyGuardTransient, IPikaMintHolderBook {
    using SafeERC20 for IERC20;

    /// @notice A booking's dividends, with what is still unreleased, go out evenly over this window.
    uint256 public constant RELEASE_WINDOW = 1 days;
    /// @notice After this long without any shares, unreleased dividends may go to the project wallet.
    uint256 public constant STRANDED_DELAY = 30 days;
    uint256 public constant MAX_CLAIM_HOLDERS = 100;
    uint256 public constant TWAP_WINDOW = 10 minutes;
    /// @notice Nothing is sold while the pair's price is more than this below the TWAP (2%).
    uint256 public constant MAX_DEVIATION_BPS = 200;
    /// @notice One `settle` sells at most this share of the pair's tokens (0.5%).
    uint256 public constant MAX_SELL_BPS = 50;
    uint256 private constant BPS = 10_000;
    uint256 private constant SCALE = 2 ** 128;
    uint256 private constant UNIT = 1e18;
    address private constant DEAD = 0x000000000000000000000000000000000000dEaD;

    /// @dev This contract's own argument, after the common head.
    uint256 private constant A_PAIR = Args.TAIL;

    PikaMintMarket public immutable market;
    /// @dev The implementation itself (never used: every clone checks it is not this).
    address private immutable self;

    /// @notice The tax and the fee (in the token, as the Mint market counts them) already settled.
    uint256 public taxSettled;
    uint256 public feeSettled;
    /// @notice What is held for the holders' dividends, in `dividendAsset`; quote held for the next liquidity add,
    ///         and tokens kept for it.
    uint256 public dividendHeld;
    uint256 public liquidityPending;
    uint256 public liquidityTokens;
    /// @notice The project share and the platform fee not delivered yet (a failed transfer is retried next time).
    uint256 public projectOwed;
    uint256 public platformOwed;

    /// @dev The dividend book: reward per share released so far (scaled by 2^128), what is booked and not released,
    ///      the last release and when the current window ends (Pika's dividend app, one asset).
    struct Book {
        uint256 perShare;
        uint128 unreleased;
        uint64 updatedAt;
        uint64 endsAt;
    }

    struct Account {
        uint256 paidPerShare;
        uint256 owed;
    }

    Book public book;
    uint256 public totalShares;
    mapping(address holder => uint256) public shares;
    mapping(address holder => Account) public accounts;
    /// @notice Since when nobody has held shares (the opening, or the moment the last holder's shares went to zero);
    ///         zero while someone does.
    uint64 public sharesZeroSince;
    bool private initialized;

    error InvalidState();
    error Unauthorized();
    error InvalidParams();
    error TooManyHolders();

    /// @notice One settlement: the tax and fee tokens it worked on, the tokens burned, kept for liquidity and sold,
    ///         and the quote the sale gave to the platform, the project and the liquidity share; `dividend` is what the
    ///         holders were booked, in `dividendAsset` (the sale's quote, or the tokens kept when they are paid in the
    ///         token).
    event Settled(
        uint256 taxTokens,
        uint256 feeTokens,
        uint256 burned,
        uint256 liquidityTokensKept,
        uint256 sold,
        uint256 platformQuote,
        uint256 dividend,
        uint256 projectQuote,
        uint256 liquidityQuote
    );
    event ProjectPaid(address indexed wallet, uint256 amount);
    event PlatformPaid(address indexed wallet, uint256 amount);
    event DividendClaimed(address indexed holder, address indexed to, uint256 amount);
    event LiquidityAdded(uint256 liquidity, uint256 quoteUsed, uint256 tokensUsed);
    event StrandedRedirected(address indexed wallet, uint256 amount);

    constructor(PikaMintMarket market_) {
        market = market_;
        self = address(this);
        initialized = true; // the implementation itself is never used
    }

    /// @notice Starts the book's clock, once, by the factory at the opening, in the transaction that creates this clone
    ///         (its arguments: `PikaMintArgs.encode(factory, token, quote, params, abi.encodePacked(pair))`).
    function initialize() external {
        if (address(this) == self || initialized || msg.sender != factory()) revert InvalidState();
        initialized = true;
        sharesZeroSince = uint64(block.timestamp);
    }

    function factory() public view returns (address) {
        return Args.factory();
    }

    function token() public view returns (address) {
        return Args.token();
    }

    function quote() public view returns (address) {
        return Args.quote();
    }

    /// @notice The launch's PancakeSwap pair and which side of it the token is (a V2 pair sorts its tokens).
    function pair() public view returns (address) {
        return Args.addressAt(A_PAIR);
    }

    function tokenIs0() public view returns (bool) {
        return token() < quote();
    }

    /// @notice 项目资金钱包 (= the launch's treasury wallet).
    function projectWallet() public view returns (address) {
        return Args.addressAt(Args.PARAMS + Args.P_TREASURY_WALLET);
    }

    function taxSplit() external view returns (TaxSplit memory) {
        return Args.taxSplit();
    }

    /// @notice The smallest balance (in the token's smallest unit) that earns dividends; zero: every holder.
    function minHolding() public view returns (uint256) {
        return Args.param(Args.P_TAX_SPLIT + 8, 8) * UNIT;
    }

    /// @notice The asset the holders' dividends are paid in: the quote, or the token when the launch chose 本币.
    function dividendAsset() public view returns (address) {
        return Args.flag(Args.PARAMS + Args.P_TAX_SPLIT + 16) ? token() : quote();
    }

    /// @notice The tax and the fee the Mint market charged and this contract has not settled yet, in the token.
    function unsettled() public view returns (uint256 tax, uint256 fee) {
        (uint256 t, uint256 f) = market.levied(token());
        return (t - taxSettled, f - feeSettled);
    }

    // ---------------------------------------------------------------------------------------------------------
    // Settling: burn, sell, share out, add liquidity
    // ---------------------------------------------------------------------------------------------------------

    /// @dev One settlement's amounts, in memory to stay within the stack limit.
    struct Round {
        uint256 tax;
        uint256 fee;
        uint256 burn;
        uint256 keep;
        uint256 sellLiquidity;
        uint256 sellDividend;
        uint256 keepDividend;
        uint256 sellProject;
        uint256 sold;
        uint256 out;
    }

    /// @notice Settles what the market charged since the last time (see the contract's notes), pays what is owed and
    ///         adds the liquidity share. Anyone may call it; what cannot be sold now waits. Returns the tokens sold
    ///         and the quote they gave.
    function settle() external nonReentrant returns (uint256 sold, uint256 quoteOut) {
        Round memory r = _round();
        if (r.tax + r.fee != 0) {
            taxSettled += r.tax;
            feeSettled += r.fee;
            if (r.burn != 0) PikaMintToken(token()).burn(r.burn);
            liquidityTokens += r.keep;
            if (r.keepDividend != 0) _book(r.keepDividend);
            if (r.sold != 0) {
                IERC20(token()).safeTransfer(pair(), r.sold);
                r.out = PikaMintV2.sellPaid(IMintV2Pair(pair()), token(), tokenIs0(), address(this));
            }
            if (r.sold != 0 || r.keepDividend != 0) _share(r);
            (sold, quoteOut) = (r.sold, r.out);
        }
        _pay();
        _addLiquidity();
    }

    /// @dev What this call settles: everything unsettled, or the part of it whose sale fits `MAX_SELL_BPS` of the
    ///      pair's tokens; nothing while the price is too far below its average.
    function _round() private view returns (Round memory r) {
        (uint256 tax, uint256 fee) = unsettled();
        if (tax + fee == 0) return r;
        address token_ = token();
        if (market.spotPriceE18(token_) * BPS < market.twapPriceE18(token_, TWAP_WINDOW) * (BPS - MAX_DEVIATION_BPS)) {
            return r;
        }
        TaxSplit memory s = Args.taxSplit();
        // Of the tax: the burn share is burned, half the liquidity share kept, the dividend share too when it is paid
        // in the token; the rest is sold with the fee.
        bool inToken = s.dividendInToken;
        uint256 sellBps = BPS - s.burnBps - s.liquidityBps + s.liquidityBps / 2 - (inToken ? s.dividendBps : 0);
        uint256 toSell = fee + tax * sellBps / BPS;
        (uint256 pairTokens,) = PikaMintV2.reserves(IMintV2Pair(pair()), tokenIs0());
        uint256 most = pairTokens * MAX_SELL_BPS / BPS;
        if (toSell > most) {
            tax = Math.mulDiv(tax, most, toSell);
            fee = Math.mulDiv(fee, most, toSell);
        }
        r.tax = tax;
        r.fee = fee;
        r.burn = tax * s.burnBps / BPS;
        uint256 liquidity = tax * s.liquidityBps / BPS;
        r.sellLiquidity = liquidity / 2;
        r.keep = liquidity - r.sellLiquidity;
        uint256 dividend = tax * s.dividendBps / BPS;
        if (inToken) r.keepDividend = dividend;
        else r.sellDividend = dividend;
        // The project share takes the rounding.
        r.sellProject = tax - r.burn - liquidity - dividend;
        r.sold = fee + r.sellLiquidity + r.sellDividend + r.sellProject;
        // A sale too small to get anything waits for more (the pair refuses an empty swap).
        (pairTokens, most) = PikaMintV2.reserves(IMintV2Pair(pair()), tokenIs0());
        if (r.sold != 0 && PikaMintV2.amountOut(r.sold, pairTokens, most) == 0) {
            Round memory nothing;
            return nothing;
        }
    }

    /// @dev Shares the sale's quote out in the proportions of the tokens sold; the project share takes the rounding.
    ///      The dividend share kept in the token was booked before.
    function _share(Round memory r) private {
        uint256 platform;
        uint256 dividend = r.keepDividend;
        uint256 liquidity;
        uint256 project;
        if (r.sold != 0) {
            platform = Math.mulDiv(r.out, r.fee, r.sold);
            uint256 sale = Math.mulDiv(r.out, r.sellDividend, r.sold);
            liquidity = Math.mulDiv(r.out, r.sellLiquidity, r.sold);
            project = r.out - platform - sale - liquidity;
            platformOwed += platform;
            projectOwed += project;
            liquidityPending += liquidity;
            if (sale != 0) _book(sale);
            dividend += sale;
        }
        emit Settled(r.tax, r.fee, r.burn, r.keep, r.sold, platform, dividend, project, liquidity);
    }

    /// @dev Pays the project wallet and the platform what they are owed; a transfer that fails stays owed.
    function _pay() private {
        uint256 amount = projectOwed;
        if (amount != 0) {
            projectOwed = 0;
            if (_trySend(quote(), projectWallet(), amount)) emit ProjectPaid(projectWallet(), amount);
            else projectOwed = amount;
        }
        amount = platformOwed;
        if (amount != 0) {
            address platform = IMintFactoryForSplitter(factory()).config().platformRecipient();
            platformOwed = 0;
            if (_trySend(quote(), platform, amount)) emit PlatformPaid(platform, amount);
            else platformOwed = amount;
        }
    }

    /// @dev Pairs the liquidity share's quote with the tokens kept for it, at the pair's price, as much as both
    ///      allow, and adds it with the LP tokens to 0xdead; what one side has too much of waits.
    function _addLiquidity() private {
        uint256 q = liquidityPending;
        uint256 t = liquidityTokens;
        if (q == 0 || t == 0) return;
        IMintV2Pair p = IMintV2Pair(pair());
        (uint256 pairTokens, uint256 pairQuote) = PikaMintV2.reserves(p, tokenIs0());
        uint256 need = PikaMintV2.tokensFor(q, pairTokens, pairQuote);
        if (need > t) {
            q = Math.mulDiv(t, pairQuote, pairTokens);
            need = t;
            if (q == 0) return;
        }
        // Too little to mint any LP token: it waits.
        if (PikaMintV2.liquidityFor(p, tokenIs0(), need, q) == 0) return;
        liquidityPending -= q;
        liquidityTokens = t - need;
        uint256 liquidity = PikaMintV2.addToDead(p, token(), quote(), need, q);
        market.sync(token());
        emit LiquidityAdded(liquidity, q, need);
    }

    // ---------------------------------------------------------------------------------------------------------
    // 持有者分红: the dividend book
    // ---------------------------------------------------------------------------------------------------------

    /// @dev Releases what is due up to now, then adds `amount` to the unreleased rest. A booking at least as large as
    ///      that rest restarts the window; a smaller one joins the release in progress (Pika's dividend app).
    function _book(uint256 amount) private {
        Book storage b = book;
        _release(b, totalShares);
        uint256 rest = b.unreleased;
        b.unreleased = SafeCast.toUint128(rest + amount);
        b.updatedAt = uint64(block.timestamp);
        if (amount >= rest || b.endsAt <= block.timestamp) {
            // Timestamps fit 64 bits for billions of years.
            // forge-lint: disable-next-line(unsafe-typecast)
            b.endsAt = uint64(block.timestamp + RELEASE_WINDOW);
        }
        dividendHeld += amount;
    }

    /// @dev Moves what is due since the last release into the reward per share of `supply`; while nobody holds
    ///      shares the window waits instead.
    function _release(Book storage b, uint256 supply) private {
        if (b.unreleased == 0 || b.updatedAt == block.timestamp) return;
        if (supply == 0) {
            // forge-lint: disable-next-line(unsafe-typecast)
            b.endsAt = uint64(b.endsAt + block.timestamp - b.updatedAt);
        } else {
            (uint256 perShare, uint256 rest) = _released(b, supply);
            b.perShare = perShare;
            // forge-lint: disable-next-line(unsafe-typecast)
            b.unreleased = uint128(rest);
        }
        b.updatedAt = uint64(block.timestamp);
    }

    /// @dev The reward per share and the unreleased rest after releasing what is due up to now; the rest is reduced
    ///      by the released amount rounded up, so the book stays solvent.
    function _released(Book storage b, uint256 supply) private view returns (uint256 perShare, uint256 rest) {
        perShare = b.perShare;
        rest = b.unreleased;
        uint256 last = b.updatedAt;
        if (rest == 0 || last == block.timestamp || supply == 0) return (perShare, rest);
        uint256 ends = b.endsAt;
        uint256 due = block.timestamp >= ends ? rest : rest * (block.timestamp - last) / (ends - last);
        uint256 delta = Math.mulDiv(due, SCALE, supply);
        perShare += delta;
        rest -= Math.mulDiv(delta, supply, SCALE, Math.Rounding.Ceil);
    }

    /// @inheritdoc IPikaMintHolderBook
    /// @dev The token reports every balance change from the opening (its own accounts as zero). Constant work.
    function setShares(address from, uint256 fromBalance, address to, uint256 toBalance) external {
        if (msg.sender != token()) revert Unauthorized();
        uint256 min = minHolding();
        uint256 fromShares = _effective(from, fromBalance, min);
        uint256 toShares = _effective(to, toBalance, min);
        bool fromChanges = fromShares != shares[from];
        bool toChanges = toShares != shares[to];
        if (!fromChanges && !toChanges) return;
        _release(book, totalShares);
        uint256 before = totalShares;
        uint256 total = before;
        if (fromChanges) total = total + fromShares - _settleHolder(from, fromShares);
        if (toChanges) total = total + toShares - _settleHolder(to, toShares);
        _writeTotal(before, total);
    }

    /// @notice Rereads a holder's balance and records the shares the rules give it. Anyone may call it.
    function refresh(address holder) external nonReentrant {
        uint256 s = _reported(holder);
        if (shares[holder] == s) return;
        _release(book, totalShares);
        _set(holder, s);
    }

    /// @notice The shares `holder` should have right now by the rules (`shares` is what is recorded).
    function expectedShares(address holder) external view returns (uint256) {
        return _reported(holder);
    }

    /// @notice What `holder` can claim right now, released up to this second.
    function pending(address holder) external view returns (uint256 owed) {
        Account storage a = accounts[holder];
        (uint256 perShare,) = _released(book, totalShares);
        owed = a.owed;
        uint256 s = shares[holder];
        if (s != 0 && perShare > a.paidPerShare) owed += Math.mulDiv(perShare - a.paidPerShare, s, SCALE);
    }

    function _reported(address holder) private view returns (uint256) {
        if (PikaMintToken(token()).isPlatformAccount(holder)) return 0;
        return _effective(holder, IERC20(token()).balanceOf(holder), minHolding());
    }

    /// @dev A balance's shares: nothing below the minimum, for this contract or the burn address, or for a contract
    ///      the token recognises as a trading venue once its guard is over (none can hold the token before).
    function _effective(address account, uint256 balance, uint256 min) private view returns (uint256) {
        if (balance == 0 || balance < min) return 0;
        if (account == address(this) || account == DEAD) return 0;
        if (account.code.length != 0 && !PikaMintToken(token()).guarded() && _isVenue(account)) return 0;
        return balance;
    }

    /// @dev The token's venue probe (bounded gas per query); a failed call counts as no venue.
    function _isVenue(address account) private view returns (bool) {
        (bool ok, bytes memory out) = token().staticcall(abi.encodeCall(PikaMintToken.isVenue, (account)));
        return ok && out.length == 32 && abi.decode(out, (bool));
    }

    function _set(address holder, uint256 newShares) private {
        uint256 old = _settleHolder(holder, newShares);
        uint256 before = totalShares;
        _writeTotal(before, before + newShares - old);
    }

    function _settleHolder(address holder, uint256 newShares) private returns (uint256 old) {
        old = shares[holder];
        _settle(holder, old);
        shares[holder] = newShares;
    }

    function _writeTotal(uint256 before, uint256 total) private {
        if (total == before) return;
        totalShares = total;
        if (total == 0) sharesZeroSince = uint64(block.timestamp);
        else if (before == 0) sharesZeroSince = 0;
    }

    /// @dev Credits what `s` shares earned since the holder's last settlement.
    function _settle(address holder, uint256 s) private {
        uint256 perShare = book.perShare;
        if (perShare == 0) return;
        Account storage a = accounts[holder];
        uint256 paid = a.paidPerShare;
        if (perShare == paid) return;
        if (s != 0) {
            uint256 earned = Math.mulDiv(perShare - paid, s, SCALE);
            if (earned != 0) a.owed += earned;
        }
        a.paidPerShare = perShare;
    }

    /// @notice Pays the caller its dividends to `to`: any address but the launch's pair. The Mint market charges
    ///         nothing on what this contract sends to the pair (its own settlement sales and liquidity adds), so
    ///         dividends in the token paid there would be a sale free of the tax and the platform fee (audit
    ///         2026-12-03, M-L1).
    function claim(address to) external nonReentrant returns (uint256 amount) {
        if (to == address(0) || to == address(this) || to == pair()) revert InvalidParams();
        _release(book, totalShares);
        amount = _take(msg.sender);
        if (amount == 0) return 0;
        emit DividendClaimed(msg.sender, to, amount);
        IERC20(dividendAsset()).safeTransfer(to, amount);
    }

    /// @notice Pays up to `MAX_CLAIM_HOLDERS` holders their dividends, each to itself (the platform keeper pushes
    ///         them). Holders with code are skipped and claim themselves; a transfer that fails leaves the amount owed.
    function claimFor(address[] calldata holders) external nonReentrant {
        if (holders.length > MAX_CLAIM_HOLDERS) revert TooManyHolders();
        _release(book, totalShares);
        for (uint256 i; i < holders.length; ++i) {
            address h = holders[i];
            if (h.code.length != 0) continue;
            uint256 amount = _take(h);
            if (amount == 0) continue;
            if (_trySend(dividendAsset(), h, amount)) {
                emit DividendClaimed(h, h, amount);
            } else {
                accounts[h].owed = amount;
                dividendHeld += amount;
            }
        }
    }

    /// @dev Brings the holder's shares in line with its balance, settles it and takes what it is owed off the book.
    ///      The release ran before.
    function _take(address holder) private returns (uint256 amount) {
        uint256 s = _reported(holder);
        if (s != shares[holder]) _set(holder, s);
        _settle(holder, s);
        amount = accounts[holder].owed;
        if (amount == 0) return 0;
        accounts[holder].owed = 0;
        dividendHeld -= amount;
    }

    /// @notice After `STRANDED_DELAY` without any shares, what is booked and unreleased goes to the project wallet (a
    ///         minimum holding nobody reaches must not lock the dividend share here). What holders already earned stays
    ///         theirs. Anyone may call it.
    function redirectStranded() external nonReentrant returns (uint256 amount) {
        uint64 since = sharesZeroSince;
        if (totalShares != 0 || since == 0 || block.timestamp < uint256(since) + STRANDED_DELAY) revert InvalidState();
        Book storage b = book;
        _release(b, 0);
        amount = b.unreleased;
        if (amount == 0) return 0;
        b.unreleased = 0;
        b.updatedAt = uint64(block.timestamp);
        dividendHeld -= amount;
        emit StrandedRedirected(projectWallet(), amount);
        if (dividendAsset() == token()) {
            // Dividends in the token go to the project wallet as they are.
            IERC20(token()).safeTransfer(projectWallet(), amount);
            return amount;
        }
        projectOwed += amount;
        _pay();
    }

    /// @dev A transfer of `asset` that reports failure instead of reverting.
    function _trySend(address asset, address to, uint256 amount) private returns (bool) {
        (bool ok, bytes memory out) = asset.call(abi.encodeCall(IERC20.transfer, (to, amount)));
        return ok && (out.length == 0 ? asset.code.length != 0 : abi.decode(out, (bool)));
    }
}
