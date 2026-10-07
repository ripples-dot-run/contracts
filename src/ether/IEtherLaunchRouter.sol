// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import { PoolId } from "v4-core/src/types/PoolId.sol";
import { PoolKey } from "v4-core/src/types/PoolKey.sol";

/// @notice `ILaunchRouter` for the ether generation: the same order, the same fill-to-the-end
///         semantics and the same floor rule (read `ILaunchRouter`'s doc for all three), with one
///         difference. `swapExactIn` is payable, because a buy on a market quoted in the chain's
///         own coin is funded by the call's value. The value has to be exactly `amountIn`; what
///         the curve did not consume is returned to the caller once the PoolManager's books are
///         closed. An ERC-20 input carries no value and is pulled through Permit2 as before.
interface IEtherLaunchRouter {
    event Filled(
        PoolId indexed poolId,
        address indexed sender,
        address indexed recipient,
        bool zeroForOne,
        uint256 amountIn,
        uint256 spent,
        uint256 amountOut
    );

    error Expired();
    error ZeroAmount();
    error ZeroAddress();
    error RecipientIsRouter();
    error NotOurPool();
    error NotTradable();
    error NotPoolManager();
    error CurveEndReached();
    error SlippageExceeded(uint256 amountOut, uint256 minAmountOut);
    error UnexpectedDelta();
    /// The value sent does not equal a native `amountIn`, or value was sent with an ERC-20 input.
    error WrongPayment();
    error NativeTransferFailed();

    /// @notice Swap an exact input on a Ripples pool, filling to the end of the curve when the
    ///         order is larger than the curve can still serve. Payable for a native input.
    function swapExactIn(
        PoolKey calldata key,
        bool zeroForOne,
        uint256 amountIn,
        uint256 minAmountOut,
        address recipient,
        uint256 deadline
    ) external payable returns (uint256 spent, uint256 amountOut);
}
