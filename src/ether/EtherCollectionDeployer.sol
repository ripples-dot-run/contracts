// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import { CollectionParams } from "../Collection721.sol";
import { EtherCollection } from "./EtherCollection.sol";

/// @notice Deploys an ether-generation drop. `CollectionDeployer` for `EtherCollection`: an
///         external library called by `delegatecall`, so the collection deploys from the factory
///         and reads it as its factory reference, and the factory carries none of the
///         collection's creation code.
library EtherCollectionDeployer {
    function deploy(
        CollectionParams memory np,
        address creator,
        uint96 protocolFeeBps,
        address quote,
        address treasury,
        address platformSigner
    ) external returns (address collection) {
        return address(
            new EtherCollection(np, creator, protocolFeeBps, quote, treasury, platformSigner)
        );
    }
}
