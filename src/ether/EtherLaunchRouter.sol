// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import { ReentrancyGuard } from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import { IPoolManager } from "v4-core/src/interfaces/IPoolManager.sol";
import { IUnlockCallback } from "v4-core/src/interfaces/callback/IUnlockCallback.sol";
import { FullMath } from "v4-core/src/libraries/FullMath.sol";
import { SafeCast } from "v4-core/src/libraries/SafeCast.sol";
import { StateLibrary } from "v4-core/src/libraries/StateLibrary.sol";
import { TickMath } from "v4-core/src/libraries/TickMath.sol";
import { TransientStateLibrary } from "v4-core/src/libraries/TransientStateLibrary.sol";
import { Currency } from "v4-core/src/types/Currency.sol";
import { PoolId, PoolIdLibrary } from "v4-core/src/types/PoolId.sol";
import { PoolKey } from "v4-core/src/types/PoolKey.sol";
import { ILaunchHook, Phase, SeedPlan } from "../hook/interfaces/ILaunchHook.sol";
import { IAllowanceTransfer } from "../interfaces/IAllowanceTransfer.sol";
import { IEtherLaunchRouter } from "./IEtherLaunchRouter.sol";

/// @notice `LaunchRouter` with a native input. A buy on an ETH-quoted market is sent with value;
///         the router settles exactly what the curve consumed and returns the rest to the sender
///         once the unlock is over, so an oversized order still fills to the end of the curve and
///         still has no refund leg inside the PoolManager's books. An ERC-20 input (a stock-quoted
///         market) is pulled through Permit2 for what was consumed, exactly as before. A native
///         output needs nothing new: `take` already pays ETH.
contract EtherLaunchRouter is IEtherLaunchRouter, IUnlockCallback, ReentrancyGuard {
    using PoolIdLibrary for PoolKey;
    using SafeCast for uint256;
    using StateLibrary for IPoolManager;
    using TransientStateLibrary for IPoolManager;

    IPoolManager public immutable POOL_MANAGER;
    ILaunchHook public immutable HOOK;
    IAllowanceTransfer public immutable PERMIT2;

    struct Job {
        PoolKey key;
        PoolId poolId;
        address sender;
        address recipient;
        bool zeroForOne;
        int256 amountSpecified;
    }

    constructor(IPoolManager poolManager, ILaunchHook hook, IAllowanceTransfer permit2) {
        if (
            address(poolManager) == address(0) || address(hook) == address(0)
                || address(permit2) == address(0)
        ) revert ZeroAddress();
        POOL_MANAGER = poolManager;
        HOOK = hook;
        PERMIT2 = permit2;
    }

    /// @inheritdoc IEtherLaunchRouter
    /// @dev Payable: a native input is `amountIn` of value, exactly. What the curve did not take
    ///      goes back to the caller after the unlock.
    function swapExactIn(
        PoolKey calldata key,
        bool zeroForOne,
        uint256 amountIn,
        uint256 minAmountOut,
        address recipient,
        uint256 deadline
    ) external payable nonReentrant returns (uint256 spent, uint256 amountOut) {
        if (block.timestamp > deadline) revert Expired();
        if (amountIn == 0) revert ZeroAmount();
        if (recipient == address(0)) revert ZeroAddress();
        if (recipient == address(this)) revert RecipientIsRouter();
        if (address(key.hooks) != address(HOOK)) revert NotOurPool();
        bool nativeIn = Currency.unwrap(zeroForOne ? key.currency0 : key.currency1) == address(0);
        if (nativeIn ? msg.value != amountIn : msg.value != 0) revert WrongPayment();

        PoolId poolId = key.toId();
        (spent, amountOut) = abi.decode(
            POOL_MANAGER.unlock(
                abi.encode(
                    Job({
                        key: key,
                        poolId: poolId,
                        sender: msg.sender,
                        recipient: recipient,
                        zeroForOne: zeroForOne,
                        amountSpecified: -int256(amountIn.toInt128())
                    })
                )
            ),
            (uint256, uint256)
        );

        if (amountOut < FullMath.mulDivRoundingUp(minAmountOut, spent, amountIn)) {
            revert SlippageExceeded(amountOut, minAmountOut);
        }
        // The unspent part of a native order, returned once the manager's books are closed so
        // the caller's code runs in nobody's unlock.
        if (nativeIn && spent < amountIn) {
            (bool ok,) = msg.sender.call{ value: amountIn - spent }("");
            if (!ok) revert NativeTransferFailed();
        }

        emit Filled(poolId, msg.sender, recipient, zeroForOne, amountIn, spent, amountOut);
    }

    /// @inheritdoc IUnlockCallback
    function unlockCallback(bytes calldata raw) external returns (bytes memory) {
        if (msg.sender != address(POOL_MANAGER)) revert NotPoolManager();
        Job memory job = abi.decode(raw, (Job));

        (Currency inCurrency, Currency outCurrency) = job.zeroForOne
            ? (job.key.currency0, job.key.currency1)
            : (job.key.currency1, job.key.currency0);

        POOL_MANAGER.swap(
            job.key,
            IPoolManager.SwapParams({
                zeroForOne: job.zeroForOne,
                amountSpecified: job.amountSpecified,
                sqrtPriceLimitX96: _priceLimit(job.poolId, job.zeroForOne)
            }),
            ""
        );

        int256 inDelta = POOL_MANAGER.currencyDelta(address(this), inCurrency);
        int256 outDelta = POOL_MANAGER.currencyDelta(address(this), outCurrency);
        if (inDelta > 0 || outDelta < 0) revert UnexpectedDelta();
        // forge-lint: disable-next-line(unsafe-typecast)
        uint256 spent = uint256(-inDelta);
        // forge-lint: disable-next-line(unsafe-typecast)
        uint256 amountOut = uint256(outDelta);
        if (spent == 0) revert CurveEndReached();

        if (inCurrency.isAddressZero()) {
            // The value arrived with the call; the manager takes exactly what the curve used.
            if (POOL_MANAGER.settle{ value: spent }() != spent) revert UnexpectedDelta();
        } else {
            POOL_MANAGER.sync(inCurrency);
            PERMIT2.transferFrom(
                job.sender, address(POOL_MANAGER), spent.toUint160(), Currency.unwrap(inCurrency)
            );
            if (POOL_MANAGER.settle() != spent) revert UnexpectedDelta();
        }

        if (amountOut != 0) POOL_MANAGER.take(outCurrency, job.recipient, amountOut);
        return abi.encode(spent, amountOut);
    }

    /// See `LaunchRouter._priceLimit`.
    function _priceLimit(PoolId poolId, bool zeroForOne) private view returns (uint160 limit) {
        Phase phase = HOOK.stateOf(poolId).phase;
        if (phase == Phase.Locked) {
            return zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1;
        }
        if (phase != Phase.Trading) revert NotTradable();

        SeedPlan memory plan = HOOK.planOf(poolId);
        limit = TickMath.getSqrtPriceAtTick(zeroForOne ? plan.tickLower : plan.tickUpper);
        (uint160 sqrtPriceX96,,,) = POOL_MANAGER.getSlot0(poolId);
        if (zeroForOne ? limit >= sqrtPriceX96 : limit <= sqrtPriceX96) revert CurveEndReached();
    }
}
