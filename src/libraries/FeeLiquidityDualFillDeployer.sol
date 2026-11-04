// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import { FeeLiquidityDualFill } from "../ether/FeeLiquidityDualFill.sol";
import { IFeeLiquidityDualFill } from "../interfaces/IFeeLiquidityDualFill.sol";

/// @notice Mirrors `EtherDualFillDeployer` for the fee-liquidity factory: deploys one side of a
///         Dual Fill with its bond as the deployment's value. The fill's creation code lives here
///         rather than in `FeeLiquidityDualFillFactory`, which would otherwise carry it and sit
///         past the EIP-170 limit. Called by `delegatecall`, so the fill deploys from the factory,
///         is funded from the factory's balance, and records the factory as `FACTORY`.
library FeeLiquidityDualFillDeployer {
    function deploy(IFeeLiquidityDualFill.Init memory init) external returns (address) {
        return address(new FeeLiquidityDualFill{ value: init.feeBudget }(init));
    }
}
