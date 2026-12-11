// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { PikaMintModuleBase } from "./PikaMintModuleBase.sol";
import { PikaCodeBlob } from "pika/pika-launch/libraries/PikaCodeBlob.sol";
import { IOpenFourTokenModule } from "openfour/interfaces/IOpenFourTokenModule.sol";
import { IOpenFourModuleSchema } from "openfour/interfaces/IOpenFourModuleSchema.sol";
import { OpenFourToken } from "openfour/token/OpenFourToken.sol";
import { OpenFourTypes, ModuleEncodeSchema, ParamDescriptor } from "openfour/libraries/OpenFourTypes.sol";

/// @notice The Mint preset's OpenFour token module: initializes the cloned `PikaMintToken` with OpenFour's module
///         wiring and keeps the launch's Mint parameters (`tokenParams` = `abi.encode(LaunchParams)`, checked by the
///         Mint factory as the preset's validator), which the factory reads when the launch migrates.
/// @dev As Pika's `PikaTokenModule`: Core's create deployer calls `createToken` once per launch on a fresh BeaconProxy;
///      the parameters are kept as a data contract's code (`PikaCodeBlob`). The token never calls this module after
///      its creation, so an upgrade of the module cannot change a launch's behaviour.
contract PikaMintTokenModule is PikaMintModuleBase, IOpenFourTokenModule, IOpenFourModuleSchema {
    /// @dev The data contract holding `tokenParams`.
    address private _params;

    constructor(address factory_, address core_) PikaMintModuleBase(factory_, core_) { }

    function descriptor() external view returns (bytes8, string memory, string memory) {
        return _describe("module.token.pika_mint");
    }

    /// @notice The launch's `abi.encode(LaunchParams)`.
    function getInitParams() external view returns (bytes memory) {
        return PikaCodeBlob.read(_params);
    }

    /// @dev Like OpenFour's `StandardTokenModule`, nothing gates the caller: Core creates the instance and calls it in
    ///      one transaction, and the instance initializes once.
    function createToken(
        address creator,
        address token_,
        address vault,
        address curveModule,
        address tradeModule,
        address migrateModule,
        address customDataModule,
        OpenFourTypes.TokenCreateParams calldata p,
        string calldata tokenImplVersion,
        string calldata tokenModuleVersion
    ) external returns (uint256, string memory, string memory) {
        if (bytes(p.name).length == 0 || bytes(p.symbol).length == 0 || p.tokenParams.length == 0) {
            revert InvalidModuleConfiguration();
        }
        _start(token_, tokenModuleVersion);
        _params = PikaCodeBlob.write(p.tokenParams);
        OpenFourToken.InitArgs memory a;
        a.requestId = p.requestId;
        a.name = p.name;
        a.symbol = p.symbol;
        a.vault = vault;
        a.maxSupply = p.maxSupply;
        a.tokenUri = p.tokenUri;
        a.curveModule = curveModule;
        a.tradeModule = tradeModule;
        a.migrateModule = migrateModule;
        a.tokenModule = address(this);
        a.customDataModule = customDataModule;
        a.creator = creator;
        a.quoteAsset = p.quoteAsset;
        a.tokenParams = p.tokenParams;
        a.tokenImplVersion = tokenImplVersion;
        OpenFourToken(token_).initialize(a);
        return (p.maxSupply, p.name, p.symbol);
    }

    /// @notice `tokenParams` is `abi.encode(LaunchParams)` (all fields static, so a flat encoding of these fields in
    ///         this order is the same bytes). Ranges are the Mint factory's (需求 3.11.1 参数总表).
    function moduleEncodeSchema() external pure returns (ModuleEncodeSchema memory) {
        ParamDescriptor[] memory p = new ParamDescriptor[](14);
        p[0] = ParamDescriptor("treasuryWallet", "address", 0, false, "Treasury wallet", "", "Receives 80% of the treasury share and the project tax share", "", "");
        p[1] = ParamDescriptor(
            "openPriceE18", "uint256", 18, false, "Open price (USDT per token)", "0.001", "", "0.0001", "1000"
        );
        p[2] = ParamDescriptor("durationDays", "uint32", 0, false, "Seed days", "7", "3, 5, 7 or 14", "3", "14");
        p[3] = ParamDescriptor("thresholdBps", "uint16", 0, false, "Threshold (bps)", "3000", "step 500", "3000", "10000");
        p[4] = ParamDescriptor("treasuryBps", "uint16", 0, false, "Treasury share (bps)", "2000", "", "0", "3000");
        p[5] = ParamDescriptor("buyTaxBps", "uint16", 0, false, "Buy tax (bps)", "100", "", "0", "500");
        p[6] = ParamDescriptor("sellTaxBps", "uint16", 0, false, "Sell tax (bps)", "200", "", "0", "500");
        p[7] = ParamDescriptor(
            "taxSplit",
            "(uint16,uint16,uint16,uint16,uint64,bool)",
            0,
            false,
            "Tax split",
            "(0,5000,0,5000,0,false)",
            "dividend, burn, liquidity, project (bps, sum 10000), min holding (whole tokens), dividends in the token",
            "",
            ""
        );
        p[8] = ParamDescriptor("stair", "bool", 0, false, "Stair tickets", "true", "", "", "");
        p[9] = ParamDescriptor(
            "stairParams",
            "(uint32,uint16,uint256,uint32,uint16,uint16,uint16,uint16,uint32)",
            0,
            false,
            "Stair parameters",
            "(30,500,10000000000000000000,1500,1000,500,1500,3000,100)",
            "base tickets, pool quota, ticket price, tickets per round, ticket step, floor step, limit, alpha, cap",
            "",
            ""
        );
        p[10] = ParamDescriptor(
            "oversubscribe",
            "bool",
            0,
            false,
            "Allow oversubscription",
            "false",
            "false: first come, first served; true: no total cap, filled pro rata (weighted by warm-up points) at the deadline",
            "",
            ""
        );
        p[11] = ParamDescriptor("seedTarget", "uint128", 18, false, "Seed target (USDT)", "10000", "", "1000", "1000000");
        p[12] = ParamDescriptor(
            "capPerAddress", "uint128", 18, false, "Base cap per address (USDT)", "100", "at most 5% of the target", "10", ""
        );
        p[13] = ParamDescriptor(
            "warmup",
            "(uint16,uint8,uint32,uint32,uint16,uint128,uint8,uint16,uint16)",
            0,
            false,
            "Warm-up",
            "(0,0,0,0,0,0,0,0,0)",
            "days (0 none, 1-90), levels, direct points, indirect points, jitter bps, USDT wei per point, bonus cap x, invitee bps, max weight bps",
            "",
            ""
        );
        return ModuleEncodeSchema("token", 1, p);
    }
}
