// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import { PoolId, PoolIdLibrary } from "v4-core/src/types/PoolId.sol";
import { PoolKey } from "v4-core/src/types/PoolKey.sol";
import { ILaunchHook } from "./hook/interfaces/ILaunchHook.sol";
import { TaxHolderDistributor } from "./TaxHolderDistributor.sol";

interface ITaxShareAdmission {
    function allowedLaunchpad(address) external view returns (bool);
    function PLATFORM_FEE_BPS() external view returns (uint16);
    function CREATOR_TAX_SHARE_VERSION() external view returns (uint256);
    function creatorTaxSharing(address) external view returns (address recipient, uint16 holderBps);
}

/// Prepares the holder-only recipient atomically before the admitted factory registers and
/// seeds its pool. Only one recipient can be prepared per token; the hook freezes its share.
contract TaxHolderDistributorFactory {
    using PoolIdLibrary for PoolKey;
    ILaunchHook public immutable HOOK;
    address public immutable PUBLISHER;
    uint64 public immutable FINALITY_DELAY;
    mapping(address token => address distributor) public distributorOf;
    mapping(address distributor => bool) public isDistributor;

    event DistributorCreated(
        address indexed token, address indexed quote, address indexed distributor, PoolId poolId
    );
    error InvalidConfiguration();
    error NotLaunchpad();
    error AlreadyPrepared();

    constructor(ILaunchHook hook, address publisher, uint64 finalityDelay) {
        if (address(hook).code.length == 0 || publisher == address(0) || finalityDelay == 0) {
            revert InvalidConfiguration();
        }
        if (
            ITaxShareAdmission(address(hook)).PLATFORM_FEE_BPS() != 100
                || ITaxShareAdmission(address(hook)).CREATOR_TAX_SHARE_VERSION() != 1
        ) revert InvalidConfiguration();
        HOOK = hook;
        PUBLISHER = publisher;
        FINALITY_DELAY = finalityDelay;
    }

    function createForLaunch(address token, address quote, address creator)
        external
        returns (address distributor)
    {
        if (!ITaxShareAdmission(address(HOOK)).allowedLaunchpad(msg.sender)) {
            revert NotLaunchpad();
        }
        if (creator == address(0)) revert InvalidConfiguration();
        if (distributorOf[token] != address(0)) revert AlreadyPrepared();
        PoolKey memory key = HOOK.poolKeyFor(token, quote);
        PoolId poolId = key.toId();
        distributor = address(
            new TaxHolderDistributor(
                HOOK, token, address(0), quote, poolId, PUBLISHER, FINALITY_DELAY
            )
        );
        distributorOf[token] = distributor;
        isDistributor[distributor] = true;
        emit DistributorCreated(token, quote, distributor, poolId);
    }

    function liveDistributorOf(address token) external view returns (address distributor) {
        (distributor,) = ITaxShareAdmission(address(HOOK)).creatorTaxSharing(token);
        if (!isDistributor[distributor] || distributorOf[token] != distributor) return address(0);
    }
}
