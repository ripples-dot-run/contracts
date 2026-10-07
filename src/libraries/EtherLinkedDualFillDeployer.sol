// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import { EtherLinkedDualFill } from "../ether/EtherLinkedDualFill.sol";
import { ILinkedDualFill } from "../interfaces/ILinkedDualFill.sol";

/// Holds `EtherLinkedDualFill`'s creation code so `EtherLinkedDualFillFactory` stays inside
/// EIP-170. An external library runs by `DELEGATECALL`, so the fill is created by the factory,
/// funded with its bond from the factory's balance, and its `FACTORY` is the factory's address.
library EtherLinkedDualFillDeployer {
    function deploy(ILinkedDualFill.Init memory init) external returns (address) {
        return address(new EtherLinkedDualFill{ value: init.feeBudget }(init));
    }
}
