// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import { CollectionParams } from "../Collection721.sol";
import { EtherCollection } from "./EtherCollection.sol";

/// @notice Deploys an ether-generation drop. `CollectionDeployer` for `EtherCollection`: an
///         external library called by `delegatecall`, so the collection deploys from the factory
///         and reads it as its factory reference, and the factory carries none of the
///         collection's creation code.
///
///         This library carries all of `EtherCollection`, so it, and not any factory, is where
///         EIP-170 bites. With the ERC-8426 pass extension the collection's creation code alone
///         is within a kilobyte of the limit, and the ordinary `new EtherCollection(...)` wrapper
///         (decode six arguments into memory, re-encode them behind the creation code) did not
///         fit beside it. The arguments of `deploy` are the collection's constructor arguments,
///         in the same order and of the same types, so their ABI encoding is the constructor's
///         encoding already: the library appends its own calldata, less the selector, to the
///         creation code and creates from that. The constructor decodes and validates exactly the
///         bytes `new` would have produced, a failed construction bubbles its revert data as `new`
///         does, and the function's ABI is unchanged, so every factory that links this library
///         calls it as before. `test/WalletPass.t.sol` holds the runtime under the limit.
library EtherCollectionDeployer {
    function deploy(CollectionParams calldata, address, uint96, address, address, address)
        external
        returns (address collection)
    {
        bytes memory code = abi.encodePacked(type(EtherCollection).creationCode, msg.data[4:]);
        assembly ("memory-safe") {
            collection := create(0, add(code, 32), mload(code))
            if iszero(collection) {
                returndatacopy(0, 0, returndatasize())
                revert(0, returndatasize())
            }
        }
    }
}
