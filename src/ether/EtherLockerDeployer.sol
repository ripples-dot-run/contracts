// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import { IPoolManager } from "v4-core/src/interfaces/IPoolManager.sol";
import { EtherLocker } from "./EtherLocker.sol";

/// @notice Deploys an ether-generation launch's locker. `LockerDeployer` for `EtherLocker`:
///         called by `delegatecall`, so the locker deploys from the factory and reads it as its
///         factory reference, and kept as its own library so no library carries another's
///         creation code.
library EtherLockerDeployer {
    struct LockerParams {
        address hook;
        address token;
        address quote;
        address treasury;
        address creator;
        uint96 creatorFeeBps;
        uint64 unlockAt;
    }

    function deployLocker(IPoolManager poolManager, LockerParams memory p)
        external
        returns (address locker)
    {
        return address(
            new EtherLocker(
                poolManager,
                p.hook,
                address(this),
                p.token,
                p.quote,
                p.treasury,
                p.creator,
                p.creatorFeeBps,
                p.unlockAt
            )
        );
    }
}
