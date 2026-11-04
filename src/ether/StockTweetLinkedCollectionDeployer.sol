// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import { CollectionParams } from "../Collection721.sol";
import { StockTweetLinkedCollection } from "./StockTweetLinkedCollection.sol";

/// Delegatecalled by the factory, keeping creation code outside its runtime-size budget.
library StockTweetLinkedCollectionDeployer {
    function deploy(
        CollectionParams memory np,
        address creator,
        uint32 creatorCap,
        string memory collectionURI,
        uint96 allocationBps,
        address converter
    ) external returns (address) {
        return address(
            new StockTweetLinkedCollection(
                np, creator, creatorCap, collectionURI, allocationBps, converter
            )
        );
    }
}
