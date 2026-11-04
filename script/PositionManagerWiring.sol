// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

interface IPositionManagerHookWiring {
    function POSITION_MANAGER() external view returns (address);
    function setPositionManager(address manager) external;
    function owner() external view returns (address);
}

interface IPositionManagerBinding {
    function poolManager() external view returns (address);
}

/// Robinhood releases must use the canonical NFT position representation. An old hook cannot
/// be upgraded in place: its missing getter deliberately fails this guard rather than allowing
/// a new factory to launch another generation of raw permanent PoolManager positions.
library PositionManagerWiring {
    address internal constant ROBINHOOD_POSITION_MANAGER =
        0x58daec3116aae6D93017bAAea7749052E8a04fA7;

    error PositionManagerHookRequired(address hook);
    error PositionManagerConfigurationRequired(address hook, address owner);
    error PositionManagerMismatch(address actual, address expected);
    error PositionManagerPoolMismatch(address actual, address expected);

    function requiredManager() internal view returns (address) {
        return
            block.chainid == 4663 || block.chainid == 46630
                ? ROBINHOOD_POSITION_MANAGER
                : address(0);
    }

    /// Call inside the script's broadcast, before admitting a factory. A Safe-owned hook must
    /// already have executed its one-shot configuration; scripts never impersonate its owner.
    function configure(address hook, address poolManager, address broadcaster) internal {
        address expected = requiredManager();
        if (expected == address(0)) return;
        address current = configuredManager(hook);
        if (current == address(0)) {
            address owner = IPositionManagerHookWiring(hook).owner();
            if (owner != broadcaster) revert PositionManagerConfigurationRequired(hook, owner);
            _checkManager(expected, poolManager);
            IPositionManagerHookWiring(hook).setPositionManager(expected);
        }
        requireConfigured(hook, poolManager);
    }

    function requireConfigured(address hook, address poolManager) internal view {
        address expected = requiredManager();
        if (expected == address(0)) return;
        address actual = configuredManager(hook);
        if (actual != expected) revert PositionManagerMismatch(actual, expected);
        _checkManager(actual, poolManager);
    }

    function configuredManager(address hook) internal view returns (address result) {
        (bool ok, bytes memory data) =
            hook.staticcall(abi.encodeCall(IPositionManagerHookWiring.POSITION_MANAGER, ()));
        if (!ok || data.length != 32) revert PositionManagerHookRequired(hook);
        result = abi.decode(data, (address));
    }

    function _checkManager(address manager, address expectedPoolManager) private view {
        if (manager.code.length == 0) revert PositionManagerMismatch(address(0), manager);
        address actual = IPositionManagerBinding(manager).poolManager();
        if (actual != expectedPoolManager) {
            revert PositionManagerPoolMismatch(actual, expectedPoolManager);
        }
    }
}
