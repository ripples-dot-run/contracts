// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import { IERC165 } from "@openzeppelin/contracts/utils/introspection/IERC165.sol";
import { IPoolManager } from "v4-core/src/interfaces/IPoolManager.sol";
import { Position } from "v4-core/src/libraries/Position.sol";
import { StateLibrary } from "v4-core/src/libraries/StateLibrary.sol";
import { PoolId } from "v4-core/src/types/PoolId.sol";
import { PoolKey } from "v4-core/src/types/PoolKey.sol";
import { ILiquidityLocks } from "./interfaces/ILiquidityLocks.sol";

/// What this adapter reads off a Ripples launch locker (`LPLocker`, or `EtherLocker` on the ether
/// generation). Every locker deployed on Robinhood Chain answers all of it but the last two, which
/// only lockers built from 2026-10-11 on carry.
interface IRipplesLocker {
    function FACTORY() external view returns (address);
    function POOL_MANAGER() external view returns (IPoolManager);
    function poolId() external view returns (bytes32);
    function settled() external view returns (bool);
    function UNLOCK_AT() external view returns (uint64);
    function liquidity() external view returns (uint128);
    function tickLower() external view returns (int24);
    function tickUpper() external view returns (int24);
    function collectFees() external returns (uint256 amount0, uint256 amount1);
    function POSITION_MANAGER() external view returns (address);
    function positionTokenId() external view returns (uint256);
}

/// The one question every Ripples launch factory answers about a locker: did it deploy it.
interface IRipplesLaunchFactory {
    function isFromFactory(address locker) external view returns (bool);
}

/// The canonical v4 PositionManager, as far as a permanent position minted by a locker is read.
interface IPermanentPositionManager {
    function ownerOf(uint256 tokenId) external view returns (address);
    function getPositionLiquidity(uint256 tokenId) external view returns (uint128);
    function getPoolAndPositionInfo(uint256 tokenId)
        external
        view
        returns (PoolKey memory key, uint256 info);
}

/// The liquidity of graduated Ripples launches, reported as ERC-8463 locks.
///
/// A Ripples launch's locker opens its pool, holds the curve position while the launch trades and,
/// at graduation, replaces it with a permanent full-range position. From then on nothing can take
/// that liquidity out: the locker has no withdrawal, its `UNLOCK_AT` is `type(uint64).max`, and the
/// hook refuses every removal from the pool for good. This contract holds nothing and moves
/// nothing. It reads those positions and reports them in the ERC's shape, so a scanner that reads
/// one conforming locker reads every Ripples launch without integrating the lockers one by one.
///
/// **One lock per graduated launch.** A lock's id is its locker's address as a number,
/// `uint256(uint160(locker))`. Anyone may call `index(locker)`: it checks that one of the factories
/// fixed at construction deployed the locker and that its graduation has settled, reads the
/// position, and emits `LiquidityLockCreated` once. Launches that graduated before this contract
/// existed are reported the same way.
///
/// **Before graduation there is no lock.** The launch's liquidity is then the bonding curve: a
/// bounded position the locker opened at launch, which the hook lets nobody remove but the locker,
/// and the locker only whole, inside the graduation settlement. Nobody can withdraw it. But the
/// settlement replaces it with a position of a different range and liquidity, burns the supply the
/// new position does not need, and credits the quote it cannot pair to the treasury. The curve
/// position keeps neither its amount nor all of its value in the pool, which the ERC asks of a
/// lock, so `index` refuses a locker until its graduation has settled, and a pool still on its
/// curve reports no locked liquidity.
///
/// **The fields.**
/// - `pool` is the locker's PoolManager and `poolId` its pool id, read from the locker, which the
///   factory vouches for, and checked against the position the PoolManager records.
/// - On every locker deployed on Robinhood Chain the permanent position is held directly: the
///   locker owns it in the PoolManager, full range, salt zero. `position` is then the locker and
///   `positionId` is the PoolManager's own key for it,
///   `keccak256(abi.encodePacked(locker, tickLower, tickUpper, bytes32(0)))`. A locker built with a
///   PositionManager mints the position as an ERC-721 straight to the burn address; there
///   `position` is the PositionManager and `positionId` the token id.
/// - `amount` is the position's liquidity, which `index` requires the PoolManager or the
///   PositionManager to report exactly. The hook admits no other liquidity in a Ripples pool, so
///   it never changes.
/// - `unlockAt` is `type(uint64).max`. Every locker these factories deploy is permanent, and
///   `index` refuses one that is not.
/// - `beneficiary` is the burn address, `0x…dEaD`. A permanent lock is never released, so no
///   account will ever receive the liquidity; the ERC requires a non-zero beneficiary, and this is
///   the address the launch burns its unsold supply to.
/// - `feeRecipient` is the account the position's fees would be paid to: the locker, for a direct
///   position, whose own `collectFees` divides them between the creator and the treasury; the
///   burn address, for a position NFT, since the NFT's owner is who a PositionManager pays.
///
/// **Where this differs from the ERC.** The ERC asks a locker to own the positions it reports.
/// This contract owns none: the lockers do, and `address(uint160(lockId))` names the one to check.
/// A reader's holding check is
/// `StateLibrary.getPositionLiquidity(IPoolManager(pool), PoolId.wrap(poolId), bytes32(positionId))`
/// at least `amount` for a direct position, and `ownerOf(positionId) == beneficiary` for an NFT.
/// Extending and releasing always revert, since every lock is permanent. Fee collection is
/// described at `collectLiquidityLockFees`.
///
/// No owner, no upgrade, nothing configurable after deployment. The factory list is fixed in the
/// constructor; a factory deployed later needs a new adapter.
contract RipplesLiquidityLocks is ILiquidityLocks, IERC165 {
    using StateLibrary for IPoolManager;

    /// Where a launch burns the supply it never sold, and the owner a permanent position NFT is
    /// minted to. Nobody holds its key.
    address public constant BURN_SINK = 0x000000000000000000000000000000000000dEaD;
    uint64 internal constant PERMANENT = type(uint64).max;

    address[] private _factories;
    /// Whether `factory` is one of the launch factories fixed at construction.
    mapping(address factory => bool) public isRipplesFactory;

    mapping(uint256 lockId => LiquidityLock) private _locks;
    /// Keyed by `keccak256(abi.encode(pool, poolId))`.
    mapping(bytes32 pool => uint256[] lockIds) private _poolLocks;
    /// The running sum of `amount` over a pool's locks. All of them are permanent and none is ever
    /// released, so the sum only grows and the timed side is always empty.
    mapping(bytes32 pool => uint256 amount) private _permanent;

    error NoFactories();
    error NotAContract(address account);
    error DuplicateFactory(address factory);
    error UnknownLock(uint256 lockId);
    error AlreadyIndexed(address locker);
    /// The address was not deployed by any of this contract's factories.
    error NotRipplesLocker(address locker);
    /// The locker's graduation has not settled, so its liquidity is still the curve.
    error NotGraduated(address locker);
    error NotPermanent(address locker);
    /// The locker's figures disagree with the position the PoolManager or PositionManager records.
    error PositionMismatch(address locker);
    error LockIsPermanent(uint256 lockId);
    /// The position is an NFT owned by the burn address, whose fees nobody can collect.
    error FeesNotCollectable(uint256 lockId);

    constructor(address[] memory factories_) {
        if (factories_.length == 0) revert NoFactories();
        for (uint256 i; i < factories_.length; ++i) {
            address factory = factories_[i];
            if (factory.code.length == 0) revert NotAContract(factory);
            if (isRipplesFactory[factory]) revert DuplicateFactory(factory);
            isRipplesFactory[factory] = true;
            _factories.push(factory);
        }
    }

    /// Every launch factory whose lockers this contract reports, in the order it was given.
    function factories() external view returns (address[] memory) {
        return _factories;
    }

    /// @notice Report a graduated launch's permanent liquidity as a lock, once. Anyone may call it;
    ///         what it records is read from the locker, its factory and the PoolManager, never
    ///         taken from the caller.
    /// @return lockId `uint256(uint160(locker))`.
    function index(address locker) external returns (uint256 lockId) {
        lockId = uint256(uint160(locker));
        if (_locks[lockId].pool != address(0)) revert AlreadyIndexed(locker);

        IRipplesLocker source = IRipplesLocker(locker);
        address factory = source.FACTORY();
        if (!isRipplesFactory[factory] || !IRipplesLaunchFactory(factory).isFromFactory(locker)) {
            revert NotRipplesLocker(locker);
        }
        if (!source.settled()) revert NotGraduated(locker);
        if (source.UNLOCK_AT() != PERMANENT) revert NotPermanent(locker);

        IPoolManager manager = source.POOL_MANAGER();
        bytes32 poolId = source.poolId();
        uint128 amount = source.liquidity();
        if (amount == 0) revert PositionMismatch(locker);
        (address position, uint256 positionId, address feeRecipient) =
            _permanentPosition(source, manager, poolId, amount);

        LiquidityLock memory lock = LiquidityLock({
            pool: address(manager),
            poolId: poolId,
            position: position,
            positionId: positionId,
            amount: amount,
            unlockAt: PERMANENT,
            beneficiary: BURN_SINK,
            feeRecipient: feeRecipient
        });
        _locks[lockId] = lock;
        bytes32 key = _poolKey(address(manager), poolId);
        _poolLocks[key].push(lockId);
        _permanent[key] += amount;

        emit LiquidityLockCreated(
            lockId,
            lock.pool,
            lock.poolId,
            lock.position,
            lock.positionId,
            lock.amount,
            lock.unlockAt,
            lock.beneficiary,
            lock.feeRecipient
        );
    }

    /// The permanent position, checked against the contract that records it. Lockers deployed
    /// before PositionManager custody have no `POSITION_MANAGER` at all, and the call reverts with
    /// no data, which is the direct position.
    function _permanentPosition(
        IRipplesLocker source,
        IPoolManager manager,
        bytes32 poolId,
        uint128 amount
    ) private view returns (address position, uint256 positionId, address feeRecipient) {
        address positionManager;
        try source.POSITION_MANAGER() returns (address configured) {
            positionManager = configured;
        } catch { }

        if (positionManager == address(0)) {
            bytes32 key = Position.calculatePositionKey(
                address(source), source.tickLower(), source.tickUpper(), bytes32(0)
            );
            if (manager.getPositionLiquidity(PoolId.wrap(poolId), key) != amount) {
                revert PositionMismatch(address(source));
            }
            return (address(source), uint256(key), address(source));
        }

        IPermanentPositionManager nft = IPermanentPositionManager(positionManager);
        uint256 tokenId = source.positionTokenId();
        (PoolKey memory poolKey,) = nft.getPoolAndPositionInfo(tokenId);
        if (
            tokenId == 0 || PoolId.unwrap(poolKey.toId()) != poolId
                || nft.ownerOf(tokenId) != BURN_SINK || nft.getPositionLiquidity(tokenId) != amount
        ) revert PositionMismatch(address(source));
        return (positionManager, tokenId, BURN_SINK);
    }

    /// @inheritdoc ILiquidityLocks
    function getLiquidityLock(uint256 lockId) external view returns (LiquidityLock memory) {
        return _lock(lockId);
    }

    /// @inheritdoc ILiquidityLocks
    function liquidityLocksOfPool(address pool, bytes32 poolId, uint256 start, uint256 limit)
        external
        view
        returns (uint256[] memory ids)
    {
        uint256[] storage all = _poolLocks[_poolKey(pool, poolId)];
        uint256 length = all.length;
        if (start >= length) return new uint256[](0);
        uint256 end = limit < length - start ? start + limit : length;
        ids = new uint256[](end - start);
        for (uint256 i = start; i < end; ++i) {
            ids[i - start] = all[i];
        }
    }

    /// @inheritdoc ILiquidityLocks
    /// @dev One storage read. Every lock here is permanent, so `timed` and `earliestUnlock` are
    ///      always zero.
    function lockedLiquidity(address pool, bytes32 poolId)
        external
        view
        returns (uint256 permanent, uint256 timed, uint64 earliestUnlock)
    {
        return (_permanent[_poolKey(pool, poolId)], 0, 0);
    }

    /// @notice Always reverts: every lock here is permanent, and nothing is later than never.
    function extendLiquidityLock(uint256 lockId, uint64) external view {
        _lock(lockId);
        revert LockIsPermanent(lockId);
    }

    /// @notice Always reverts: a permanent lock is never released, and neither the locker nor the
    ///         hook has any path that would move the liquidity.
    function releaseLiquidityLock(uint256 lockId) external view {
        _lock(lockId);
        revert LockIsPermanent(lockId);
    }

    /// @notice For a direct position, calls the locker's own `collectFees`. Anyone may call it, and
    ///         it pays the position's fees to the locker, never to the caller, without touching the
    ///         liquidity. Reverts for a position NFT, which belongs to the burn address: no account
    ///         can collect its fees.
    ///
    ///         On Robinhood Chain this collects nothing. A Ripples pool charges no LP fee (its key's
    ///         fee is zero), so a position earns nothing unless someone donates to the pool. And
    ///         the three hooks with graduated launches, all deployed before 2026-10-08, refuse even
    ///         a zero-liquidity collection on a permanent position, so the call reverts inside the
    ///         hook with `StillLocked()`. A Ripples market's trade fees are charged by its hook and
    ///         credited to the hook's escrow on every swap, which `RipplesCreatorFeeRights` reads.
    function collectLiquidityLockFees(uint256 lockId)
        external
        returns (uint256 amount0, uint256 amount1)
    {
        LiquidityLock storage lock = _lock(lockId);
        // Every id issued is a locker's address, so the narrowing is exact for any lock found.
        // forge-lint: disable-next-line(unsafe-typecast)
        address locker = address(uint160(lockId));
        if (lock.position != locker) revert FeesNotCollectable(lockId);
        (amount0, amount1) = IRipplesLocker(locker).collectFees();
        emit LiquidityLockFeesCollected(lockId, locker, amount0, amount1);
    }

    function supportsInterface(bytes4 interfaceId) external pure returns (bool) {
        return interfaceId == type(ILiquidityLocks).interfaceId
            || interfaceId == type(IERC165).interfaceId;
    }

    function _lock(uint256 lockId) private view returns (LiquidityLock storage lock) {
        lock = _locks[lockId];
        if (lock.pool == address(0)) revert UnknownLock(lockId);
    }

    function _poolKey(address pool, bytes32 poolId) private pure returns (bytes32) {
        return keccak256(abi.encode(pool, poolId));
    }
}
