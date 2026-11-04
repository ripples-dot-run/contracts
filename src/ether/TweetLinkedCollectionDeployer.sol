// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import { CollectionParams } from "../Collection721.sol";
import { TweetLinkedCollection } from "./TweetLinkedCollection.sol";

/// Delegatecalled by the factory, keeping creation code outside its runtime-size budget.
library TweetLinkedCollectionDeployer {
    function deploy(
        CollectionParams memory np,
        address creator,
        uint32 creatorCap,
        string memory collectionURI,
        uint96 allocationBps
    ) external returns (address) {
        return address(
            new TweetLinkedCollection(np, creator, creatorCap, collectionURI, allocationBps)
        );
    }
}
