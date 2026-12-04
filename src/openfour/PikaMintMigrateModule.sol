// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { PikaMintModuleBase } from "./PikaMintModuleBase.sol";
import { IOpenFourMigrateModule } from "openfour/interfaces/IOpenFourMigrateModule.sol";
import { IOpenFourModuleSchema } from "openfour/interfaces/IOpenFourModuleSchema.sol";
import { IOpenFourVault } from "openfour/interfaces/IOpenFourVault.sol";
import { OpenFourTypes, ModuleEncodeSchema, ParamDescriptor } from "openfour/libraries/OpenFourTypes.sol";

interface IPikaMintFactoryLaunch {
    function createLaunch(address token) external returns (address seed);
}

/// @notice The Mint preset's OpenFour migrate module (design §14.2): migrates a launch on its very first buy — the
///         technical dust buy in its creation transaction — and hands the whole supply to the Mint factory, which
///         starts the seed phase. The Mint mode has no inner market (需求: 没有内盘).
/// @dev Core asks `evaluate` after every buy and runs `executeMigration` when it says yes: the first buy always
///      migrates. That buy priced on OpenFour's curve far below any Mint open price, so the migration refuses a raise
///      above `MAX_CREATION_RAISE` and Core reverts the whole buy with it (fork-tested 2026-11-26): a large creation
///      buy, or a bot's large first buy on a launch created without one, fails outright. It also refuses a buy that
///      took more than `MAX_CREATION_TOKENS` out of the supply, however the curve priced it (audit 2026-11-28, H-1;
///      the factory checks the curve's sizing at creation and what it receives here again). Migration data version 1
///      is `abi.encode(address seed)`. Built under OpenFour's compiler settings.
contract PikaMintMigrateModule is PikaMintModuleBase, IOpenFourMigrateModule, IOpenFourModuleSchema {
    uint8 public constant MIGRATED_DATA_VERSION = 1;
    /// @notice The most the migrating buy may raise: 0.0001 USDT (the server's creation buy is 0.00005).
    uint256 public constant MAX_CREATION_RAISE = 1e14;
    /// @notice The most the migrating buy may take out of the supply: 1,000 tokens (on the fixed curve 0.0001 USDT
    ///         buys about 31).
    uint256 public constant MAX_CREATION_TOKENS = 1_000e18;

    error CreationBuyTooLarge(uint256 raised);
    error CreationBuyTookTooMany(uint256 tokens);

    constructor(address factory_, address core_) PikaMintModuleBase(factory_, core_) { }

    /// @dev OpenFour's fee router is not needed: the migration charges nothing.
    function init(address token_, address core_, address, bytes calldata params, string calldata version) external {
        if (params.length != 0) revert InvalidModuleConfiguration();
        _bind(token_, core_, version);
    }

    function descriptor() external view returns (bytes8, string memory, string memory) {
        return _describe("module.migrate.pika_mint");
    }

    /// @notice Always empty: the migrate module takes no parameters.
    function getInitParams() external pure returns (bytes memory) {
        return "";
    }

    /// @notice Every buy migrates (only the first can: Core trades nothing afterwards).
    function evaluate(OpenFourTypes.MigrateContext calldata ctx)
        external
        view
        returns (OpenFourTypes.MigrateResult memory r)
    {
        _checkToken(ctx.token);
        r.canMigrate = true;
    }

    /// @notice Moves the vault's quote and tokens to the Mint factory and creates the launch there. Reverts (and Core
    ///         with it) when the buy raised more than `MAX_CREATION_RAISE` or left the vault short of the supply by
    ///         more than `MAX_CREATION_TOKENS`.
    function executeMigration(OpenFourTypes.MigrateHookContext calldata ctx, bytes calldata)
        external
        onlyCore
        returns (uint8 migratedDataVersion, bytes memory encodedMigratedData)
    {
        _checkToken(ctx.token);
        IOpenFourVault v = IOpenFourVault(ctx.vault);
        uint256 raised = v.totalRaised();
        if (raised > MAX_CREATION_RAISE || ctx.totalRaised > MAX_CREATION_RAISE) revert CreationBuyTooLarge(raised);
        uint256 quoteBalance = IERC20(v.quoteAsset()).balanceOf(ctx.vault);
        uint256 tokenBalance = IERC20(_token).balanceOf(ctx.vault);
        uint256 supply = IERC20(_token).totalSupply();
        if (tokenBalance + MAX_CREATION_TOKENS < supply) revert CreationBuyTookTooMany(supply - tokenBalance);
        if (quoteBalance != 0) v.transferQuoteForMigration(factory, quoteBalance);
        v.transferTokenForMigration(factory, tokenBalance);
        address seed = IPikaMintFactoryLaunch(factory).createLaunch(_token);
        return (MIGRATED_DATA_VERSION, abi.encode(seed));
    }

    function moduleEncodeSchema() external pure returns (ModuleEncodeSchema memory) {
        return ModuleEncodeSchema("migrate", 1, new ParamDescriptor[](0));
    }
}
