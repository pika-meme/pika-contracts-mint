// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import { ECDSA } from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import { ERC20 } from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import { IPikaMintMarket, IPikaMintHolderBook, IPikaMintReclaim, FloorMove } from "./interfaces/IPikaMint.sol";
import { IMintV2Pair } from "./libraries/PikaMintV2.sol";

/// @notice Pika Mint token (docs/PIKA_MINT_DESIGN.md §8, §16, §17): an EIP-1167 clone of this implementation that the
///         Mint factory deploys itself (CREATE2, at an address ending in 6666 that the server searched beforehand),
///         sold in its seed phase and traded on its PancakeSwap V2 pair under the Mint market's rules
///         (`PikaMintMarket`).
/// @dev A standalone ERC20 since 2026-12-12 (created by OpenFour Core before): nothing outside the Mint contracts has
///      any say in it. It is not upgradeable and has no owner.
///
///      Supply (需求 3.11.1 第八节; R28-29 / R28-30, 2026-12-04): the whole 1B is minted to the launch's seed contract
///      in the creation transaction; nobody else holds a token before the opening. At the opening a plain Mint sends
///      what the seed phase and the pool do not need to 0xdead. 登阶门票 mints on demand instead of holding a
///      reserve: the seed contract burns what the seed phase and the pool do not need and it becomes the Mint
///      contract's allowance (`mintable`), which only the Mint contract mints from, ticket by ticket, until the venue
///      guard ends (day 361); so the total ever minted stays within 1B and the on-chain supply is what was minted.
///      What is not minted by then is void. Anyone may burn their own tokens.
///
///      The pair (from the opening, for the token's whole life): every transfer to or from the launch's own
///      PancakeSwap pair is put to the Mint market first, which refuses what it must (an unpaid swap, a buy above the
///      day's price limit) and says how much of it is the launch's trade tax and the platform's fee; the token sends
///      that part to the launch's tax splitter. Wallet-to-wallet transfers pay nothing.
///
///      Before the opening the token moves only to or from the launch's own accounts (the burn address: nobody else
///      holds any).
///
///      Venue guard (登阶门票 days 1–360, and every launch before its opening; design §8.1): transfers to or from any
///      other recognised trading venue are refused in both directions. A venue is any contract that says it pairs
///      this token — `token0`/`token1` (V2 and V3 pools and their forks), `getTokenX`/`getTokenY` (Trader Joe),
///      `tokenX`/`tokenY` (iZiSwap), `tokenA`/`tokenB` (Maverick), DODO's `_BASE_TOKEN_`/`_QUOTE_TOKEN_`, `coins(i)`
///      (Curve-style pools, PancakeSwap StableSwap) — Uniswap's v4 PoolManager, a v4/Infinity-style vault, or a
///      ledger vault that holds every pool's tokens itself (Balancer-style vaults, BentoBox). The list covers the
///      pool designs live on BNB Chain (audit 2026-11-29); a contract that answers none of these (a wrapper, a
///      hand-written pool) is not recognised, and cannot be. The launch's own accounts are never probed.
///
///      盈利税回收 (需求 3.11.4; docs/PIKA_PROFIT_TAX_DESIGN.md), only for a launch created with it: the token keeps what
///      each account's balance cost in quote (`costOf`). Cost comes from quote really paid — the seed phase's fills,
///      buys on the pair — and moves with transfers in proportion; tokens from a liquidity removal, a dividend or
///      any other of the launch's own accounts cost nothing. On a sale on the pair the Mint market says what part of
///      the tokens is the profit tax; the token swaps that part on the pair first, in the same transfer, for quote
///      to the launch's reclaim pool. Before a sale it lets that pool buy what is offered below its price.
///
///      Every balance change is reported to the launch's dividend book once the market opened (same contract as
///      Pika's `IPikaHolderBook`). There is no owner and no path that moves anyone's tokens.
contract PikaMintToken is ERC20 {
    /// @notice The supply every launch is created with, and the most that can ever exist.
    uint256 public constant MAX_SUPPLY = 1_000_000_000e18;

    address private constant DEAD = 0x000000000000000000000000000000000000dEaD;
    address private constant UNISWAP_V4_MANAGER = 0x28e2Ea090877bF75740558f6BFB36A5ffeE9e9dF;
    uint256 private constant PROBE_GAS = 30_000;
    /// @dev How many `coins(i)` a Curve-style pool is asked for (stableswap pools hold up to eight).
    uint256 private constant MAX_COINS = 8;

    bytes32 private constant PERMIT_TYPEHASH =
        keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)");
    bytes32 private constant DOMAIN_TYPEHASH =
        keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)");
    string private constant PERMIT_VERSION = "1";

    /// @notice The Mint market: asked on every transfer to or from the pair.
    address public immutable mintMarket;
    /// @notice The Mint factory: creates the token and opens the market, once each; never moves tokens.
    address public immutable mintFactory;

    string private _tokenName;
    string private _tokenSymbol;

    /// @notice The launch's PancakeSwap pair, the only pool it trades on while guarded; zero before the opening.
    address public pair;
    /// @notice The launch's tax splitter: receives the trade tax and the platform fee.
    address public taxSink;

    /// @notice The launch's Mint contract (登阶门票); zero for a plain Mint.
    address public stair;
    /// @notice The launch's seed contract, set at the opening.
    address public seed;
    /// @dev What the Mint contract may still mint (登阶门票): what the seed contract retired at and after the opening,
    ///      less what was minted.
    uint256 private _mintable;
    /// @notice The venue guard ends here (00:00 UTC+8 of day 361 for 登阶门票; the opening for a plain Mint).
    uint64 public guardUntil;
    /// @notice Whether the seed phase ended with an opening.
    bool public opened;
    /// @notice Whether the launch uses 盈利税回收 (from the opening).
    bool public profitTaxed;
    address public holderBook;
    /// @notice 盈利税回收: the launch's reclaim pool, and what a seed contributor paid per whole token × 1e18.
    address public reclaim;
    uint96 private _seedPriceE18;
    /// @dev 盈利税回收: what each outside account's whole balance cost, in quote.
    mapping(address account => uint256) private _cost;
    /// @dev The launch's own accounts that are not fixed in code: its seed contract, Mint contract and tax splitter.
    mapping(address account => bool) private own;
    bytes32 private _nameHash;
    /// @notice EIP-2612 nonces.
    mapping(address owner => uint256) public nonces;

    error ForbiddenVenue(address venue);
    /// @notice Before the opening the token moves only to or from the launch's own accounts.
    error NotOpenYet();
    error Unauthorized();
    error InvalidConfiguration();
    error PermitExpired();
    error InvalidSignature();
    error AboveMintable();

    /// @notice The launch uses 盈利税回收 with this reclaim pool.
    event ProfitTaxEnabled(address indexed reclaim, uint256 seedPriceE18);
    event MarketOpened(
        address indexed seed, address indexed stair, address indexed taxSink, address pair, uint64 guardUntil, address book
    );
    /// @notice The seed contract burned `amount` of its tokens into the Mint contract's allowance (登阶门票).
    event Retired(uint256 amount, uint256 mintable);
    /// @notice The Mint contract minted `amount` from its allowance.
    event StairMinted(address indexed to, uint256 amount, uint256 mintable);

    constructor(address mintMarket_, address mintFactory_) ERC20("", "") {
        if (mintMarket_ == address(0) || mintFactory_ == address(0)) revert InvalidConfiguration();
        mintMarket = mintMarket_;
        mintFactory = mintFactory_;
        _nameHash = bytes32(uint256(1)); // the implementation itself is never initialized
    }

    /// @notice The factory names the clone and mints the whole supply to the launch's seed contract, once, in the
    ///         transaction that deploys it.
    function initialize(string calldata name_, string calldata symbol_, address seed_) external {
        if (msg.sender != mintFactory || _nameHash != bytes32(0)) revert Unauthorized();
        if (bytes(name_).length == 0 || bytes(symbol_).length == 0 || seed_ == address(0)) revert InvalidConfiguration();
        _tokenName = name_;
        _tokenSymbol = symbol_;
        _nameHash = keccak256(bytes(name_));
        _mint(seed_, MAX_SUPPLY);
    }

    function name() public view override returns (string memory) {
        return _tokenName;
    }

    function symbol() public view override returns (string memory) {
        return _tokenSymbol;
    }

    /// @notice The factory opens the market once, when the seed phase succeeds: `pair_` becomes the launch's pair,
    ///         the seed contract, the Mint contract (登阶门票; zero for a plain Mint) and the tax splitter become own
    ///         accounts, the venue guard lasts until `guardUntil_` and balances are reported to `book` from now on
    ///         (zero: none).
    function openMarket(address seed_, address stair_, address taxSink_, address pair_, uint64 guardUntil_, address book)
        external
    {
        if (msg.sender != mintFactory || opened) revert Unauthorized();
        if (
            seed_ == address(0) || taxSink_ == address(0) || pair_ == address(0)
                || (stair_ != address(0) && guardUntil_ <= block.timestamp)
        ) revert InvalidConfiguration();
        opened = true;
        own[seed_] = true;
        seed = seed_;
        own[taxSink_] = true;
        if (stair_ != address(0)) {
            own[stair_] = true;
            stair = stair_;
        }
        pair = pair_;
        taxSink = taxSink_;
        guardUntil = guardUntil_;
        holderBook = book;
        emit MarketOpened(seed_, stair_, taxSink_, pair_, guardUntil_, book);
    }

    /// @notice 盈利税回收: the factory names the launch's reclaim pool, once, in the opening transaction, before anything
    ///         leaves the seed contract. `seedPriceE18`: the open price its contributors paid.
    function enableProfitTax(address reclaim_, uint96 seedPriceE18) external {
        if (msg.sender != mintFactory || !opened || profitTaxed || stair != address(0)) revert Unauthorized();
        if (reclaim_ == address(0) || seedPriceE18 == 0) revert InvalidConfiguration();
        profitTaxed = true;
        reclaim = reclaim_;
        _seedPriceE18 = seedPriceE18;
        own[reclaim_] = true;
        emit ProfitTaxEnabled(reclaim_, seedPriceE18);
    }

    // ---------------------------------------------------------------------------------------------------------
    // Supply
    // ---------------------------------------------------------------------------------------------------------

    /// @notice Burns the caller's own tokens; the total supply goes down with them.
    function burn(uint256 amount) external {
        _burn(msg.sender, amount);
    }

    /// @notice 登阶门票: what the Mint contract may still mint (zero once the venue guard ended: day 361).
    function mintable() public view returns (uint256) {
        return block.timestamp < guardUntil ? _mintable : 0;
    }

    /// @notice 登阶门票: the seed contract burns `amount` of its own tokens (what the seed phase and the pool do not
    ///         need, and later its rounding dust) and the Mint contract may mint as much instead (R28-30).
    function retire(uint256 amount) external {
        if (msg.sender != seed || stair == address(0)) revert Unauthorized();
        _burn(msg.sender, amount);
        _mintable += amount;
        emit Retired(amount, _mintable);
    }

    /// @notice 登阶门票: the Mint contract mints `amount` from its allowance to `to`, until day 361.
    function stairMint(address to, uint256 amount) external {
        if (msg.sender != stair || stair == address(0) || block.timestamp >= guardUntil) revert Unauthorized();
        uint256 left = _mintable;
        if (amount > left) revert AboveMintable();
        _mintable = left - amount;
        _mint(to, amount);
        emit StairMinted(to, amount, left - amount);
    }

    // ---------------------------------------------------------------------------------------------------------
    // Transfers: the venue guard and the dividend book
    // ---------------------------------------------------------------------------------------------------------

    /// @notice Whether the venue guard is in effect: always before the opening, then until `guardUntil`.
    function guarded() public view returns (bool) {
        return !opened || block.timestamp < guardUntil;
    }

    /// @dev A transfer to or from the launch's pair goes to the Mint market first; what it charges (the tax and
    ///      the platform fee) goes to the tax splitter and the rest moves as asked: a buyer receives the pair's
    ///      output less the charge (the pair's balance falls by the whole amount), a seller's tokens reach the pair
    ///      less the charge (so sales go through routers' fee-on-transfer functions). Mints and burns are no trades.
    function _update(address from, address to, uint256 amount) internal override {
        address p = pair;
        if (profitTaxed) return _profitTaxedUpdate(from, to, amount, p);
        if (p != address(0) && (from == p || to == p) && from != address(0) && to != address(0)) {
            (uint256 tax, uint256 fee) = IPikaMintMarket(mintMarket).onPairTransfer(from, to, amount);
            uint256 levy = tax + fee;
            if (levy != 0) {
                _move(from, taxSink, levy);
                amount -= levy;
            }
        }
        _move(from, to, amount);
    }

    /// @dev `_update` for a 盈利税回收 launch: its pair and its reclaim pool are both put to the Mint market; a sale's
    ///      profit tax is swapped on the pair before the rest of the tokens go there, so the seller's own swap, which
    ///      routers size from the pair's balance and reserves, follows it.
    function _profitTaxedUpdate(address from, address to, uint256 amount, address p) private {
        address pool = reclaim;
        bool outside = from != address(0) && to != address(0);
        if (!outside || (from != p && to != p && (to != pool || from == pool))) {
            _carry(from, to, amount, 0);
            return _move(from, to, amount);
        }
        // 并轨承接: what is offered below the pool's price is bought before this sale. A purchase that cannot happen
        // now (the pair mid-swap) must not stop the sale.
        if (to == p && !_isOwn(from)) {
            try IPikaMintReclaim(pool).support() { } catch { }
        }
        FloorMove memory m =
            IPikaMintMarket(mintMarket).onFloorTransfer(from, to, amount, from == p ? 0 : basisOf(from, amount));
        _carry(from, to, amount, m.paid);
        uint256 levy = m.tax + m.fee;
        if (levy != 0) {
            _move(from, taxSink, levy);
            amount -= levy;
        }
        if (m.skim != 0) {
            _move(from, p, m.skim);
            amount -= m.skim;
            (uint256 out0, uint256 out1) =
                IMintV2Pair(p).token0() == address(this) ? (uint256(0), m.skimQuote) : (m.skimQuote, uint256(0));
            IMintV2Pair(p).swap(out0, out1, pool, "");
        }
        _move(from, to, amount);
    }

    /// @notice 盈利税回收: what `account`'s whole balance cost, in quote. Zero for the launch's own accounts.
    function costOf(address account) external view returns (uint256) {
        return _cost[account];
    }

    /// @notice 盈利税回收: what `amount` of `account`'s tokens cost: its cost in proportion; for the seed contract, which
    ///         holds its contributors' tokens, what they paid for them.
    function basisOf(address account, uint256 amount) public view returns (uint256) {
        if (account == seed) return Math.mulDiv(amount, _seedPriceE18, 1e18);
        uint256 balance = balanceOf(account);
        if (amount >= balance) return _cost[account];
        return Math.mulDiv(_cost[account], amount, balance);
    }

    /// @dev Moves the cost of `amount` tokens with them, before they move: out of `from` in proportion; into `to`
    ///      the same, or what it paid for a buy on the pair (`paid`). The launch's own accounts keep none, and give
    ///      none but the seed contract. (A buyer's tokens arrive less the levy, at the whole of what it paid.)
    function _carry(address from, address to, uint256 amount, uint256 paid) private {
        uint256 moved;
        if (from == pair) {
            moved = paid;
        } else if (from == seed) {
            moved = basisOf(from, amount);
        } else if (!_isOwn(from)) {
            moved = basisOf(from, amount);
            if (moved != 0) _cost[from] -= moved;
        }
        if (moved != 0 && !_isOwn(to)) _cost[to] += moved;
    }

    /// @dev One movement of tokens: the venue guard, the balances, the dividend book.
    function _move(address from, address to, uint256 amount) private {
        // Before the opening nothing moves between outside holders: above all not to the pair, whose first LP tokens
        // would otherwise go to whoever funded it ahead of the opening liquidity.
        if (!opened && !_isOwn(from) && !_isOwn(to)) revert NotOpenYet();
        // Minted tokens only ever go to the launch's own contracts (`initialize`, `stairMint`).
        if (from != address(0) && guarded()) {
            if (_venue(from)) revert ForbiddenVenue(from);
            if (_venue(to)) revert ForbiddenVenue(to);
        }
        super._update(from, to, amount);
        _report(from, to);
    }

    /// @dev Balances and dividend shares stand or fall together (as PikaToken): a book that reverts reverts the
    ///      transfer. The launch's own accounts report a zero balance; nothing is reported between two of them.
    function _report(address from, address to) private {
        address book = holderBook;
        if (book == address(0)) return;
        bool fromOwn = _isOwn(from);
        bool toOwn = _isOwn(to);
        if (fromOwn && toOwn) return;
        IPikaMintHolderBook(book).setShares(from, fromOwn ? 0 : balanceOf(from), to, toOwn ? 0 : balanceOf(to));
    }

    /// @dev The launch's own accounts: the zero and burn addresses, its pair, the Mint market and factory, this
    ///      token and, from the opening, the seed contract, the Mint contract and the tax splitter.
    function _isOwn(address a) private view returns (bool) {
        return a == address(0) || a == DEAD || (a == pair && a != address(0)) || a == mintMarket || a == mintFactory
            || a == address(this) || own[a];
    }

    /// @notice Whether `account` is one of the launch's own accounts (never a dividend holder).
    function isPlatformAccount(address account) external view returns (bool) {
        return _isOwn(account);
    }

    /// @notice Whether transfers to or from `candidate` are refused while guarded.
    function isVenue(address candidate) external view returns (bool) {
        return _venue(candidate);
    }

    function _venue(address a) private view returns (bool) {
        if (a.code.length == 0 || _isOwn(a)) return false;
        if (block.chainid == 56 && a == UNISWAP_V4_MANAGER) return true;
        if (_pairs(a, abi.encodeWithSignature("token0()"), abi.encodeWithSignature("token1()"))) return true;
        if (_pairs(a, abi.encodeWithSignature("getTokenX()"), abi.encodeWithSignature("getTokenY()"))) return true;
        if (_pairs(a, abi.encodeWithSignature("tokenX()"), abi.encodeWithSignature("tokenY()"))) return true;
        if (_pairs(a, abi.encodeWithSignature("tokenA()"), abi.encodeWithSignature("tokenB()"))) return true;
        if (_pairs(a, abi.encodeWithSignature("_BASE_TOKEN_()"), abi.encodeWithSignature("_QUOTE_TOKEN_()"))) {
            return true;
        }
        if (_lists(a)) return true;
        return _isV4SettlementLike(a) || _isLedgerVault(a);
    }

    /// @dev Whether `a` lists this token among its `coins(i)` (Curve-style pools): asked in order until it stops
    ///      answering.
    function _lists(address a) private view returns (bool) {
        for (uint256 i; i < MAX_COINS; ++i) {
            (bool ok, uint256 t) = _word(a, abi.encodeWithSignature("coins(uint256)", i));
            if (!ok) return false;
            if (t == uint256(uint160(address(this)))) return true;
        }
        return false;
    }

    /// @dev Vaults that hold every pool's tokens on their own books, by their read-only getters: a Balancer-style
    ///      vault (its authorizer, its fee collector and its wrapped native token) or a BentoBox (its master contract
    ///      registry and its share conversions). Any token deposited there trades on the vault's pools.
    function _isLedgerVault(address a) private view returns (bool) {
        (bool ok, uint256 r) = _word(a, abi.encodeWithSignature("getAuthorizer()"));
        if (ok && r <= type(uint160).max) {
            (ok, r) = _word(a, abi.encodeWithSignature("getProtocolFeesCollector()"));
            if (ok && r <= type(uint160).max) {
                (ok, r) = _word(a, abi.encodeWithSignature("WETH()"));
                if (ok && r <= type(uint160).max) return true;
            }
        }
        (ok, r) = _word(a, abi.encodeWithSignature("masterContractOf(address)", address(0)));
        if (!ok || r > type(uint160).max) return false;
        (ok,) = _word(a, abi.encodeWithSignature("toShare(address,uint256,bool)", address(this), uint256(0), false));
        if (!ok) return false;
        (ok,) = _word(a, abi.encodeWithSignature("toAmount(address,uint256,bool)", address(this), uint256(0), false));
        return ok;
    }

    /// @dev Whether `a` answers either getter with this token. A contract that says so is treated as a venue
    ///      whatever its factory: only such a contract itself can be wrongly refused.
    function _pairs(address a, bytes memory q0, bytes memory q1) private view returns (bool) {
        (bool ok, uint256 t) = _word(a, q0);
        if (!ok) return false;
        if (t == uint256(uint160(address(this)))) return true;
        (ok, t) = _word(a, q1);
        return ok && t == uint256(uint160(address(this)));
    }

    /// @dev Uniswap v4's PoolManager and other Infinity-style vaults, by their ERC6909 interface ids and read-only
    ///      getters (BambooToken, audited 2026-10).
    function _isV4SettlementLike(address candidate) private view returns (bool) {
        (bool ok, uint256 r) = _word(candidate, abi.encodeWithSignature("supportsInterface(bytes4)", bytes4(0x0f632fb3)));
        if (ok && r == 1) {
            (ok, r) = _word(candidate, abi.encodeWithSignature("protocolFeeController()"));
            if (ok && r <= type(uint160).max) {
                (ok,) = _word(candidate, abi.encodeWithSignature("extsload(bytes32)", bytes32(0)));
                if (ok) return true;
            }
        }
        (ok, r) = _word(candidate, abi.encodeWithSignature("supportsInterface(bytes4)", bytes4(0xb2e69f8a)));
        if (!ok || r != 1) return false;
        (ok, r) = _word(candidate, abi.encodeWithSignature("getLocker()"));
        if (!ok || r > type(uint160).max) return false;
        (ok,) = _word(candidate, abi.encodeWithSignature("getUnsettledDeltasCount()"));
        if (!ok) return false;
        (ok, r) = _word(candidate, abi.encodeWithSignature("isAppRegistered(address)", address(0)));
        return ok && r <= 1;
    }

    /// @dev Bounded gas and exactly one word back: arbitrary contracts cannot grief the probe with return data.
    function _word(address target, bytes memory query) private view returns (bool ok, uint256 result) {
        assembly ("memory-safe") {
            let ptr := mload(0x40)
            ok := staticcall(PROBE_GAS, target, add(query, 32), mload(query), ptr, 32)
            ok := and(ok, eq(returndatasize(), 32))
            result := mload(ptr)
        }
    }

    // ---------------------------------------------------------------------------------------------------------
    // EIP-2612 permit and its ERC-5267 domain (as PikaToken)
    // ---------------------------------------------------------------------------------------------------------

    // forge-lint: disable-next-line(mixed-case-function)
    function DOMAIN_SEPARATOR() public view returns (bytes32) {
        return keccak256(
            abi.encode(DOMAIN_TYPEHASH, _nameHash, keccak256(bytes(PERMIT_VERSION)), block.chainid, address(this))
        );
    }

    function eip712Domain()
        external
        view
        returns (
            bytes1 fields,
            string memory domainName,
            string memory version,
            uint256 chainId,
            address verifyingContract,
            bytes32 salt,
            uint256[] memory extensions
        )
    {
        return (hex"0f", name(), PERMIT_VERSION, block.chainid, address(this), bytes32(0), new uint256[](0));
    }

    function permit(address owner, address spender, uint256 value, uint256 deadline, uint8 v, bytes32 r, bytes32 s)
        external
    {
        if (block.timestamp > deadline) revert PermitExpired();
        bytes32 structHash = keccak256(abi.encode(PERMIT_TYPEHASH, owner, spender, value, nonces[owner]++, deadline));
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", DOMAIN_SEPARATOR(), structHash));
        if (ECDSA.recover(digest, v, r, s) != owner) revert InvalidSignature();
        _approve(owner, spender, value);
    }
}
