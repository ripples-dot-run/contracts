// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import { CollectionParams } from "../Collection721.sol";
import { UpwellCollection } from "./UpwellCollection.sol";

/// @notice Deploys an Upwell. An external library called by `delegatecall`, as
///         `EtherCollectionDeployer` is, so the collection deploys from the factory and reads it
///         as its factory, and the factory carries none of the collection's creation code.
library UpwellCollectionDeployer {
    function deploy(
        CollectionParams memory p,
        address creator,
        address coin,
        address venue,
        uint96 buyBps,
        uint96 protocolFeeBps,
        address treasury,
        address platformSigner
    ) external returns (address collection) {
        return address(
            new UpwellCollection(
                p, creator, coin, venue, buyBps, protocolFeeBps, treasury, platformSigner
            )
        );
    }
}
