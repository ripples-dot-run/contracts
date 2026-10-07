// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import { PoolId } from "v4-core/src/types/PoolId.sol";
import { ILaunchHook, LaunchConfig } from "./hook/interfaces/ILaunchHook.sol";
import { SharedHolderDistributor } from "./SharedHolderDistributor.sol";

/// The one call the piece side needs from a launch's locker: the collection it was created with.
interface ISharedLinkedLocker {
    function linkedCollection() external view returns (address);
}

/// `HolderDistributorFactory` for distributors that keep a share: one publisher and one authentic
/// hook fixed here, and the launch's own people pick the share of the fee the holders get (1 to 100
/// percent) and where the rest goes when they prepare one. Creating a distributor does not route
/// fees: only the hook's current recipient can do that, and routing is the one-way step that fixes
/// everything.
///
/// Only the address the hook pays, or the launch's creator of record, may prepare. The first
/// factory let anyone prepare because it allowed one distributor per launch with fixed terms; here
/// a preparation names terms, and a stranger's could be routed by mistake. A launch may prepare
/// again while nothing is routed, to change its mind: the newest preparation is the one
/// `distributorOf` names, the one the hook pays is `liveDistributorOf`, and once the hook pays a
/// distributor of this factory no other can be prepared for that launch. `isDistributor` answers
/// for every one this factory ever made, routed or not.
contract SharedHolderDistributorFactory {
    uint16 public constant BPS = 10_000;

    ILaunchHook public immutable HOOK;
    address public immutable PUBLISHER;
    uint64 public immutable FINALITY_DELAY;

    mapping(address token => address distributor) public distributorOf;
    /// The same launch's distributor for its collection's holders, where it has a collection.
    mapping(address token => address distributor) public pieceDistributorOf;
    mapping(address distributor => bool) public isDistributor;

    event DistributorCreated(
        address indexed token, address indexed quote, address indexed distributor, PoolId poolId
    );
    event PieceDistributorCreated(
        address indexed token,
        address indexed collection,
        address indexed distributor,
        PoolId poolId
    );
    /// What a distributor was prepared with, beside the event every reader of the first factory
    /// already follows.
    event ShareSet(
        address indexed token, address indexed distributor, uint16 holderBps, address creatorPayee
    );

    error InvalidConfiguration();
    error UnknownLaunch();
    error NotLinked();
    error InvalidShare();
    /// Neither the address the hook pays nor the launch's creator of record.
    error NotLaunchCreator();
    /// The hook already pays a distributor of this factory for that launch; a second one would
    /// name a share the live one does not keep.
    error AlreadyRouted();

    constructor(ILaunchHook hook, address publisher, uint64 finalityDelay) {
        if (address(hook).code.length == 0 || publisher == address(0) || finalityDelay == 0) {
            revert InvalidConfiguration();
        }
        HOOK = hook;
        PUBLISHER = publisher;
        FINALITY_DELAY = finalityDelay;
    }

    /// @notice The whole creator fee to the coin's holders, paid out to nobody else: what the
    ///         first factory's `createFor` did.
    function createFor(address token) external returns (address distributor) {
        return _create(token, BPS, address(0), false);
    }

    /// @notice `holderBps` of the creator fee to the coin's holders, the rest owed to
    ///         `creatorPayee`, a wallet or a contract; the current recipient when zero.
    function createFor(address token, uint16 holderBps, address creatorPayee)
        external
        returns (address distributor)
    {
        return _create(token, holderBps, creatorPayee, false);
    }

    /// @notice The same, for the holders of the collection that funded this market.
    function createForPieces(address token) external returns (address distributor) {
        return _create(token, BPS, address(0), true);
    }

    function createForPieces(address token, uint16 holderBps, address creatorPayee)
        external
        returns (address distributor)
    {
        return _create(token, holderBps, creatorPayee, true);
    }

    /// The distributor of this factory the hook pays for `token`, or zero when the launch's fee
    /// goes elsewhere. `distributorOf` names the newest preparation, which is not always this one.
    function liveDistributorOf(address token) external view returns (address distributor) {
        distributor = HOOK.configOf(HOOK.poolIdOfToken(token)).creatorFeeRecipient;
        if (!isDistributor[distributor]) distributor = address(0);
    }

    function _create(address token, uint16 holderBps, address creatorPayee, bool pieces)
        private
        returns (address distributor)
    {
        if (holderBps == 0 || holderBps > BPS) revert InvalidShare();
        PoolId poolId = HOOK.poolIdOfToken(token);
        LaunchConfig memory config = HOOK.configOf(poolId);
        address recipient = config.creatorFeeRecipient;
        if (config.token != token || token == address(0) || recipient == address(0)) {
            revert UnknownLaunch();
        }
        // The creator of record may already pay a split or a treasury of their own, so both the
        // recipient and the creator count as the launch's own.
        if (msg.sender != recipient && msg.sender != config.creator) revert NotLaunchCreator();
        if (isDistributor[recipient]) revert AlreadyRouted();
        address subject = pieces ? _collectionOf(config.locker) : address(0);
        address payee = creatorPayee == address(0) ? recipient : creatorPayee;
        distributor = _deploy(token, subject, config.quote, poolId, holderBps, payee);
        isDistributor[distributor] = true;
        if (pieces) {
            pieceDistributorOf[token] = distributor;
            emit PieceDistributorCreated(token, subject, distributor, poolId);
        } else {
            distributorOf[token] = distributor;
            emit DistributorCreated(token, config.quote, distributor, poolId);
        }
        emit ShareSet(token, distributor, holderBps, payee);
    }

    /// The collection the launch's own locker names. A locker from before linked launches has no
    /// collection to name and no getter to say so.
    function _collectionOf(address locker) private view returns (address collection) {
        if (locker == address(0)) revert UnknownLaunch();
        (bool answered, bytes memory answer) =
            locker.staticcall(abi.encodeCall(ISharedLinkedLocker.linkedCollection, ()));
        if (!answered || answer.length < 32) revert NotLinked();
        collection = abi.decode(answer, (address));
        if (collection == address(0) || collection.code.length == 0) revert NotLinked();
    }

    function _deploy(
        address token,
        address subject,
        address quote,
        PoolId poolId,
        uint16 holderBps,
        address payee
    ) private returns (address) {
        return address(
            new SharedHolderDistributor(
                HOOK, token, subject, quote, poolId, PUBLISHER, FINALITY_DELAY, holderBps, payee
            )
        );
    }
}
