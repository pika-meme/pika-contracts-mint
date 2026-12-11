// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import { Test } from "forge-std/Test.sol";
import { Clones } from "@openzeppelin/contracts/proxy/Clones.sol";
import { PikaMintArgs } from "../src/libraries/PikaMintArgs.sol";
import { LaunchParams, TaxSplit, StairParams, WarmupParams } from "../src/interfaces/IPikaMintLaunch.sol";
import { PikaMintSeed } from "../src/PikaMintSeed.sol";
import { PikaStairMint } from "../src/PikaStairMint.sol";
import { PikaMintTaxSplitter } from "../src/PikaMintTaxSplitter.sol";
import { PikaMintMarket } from "../src/PikaMintMarket.sol";
import { PikaMintTokenModule } from "../src/openfour/PikaMintTokenModule.sol";
import { ModuleEncodeSchema } from "openfour/libraries/OpenFourTypes.sol";

/// @dev Reads its own clone arguments the way the seed, ticket Mint and tax splitter do.
contract ArgsProbe {
    function head() external view returns (address, address, address) {
        return (PikaMintArgs.factory(), PikaMintArgs.token(), PikaMintArgs.quote());
    }

    function params() external view returns (LaunchParams memory) {
        return PikaMintArgs.params();
    }

    function taxSplit() external view returns (TaxSplit memory) {
        return PikaMintArgs.taxSplit();
    }

    function stairParams() external view returns (StairParams memory) {
        return PikaMintArgs.stairParams();
    }

    function warmup() external view returns (WarmupParams memory) {
        return PikaMintArgs.warmup();
    }

    function field(uint256 offset, uint256 size) external view returns (uint256) {
        return PikaMintArgs.param(offset, size);
    }

    function tail(uint256 size) external view returns (uint256) {
        return PikaMintArgs.number(PikaMintArgs.TAIL, size);
    }
}

/// @notice `PikaMintArgs` (2026-12-03): whatever the parameters, a clone reads back exactly what the factory packed.
contract PikaMintArgsTest is Test {
    ArgsProbe probe = new ArgsProbe();

    function test_packedLength() public pure {
        LaunchParams memory p;
        assertEq(PikaMintArgs.pack(p).length, PikaMintArgs.PARAMS_LENGTH);
    }

    function testFuzz_roundTrip(
        address factory,
        address token,
        address quote,
        LaunchParams memory p,
        uint64 extra
    ) public {
        address clone = Clones.cloneWithImmutableArgs(
            address(probe), PikaMintArgs.encode(factory, token, quote, p, abi.encodePacked(extra))
        );
        ArgsProbe c = ArgsProbe(clone);
        (address f, address t, address q) = c.head();
        assertEq(f, factory);
        assertEq(t, token);
        assertEq(q, quote);
        assertEq(abi.encode(c.params()), abi.encode(p));
        assertEq(abi.encode(c.taxSplit()), abi.encode(p.taxSplit));
        assertEq(abi.encode(c.stairParams()), abi.encode(p.stairParams));
        assertEq(c.field(PikaMintArgs.P_TREASURY_WALLET, 20), uint160(p.treasuryWallet));
        assertEq(c.field(PikaMintArgs.P_OPEN_PRICE, 32), p.openPriceE18);
        assertEq(c.field(PikaMintArgs.P_THRESHOLD_BPS, 2), p.thresholdBps);
        assertEq(c.field(PikaMintArgs.P_TREASURY_BPS, 2), p.treasuryBps);
        assertEq(c.field(PikaMintArgs.P_TAX_SPLIT + 8, 8), p.taxSplit.minHoldingTokens);
        assertEq(c.field(PikaMintArgs.P_TAX_SPLIT + 16, 1) != 0, p.taxSplit.dividendInToken);
        assertEq(c.field(PikaMintArgs.P_OVERSUBSCRIBE, 1) != 0, p.oversubscribe);
        // The ticket Mint's single-field reads (PikaStairMint's S_… offsets).
        assertEq(c.field(PikaMintArgs.P_STAIR_PARAMS + 0, 4), p.stairParams.baseTickets);
        assertEq(c.field(PikaMintArgs.P_STAIR_PARAMS + 4, 2), p.stairParams.poolQuotaBps);
        assertEq(c.field(PikaMintArgs.P_STAIR_PARAMS + 38, 4), p.stairParams.ticketsPerRound);
        assertEq(c.field(PikaMintArgs.P_STAIR_PARAMS + 42, 2), p.stairParams.ticketPriceStepBps);
        assertEq(c.field(PikaMintArgs.P_STAIR_PARAMS + 44, 2), p.stairParams.floorStepBps);
        assertEq(c.field(PikaMintArgs.P_STAIR_PARAMS + 48, 2), p.stairParams.alphaBps);
        assertEq(c.field(PikaMintArgs.P_STAIR_PARAMS + 50, 4), p.stairParams.walletCap);
        assertEq(abi.encode(c.warmup()), abi.encode(p.warmup));
        assertEq(c.field(PikaMintArgs.P_SEED_TARGET, 16), p.seedTarget);
        assertEq(c.field(PikaMintArgs.P_CAP_PER_ADDRESS, 16), p.capPerAddress);
        assertEq(c.field(PikaMintArgs.P_WARMUP + PikaMintArgs.W_DAYS, 2), p.warmup.warmDays);
        assertEq(c.field(PikaMintArgs.P_WARMUP + PikaMintArgs.W_BONUS_CAP_X, 1), p.warmup.bonusCapX);
        assertEq(c.field(PikaMintArgs.P_WARMUP + PikaMintArgs.W_MAX_WEIGHT_BPS, 2), p.warmup.maxWeightBps);
        assertEq(c.tail(8), extra);
    }

    /// @dev The seed, ticket Mint and tax splitter: their implementations refuse to start, a clone starts once and only
    ///      from the factory its arguments name.
    function test_initializeOnceByTheFactory() public {
        LaunchParams memory p;
        PikaMintMarket market = PikaMintMarket(address(0xbeef));
        address[3] memory impls =
            [address(new PikaMintSeed()), address(new PikaStairMint(market)), address(new PikaMintTaxSplitter(market))];
        for (uint256 i; i < 3; ++i) {
            vm.expectRevert();
            PikaMintSeed(impls[i]).initialize();
            address clone = Clones.cloneWithImmutableArgs(
                impls[i],
                PikaMintArgs.encode(address(this), address(1), address(2), p, abi.encodePacked(address(3), address(4)))
            );
            vm.prank(address(0xbad));
            vm.expectRevert();
            PikaMintSeed(clone).initialize();
            PikaMintSeed(clone).initialize();
            vm.expectRevert();
            PikaMintSeed(clone).initialize();
        }
    }
}

/// @notice The token module's published schema (`IOpenFourModuleSchema`): an integrator that encodes the listed fields
///         flat, in order, produces exactly the `abi.encode(LaunchParams)` the factory decodes (review 2026-12-05 L1:
///         the list ended before `oversubscribe`, a word short of what `abi.decode` needs).
contract PikaMintSchemaTest is Test {
    function testFuzz_schemaIsTheWholeLaunchParams(LaunchParams memory p) public {
        ModuleEncodeSchema memory schema = new PikaMintTokenModule(address(this), address(this)).moduleEncodeSchema();
        string[14] memory names = [
            "treasuryWallet", "openPriceE18", "durationDays", "thresholdBps", "treasuryBps", "buyTaxBps", "sellTaxBps",
            "taxSplit", "stair", "stairParams", "oversubscribe", "seedTarget", "capPerAddress", "warmup"
        ];
        string[14] memory types = [
            "address", "uint256", "uint32", "uint16", "uint16", "uint16", "uint16",
            "(uint16,uint16,uint16,uint16,uint64,bool)", "bool",
            "(uint32,uint16,uint256,uint32,uint16,uint16,uint16,uint16,uint32)", "bool", "uint128", "uint128",
            "(uint16,uint8,uint32,uint32,uint16,uint128,uint8,uint16,uint16)"
        ];
        assertEq(schema.params.length, 14);
        for (uint256 i; i < 14; i++) {
            assertEq(schema.params[i].name, names[i]);
            assertEq(schema.params[i].abiType, types[i]);
        }
        // The flat encoding of those eleven values, typed as the schema says.
        // (All static: two flat encodings concatenated are one.)
        bytes memory flat = bytes.concat(
            abi.encode(p.treasuryWallet, p.openPriceE18, p.durationDays, p.thresholdBps, p.treasuryBps, p.buyTaxBps),
            _rest(p)
        );
        assertEq(flat, abi.encode(p));
        assertEq(abi.encode(this.decode(flat)), abi.encode(p));
    }

    function _rest(LaunchParams memory p) private pure returns (bytes memory) {
        return abi.encode(
            p.sellTaxBps,
            p.taxSplit,
            p.stair,
            p.stairParams,
            p.oversubscribe,
            p.seedTarget,
            p.capPerAddress,
            p.warmup
        );
    }

    function decode(bytes calldata encoded) external pure returns (LaunchParams memory) {
        return abi.decode(encoded, (LaunchParams));
    }
}
