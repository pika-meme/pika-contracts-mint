// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import { LaunchParams, TaxSplit, StairParams, WarmupParams, FloorParams } from "../interfaces/IPikaMintLaunch.sol";

/// @notice The fixed settings of a Mint launch's seed, ticket Mint and tax splitter clones, kept in the clone's code
///         instead of its storage (OpenZeppelin `Clones.cloneWithImmutableArgs`: the arguments follow the 45-byte
///         EIP-1167 runtime). Writing a byte of code costs 200 gas, a fresh storage slot 22,100 and reading it cold
///         2,100: the launch's parameters, packed to 137 bytes, cost about 27k this way instead of nine slots
///         (2026-12-03, docs/PIKA_MINT_LIMIT_LIQUIDITY.md §5).
/// @dev Every clone's arguments start alike: the factory, the token, the quote and the launch's parameters packed by
///      `pack` (`PARAMS`, `PARAMS_LENGTH` bytes); each contract appends its own after `TAIL`. Fields are read by
///      offset from the running contract's own code, so this only makes sense inside such a clone: an
///      implementation contract reads its own bytecode there and must refuse to be used (each one checks it is not
///      `address(this)` as deployed).
library PikaMintArgs {
    /// @dev The EIP-1167 runtime the arguments follow.
    uint256 internal constant CODE = 0x2d;
    uint256 internal constant FACTORY = 0;
    uint256 internal constant TOKEN = 20;
    uint256 internal constant QUOTE = 40;
    uint256 internal constant PARAMS = 60;
    uint256 internal constant PARAMS_LENGTH = 208;
    /// @dev Where each contract's own arguments start.
    uint256 internal constant TAIL = PARAMS + PARAMS_LENGTH;

    // Offsets in the packed parameters (see `pack`).
    uint256 internal constant P_TREASURY_WALLET = 0;
    uint256 internal constant P_OPEN_PRICE = 20;
    uint256 internal constant P_DURATION_DAYS = 52;
    uint256 internal constant P_THRESHOLD_BPS = 56;
    uint256 internal constant P_TREASURY_BPS = 58;
    uint256 internal constant P_BUY_TAX_BPS = 60;
    uint256 internal constant P_SELL_TAX_BPS = 62;
    uint256 internal constant P_TAX_SPLIT = 64;
    uint256 internal constant P_STAIR = 81;
    uint256 internal constant P_STAIR_PARAMS = 82;
    uint256 internal constant P_OVERSUBSCRIBE = 136;
    uint256 internal constant P_SEED_TARGET = 137;
    uint256 internal constant P_CAP_PER_ADDRESS = 153;
    uint256 internal constant P_WARMUP = 169;
    uint256 internal constant P_FLOOR = 203;
    uint256 internal constant P_PROFIT_TAX_BPS = 204;
    uint256 internal constant P_INJECT_BPS = 206;
    // Offsets in the packed warm-up (34 bytes).
    uint256 internal constant W_DAYS = 0;
    uint256 internal constant W_BONUS_CAP_X = 29;
    uint256 internal constant W_MAX_WEIGHT_BPS = 32;

    /// @notice The launch's parameters packed in field order, every field at its own width (208 bytes).
    function pack(LaunchParams memory p) internal pure returns (bytes memory) {
        return bytes.concat(_packLaunch(p), _packStair(p.stairParams, p.oversubscribe), _packSeed(p));
    }

    // In parts: one function would run out of stack.
    function _packLaunch(LaunchParams memory p) private pure returns (bytes memory) {
        TaxSplit memory t = p.taxSplit;
        return bytes.concat(
            abi.encodePacked(
                p.treasuryWallet, p.openPriceE18, p.durationDays, p.thresholdBps, p.treasuryBps, p.buyTaxBps, p.sellTaxBps
            ),
            abi.encodePacked(
                t.dividendBps, t.burnBps, t.liquidityBps, t.projectBps, t.minHoldingTokens, t.dividendInToken, p.stair
            )
        );
    }

    function _packStair(StairParams memory s, bool oversubscribe) private pure returns (bytes memory) {
        return bytes.concat(
            abi.encodePacked(s.baseTickets, s.poolQuotaBps, s.startTicketPrice, s.ticketsPerRound, s.ticketPriceStepBps),
            abi.encodePacked(s.floorStepBps, s.limitUpBps, s.alphaBps, s.walletCap, oversubscribe)
        );
    }

    function _packSeed(LaunchParams memory p) private pure returns (bytes memory) {
        WarmupParams memory w = p.warmup;
        FloorParams memory f = p.floor;
        return bytes.concat(
            abi.encodePacked(p.seedTarget, p.capPerAddress, w.warmDays, w.levels, w.directPoints, w.indirectPoints),
            abi.encodePacked(w.jitterBps, w.pointValue, w.bonusCapX, w.inviteeBps, w.maxWeightBps),
            abi.encodePacked(f.enabled, f.profitTaxBps, f.injectBps)
        );
    }

    /// @notice A clone's arguments: the common head (`FACTORY`, `TOKEN`, `QUOTE`, the packed parameters) and `tail`.
    function encode(address factory_, address token_, address quote_, LaunchParams memory p, bytes memory tail)
        internal
        pure
        returns (bytes memory)
    {
        return bytes.concat(abi.encodePacked(factory_, token_, quote_), pack(p), tail);
    }

    /// @notice The 32 bytes of the running clone's arguments from `offset` (zeros past their end).
    function word(uint256 offset) internal view returns (uint256 w) {
        assembly ("memory-safe") {
            extcodecopy(address(), 0x00, add(CODE, offset), 0x20)
            w := mload(0x00)
        }
    }

    /// @notice The `size`-byte unsigned number at `offset` of the running clone's arguments.
    function number(uint256 offset, uint256 size) internal view returns (uint256) {
        return word(offset) >> (256 - 8 * size);
    }

    function addressAt(uint256 offset) internal view returns (address) {
        return address(uint160(number(offset, 20)));
    }

    function flag(uint256 offset) internal view returns (bool) {
        return number(offset, 1) != 0;
    }

    function factory() internal view returns (address) {
        return addressAt(FACTORY);
    }

    function token() internal view returns (address) {
        return addressAt(TOKEN);
    }

    function quote() internal view returns (address) {
        return addressAt(QUOTE);
    }

    /// @notice A field of the launch's parameters (`P_…`, `size` bytes).
    function param(uint256 field, uint256 size) internal view returns (uint256) {
        return number(PARAMS + field, size);
    }

    /// @notice The launch's tax split.
    function taxSplit() internal view returns (TaxSplit memory t) {
        bytes memory b = _copy(PARAMS + P_TAX_SPLIT, 17);
        t.dividendBps = uint16(_at(b, 0, 2));
        t.burnBps = uint16(_at(b, 2, 2));
        t.liquidityBps = uint16(_at(b, 4, 2));
        t.projectBps = uint16(_at(b, 6, 2));
        t.minHoldingTokens = uint64(_at(b, 8, 8));
        t.dividendInToken = _at(b, 16, 1) != 0;
    }

    /// @notice The launch's 登阶门票 parameters.
    function stairParams() internal view returns (StairParams memory s) {
        bytes memory b = _copy(PARAMS + P_STAIR_PARAMS, 54);
        s.baseTickets = uint32(_at(b, 0, 4));
        s.poolQuotaBps = uint16(_at(b, 4, 2));
        s.startTicketPrice = _at(b, 6, 32);
        s.ticketsPerRound = uint32(_at(b, 38, 4));
        s.ticketPriceStepBps = uint16(_at(b, 42, 2));
        s.floorStepBps = uint16(_at(b, 44, 2));
        s.limitUpBps = uint16(_at(b, 46, 2));
        s.alphaBps = uint16(_at(b, 48, 2));
        s.walletCap = uint32(_at(b, 50, 4));
    }

    /// @notice The launch's warm-up.
    function warmup() internal view returns (WarmupParams memory w) {
        bytes memory b = _copy(PARAMS + P_WARMUP, 34);
        w.warmDays = uint16(_at(b, 0, 2));
        w.levels = uint8(_at(b, 2, 1));
        w.directPoints = uint32(_at(b, 3, 4));
        w.indirectPoints = uint32(_at(b, 7, 4));
        w.jitterBps = uint16(_at(b, 11, 2));
        w.pointValue = uint128(_at(b, 13, 16));
        w.bonusCapX = uint8(_at(b, 29, 1));
        w.inviteeBps = uint16(_at(b, 30, 2));
        w.maxWeightBps = uint16(_at(b, 32, 2));
    }

    /// @notice The launch's parameters, as `pack` wrote them.
    function params() internal view returns (LaunchParams memory p) {
        bytes memory b = _copy(PARAMS, PARAMS_LENGTH);
        p.treasuryWallet = address(uint160(_at(b, P_TREASURY_WALLET, 20)));
        p.openPriceE18 = _at(b, P_OPEN_PRICE, 32);
        p.durationDays = uint32(_at(b, P_DURATION_DAYS, 4));
        p.thresholdBps = uint16(_at(b, P_THRESHOLD_BPS, 2));
        p.treasuryBps = uint16(_at(b, P_TREASURY_BPS, 2));
        p.buyTaxBps = uint16(_at(b, P_BUY_TAX_BPS, 2));
        p.sellTaxBps = uint16(_at(b, P_SELL_TAX_BPS, 2));
        p.taxSplit = taxSplit();
        p.stair = _at(b, P_STAIR, 1) != 0;
        p.stairParams = stairParams();
        p.oversubscribe = _at(b, P_OVERSUBSCRIBE, 1) != 0;
        p.seedTarget = uint128(_at(b, P_SEED_TARGET, 16));
        p.capPerAddress = uint128(_at(b, P_CAP_PER_ADDRESS, 16));
        p.warmup = warmup();
        p.floor = FloorParams({
            enabled: _at(b, P_FLOOR, 1) != 0,
            profitTaxBps: uint16(_at(b, P_PROFIT_TAX_BPS, 2)),
            injectBps: uint16(_at(b, P_INJECT_BPS, 2))
        });
    }

    function _copy(uint256 offset, uint256 size) private view returns (bytes memory b) {
        b = new bytes(size);
        assembly ("memory-safe") {
            extcodecopy(address(), add(b, 0x20), add(CODE, offset), size)
        }
    }

    function _at(bytes memory b, uint256 offset, uint256 size) private pure returns (uint256 v) {
        assembly ("memory-safe") {
            v := shr(sub(256, mul(8, size)), mload(add(add(b, 0x20), offset)))
        }
    }
}
