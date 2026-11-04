// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import { IPoolManager } from "v4-core/src/interfaces/IPoolManager.sol";

/// @notice The canonical Uniswap v4 PositionManager methods used by a launch.
/// @dev Kept ABI-only: the deployed manager is not recompiled or replaced by Ripples.
interface ILaunchPositionManager {
    function poolManager() external view returns (IPoolManager);
    function msgSender() external view returns (address);
    function nextTokenId() external view returns (uint256);
    function ownerOf(uint256 tokenId) external view returns (address);
    function getPositionLiquidity(uint256 tokenId) external view returns (uint128);
    function modifyLiquiditiesWithoutUnlock(bytes calldata actions, bytes[] calldata params)
        external
        payable;
}

/// @notice Configured once on a new hook, before its first pool is registered.
interface ILaunchPositionManagerConfig {
    function POSITION_MANAGER() external view returns (address);
}
