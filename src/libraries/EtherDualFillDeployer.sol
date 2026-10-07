// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import { EtherDualFill } from "../ether/EtherDualFill.sol";
import { IDualFill } from "../interfaces/IDualFill.sol";

/// @notice Deploys one side of a Dual Fill on the ether generation, with its bond as the
///         deployment's value. The fill's creation code lives here rather than in
///         `EtherDualFillFactory`, which would otherwise carry it and sit past the EIP-170 limit.
///         Called by `delegatecall`, so the fill deploys from the factory, is funded from the
///         factory's balance, and records the factory as `FACTORY`.
library EtherDualFillDeployer {
    function deploy(IDualFill.Init memory init) external returns (address) {
        return address(new EtherDualFill{ value: init.feeBudget }(init));
    }
}
