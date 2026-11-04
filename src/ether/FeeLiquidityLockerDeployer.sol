// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import { IPoolManager } from "v4-core/src/interfaces/IPoolManager.sol";
import { FeeLiquidityLocker } from "./FeeLiquidityLocker.sol";

/// @notice Deploys a fee-liquidity launch's locker. `EtherLockerDeployer` for
///         `FeeLiquidityLocker`: called by `delegatecall`, so the locker deploys from the factory
///         and reads it as its factory reference, and kept as its own library so no library
///         carries another's creation code.
library FeeLiquidityLockerDeployer {
    struct LockerParams {
        address hook;
        address token;
        address quote;
        address treasury;
        address creator;
        uint64 unlockAt;
    }

    function deployLocker(IPoolManager poolManager, LockerParams memory p)
        external
        returns (address locker)
    {
        return address(
            new FeeLiquidityLocker(
                poolManager,
                p.hook,
                address(this),
                p.token,
                p.quote,
                p.treasury,
                p.creator,
                p.unlockAt
            )
        );
    }
}
