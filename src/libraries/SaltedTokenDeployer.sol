// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import { AgentToken } from "../AgentToken.sol";

/// @notice `TokenDeployer` with a salt, so a launch's ERC-20 can sit at an address its creator
///         mined. Called by `delegatecall` from the factory: the CREATE2 deployer is the factory,
///         and the token lands at `keccak256(0xff, factory, salt, initCodeHash(args))`. A zero
///         salt is the plain CREATE every earlier factory used.
///
///         The token's constructor arguments arrive already encoded, so the bytes deployed and
///         the bytes a salt is mined against are built by the same code. `TokenDeployer` stays as
///         it was: the factories already deployed link it, and their verified sources build it.
library SaltedTokenDeployer {
    /// The create returned no address and no reason: a CREATE2 address already in use, which a
    /// salt reused for the same launch would ask for.
    error TokenNotDeployed();

    /// @param salt Zero for CREATE; anything else is the CREATE2 salt as the factory derived it.
    /// @param args `abi.encode` of `AgentToken`'s constructor arguments, in order.
    function deployToken(bytes32 salt, bytes memory args) external returns (address token) {
        bytes memory code = abi.encodePacked(type(AgentToken).creationCode, args);
        assembly ("memory-safe") {
            switch salt
            case 0 { token := create(0, add(code, 0x20), mload(code)) }
            default { token := create2(0, add(code, 0x20), mload(code), salt) }
        }
        if (token == address(0)) {
            assembly ("memory-safe") {
                if returndatasize() {
                    let reason := mload(0x40)
                    returndatacopy(reason, 0, returndatasize())
                    revert(reason, returndatasize())
                }
            }
            revert TokenNotDeployed();
        }
    }

    /// @notice What a salt is mined against: the token's creation code with its arguments.
    function initCodeHash(bytes memory args) external pure returns (bytes32) {
        return keccak256(abi.encodePacked(type(AgentToken).creationCode, args));
    }
}
