// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import { CollectionParams } from "../Collection721.sol";
import { DevBuyParams, LaunchParams, LinkedParams } from "../TokenLaunchFactory.sol";
import { EtherLaunchFactory } from "./EtherLaunchFactory.sol";
import { TweetLinkedCollectionDeployer } from "./TweetLinkedCollectionDeployer.sol";

/// A separately deployed factory generation. Existing factories and ordinary create methods
/// retain their behavior; the explicit tweet entrypoint binds immutable-art collection terms.
contract TweetLinkedLaunchFactory is EtherLaunchFactory {
    struct PendingTerms {
        uint32 creatorCap;
        uint96 allocationBps;
        string collectionURI;
    }
    PendingTerms private _pendingTerms;

    error UnsupportedTweetTerms();

    constructor(
        address poolManager,
        address treasury_,
        address platformSigner_,
        address owner_,
        uint96 creatorFeeShareBps_
    ) EtherLaunchFactory(poolManager, treasury_, platformSigner_, owner_, creatorFeeShareBps_) {
        nftProtocolFeeBps = 0;
    }

    /// All four contracts and their bindings either exist together or the transaction reverts.
    /// No mint or opening token buy is implicit. The creator may claim the separate free allowance.
    function createLinkedTweetLaunch(
        LaunchParams calldata tp,
        CollectionParams calldata np,
        LinkedParams calldata lp,
        uint32 maxCreatorMints,
        string calldata contractURI,
        bytes32 salt
    )
        external
        payable
        nonReentrant
        returns (address token, address locker, address collection, address vesting)
    {
        if (msg.value != launchFee) revert WrongPayment();
        // This immutable edition cannot be diluted by later waves. The default vest remains
        // wallet-based, while object-claim remains a supported explicit linked parameter.
        if (tp.quote != address(0) || lp.wavesOpen || nftProtocolFeeBps != 0) {
            revert UnsupportedTweetTerms();
        }
        _pendingTerms = PendingTerms(maxCreatorMints, lp.nftAllocationBps, contractURI);
        DevBuyParams memory none;
        (token, locker, collection, vesting) = _deployLinked(msg.sender, tp, np, lp, none, salt);
        delete _pendingTerms;
    }

    function _deployCollection(CollectionParams calldata np, address creator, address quote)
        internal
        override
        returns (address)
    {
        if (_pendingTerms.allocationBps == 0) return super._deployCollection(np, creator, quote);
        return TweetLinkedCollectionDeployer.deploy(
            np,
            creator,
            _pendingTerms.creatorCap,
            _pendingTerms.collectionURI,
            _pendingTerms.allocationBps
        );
    }
}
