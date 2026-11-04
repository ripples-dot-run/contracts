// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import { PoolId } from "v4-core/src/types/PoolId.sol";
import { PoolKey } from "v4-core/src/types/PoolKey.sol";

/// @notice The parts of Clanker v4 an Upwell buys through, from Clanker's published source
///         (github.com/clanker-devco/v4-contracts) and its Base deployment (factory
///         `0xE85A59c628F7d27878ACeB4bf3b35733630083a9`, read 2026-10-27).
interface IClankerFactory {
    struct DeploymentInfo {
        address token;
        address hook;
        address locker;
        address[] extensions;
    }

    /// Zero for a token the factory did not deploy.
    function tokenDeploymentInfo(address token) external view returns (DeploymentInfo memory);
}

/// The liquidity locker a Clanker launch is placed through. It keeps the launch's pool key.
interface IClankerLocker {
    struct TokenRewardInfo {
        address token;
        PoolKey poolKey;
        uint256 positionId;
        uint256 numPositions;
        uint16[] rewardBps;
        address[] rewardAdmins;
        address[] rewardRecipients;
    }

    function tokenRewards(address token) external view returns (TokenRewardInfo memory);
}

/// The views of a Clanker v2 hook (`ClankerHookV2`, static and dynamic fee alike).
interface IClankerHookV2 {
    function factory() external view returns (address);
    function weth() external view returns (address);
    function poolManager() external view returns (address);
    /// Set only by `initializePool`, the factory's path; a pool anyone opened has none.
    function locker(PoolId poolId) external view returns (address);
    function poolCreationTimestamp(PoolId poolId) external view returns (uint256);
    /// Stays true after the module's time is up until a swap switches it off.
    function mevModuleEnabled(PoolId poolId) external view returns (bool);
    function MAX_MEV_MODULE_DELAY() external view returns (uint256);
}

interface IWETH9Deposit {
    function deposit() external payable;
}
