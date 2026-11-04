// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import { FeeLiquidityLinkedDualFill } from "../ether/FeeLiquidityLinkedDualFill.sol";
import { IFeeLiquidityLinkedDualFill } from "../interfaces/IFeeLiquidityLinkedDualFill.sol";

/// Mirrors `EtherLinkedDualFillDeployer` for the fee-liquidity factory: holds
/// `FeeLiquidityLinkedDualFill`'s creation code so `FeeLiquidityLinkedDualFillFactory` stays inside
/// EIP-170. An external library runs by `DELEGATECALL`, so the fill is created by the factory,
/// funded with its bond from the factory's balance, and its `FACTORY` is the factory's address.
library FeeLiquidityLinkedDualFillDeployer {
    function deploy(IFeeLiquidityLinkedDualFill.Init memory init) external returns (address) {
        return address(new FeeLiquidityLinkedDualFill{ value: init.feeBudget }(init));
    }
}
