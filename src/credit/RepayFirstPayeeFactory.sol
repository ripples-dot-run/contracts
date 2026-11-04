// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import { Clones } from "@openzeppelin/contracts/proxy/Clones.sol";
import { IERC721 } from "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import { RepayFirstPayee } from "./RepayFirstPayee.sol";

/// One `RepayFirstPayee` per ERC-8004 agent, at an address known before the payee exists, so a
/// launch can name it as its creator recipient in the same batch that creates it. Every payee this
/// factory makes pays the same creditor first.
///
/// Ownerless and without settings. The implementation is deployed by the constructor, and every
/// payee is a clone of it that carries the registry, the agent, the creditor, WETH and the
/// registry's ERC-8217 adapter in its own bytecode.
contract RepayFirstPayeeFactory {
    address public immutable IMPLEMENTATION;
    address public immutable REGISTRY;
    address public immutable CREDITOR;
    address public immutable WETH;
    /// The ERC-8217 adapter that owns every NFT-bound agent on `REGISTRY`, or zero for none.
    address public immutable ADAPTER;

    event PayeeCreated(uint256 indexed agentId, address indexed creditor, address payee);

    /// The registry names no owner for this agent, so a payee could never forward to anyone.
    error NoOwner();
    /// The agent is owned by the ERC-8217 adapter. Its holder could not be paid from a payee, and
    /// the lenders this payee serves cannot lend to it.
    error BoundAgent();

    constructor(address registry, address creditor, address weth, address adapter) {
        REGISTRY = registry;
        CREDITOR = creditor;
        WETH = weth;
        ADAPTER = adapter;
        IMPLEMENTATION = address(new RepayFirstPayee());
    }

    /// @notice Where the payee for `agentId` is, or will be once it is created.
    function payeeOf(uint256 agentId) public view returns (address) {
        return Clones.predictDeterministicAddressWithImmutableArgs(
            IMPLEMENTATION, _argsOf(agentId), bytes32(0)
        );
    }

    /// @notice The payee for `agentId`, created if it does not exist yet. Open to anyone, and a
    ///         second call returns the payee the first one made.
    function create(uint256 agentId) external returns (address payee) {
        payee = payeeOf(agentId);
        if (payee.code.length != 0) return payee;
        address owner;
        try IERC721(REGISTRY).ownerOf(agentId) returns (address o) {
            owner = o;
        } catch {
            revert NoOwner();
        }
        if (owner == address(0)) revert NoOwner();
        if (owner == ADAPTER) revert BoundAgent();
        // The arguments are in the clone's code, so the code alone keys the address.
        Clones.cloneDeterministicWithImmutableArgs(IMPLEMENTATION, _argsOf(agentId), bytes32(0));
        emit PayeeCreated(agentId, CREDITOR, payee);
    }

    function _argsOf(uint256 agentId) private view returns (bytes memory) {
        return abi.encode(REGISTRY, agentId, CREDITOR, WETH, ADAPTER);
    }
}
