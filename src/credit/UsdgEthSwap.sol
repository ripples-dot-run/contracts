// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {
    ReentrancyGuardTransient
} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import { IUniswapV3PoolLike, IWETH9Like } from "./IUniswapV3PoolLike.sol";

/// USDG for the chain's own ETH in one pinned Uniswap v3 pool, paid to whoever the caller names.
/// It is how a loan drawn in USDG becomes the ETH a launch's opening buy is paid with, in the same
/// wallet batch as the borrow and the launch.
///
/// Robinhood Chain's Universal Router deployment does not take the standard v3 swap inputs, so
/// this calls the pool itself. The caller sets the floor; the swap spends exactly `amountIn` and
/// reverts below `minEthOut`. Ownerless and without settings, and it holds nothing between calls.
contract UsdgEthSwap is ReentrancyGuardTransient {
    using SafeERC20 for IERC20;

    /// One above v3's lowest square-root price is the limit for selling token0; this sells token1,
    /// so the limit is one under the highest.
    uint160 internal constant MAX_SQRT_PRICE_LIMIT =
        1_461_446_703_485_210_103_287_273_052_203_988_822_378_723_970_341;

    IERC20 public immutable USDG;
    IWETH9Like public immutable WETH;
    IUniswapV3PoolLike public immutable POOL;

    /// Set only while this contract's own swap is in flight, so the callback pays for that one.
    address private transient _payer;

    event Swapped(address indexed payer, address indexed to, uint256 usdgIn, uint256 ethOut);

    error PoolMismatch();
    error NotPool();
    error UnexpectedEth();
    error TooLittleReceived(uint256 received, uint256 minimum);
    error NativeTransferFailed();

    constructor(IERC20 usdg, IWETH9Like weth, IUniswapV3PoolLike pool) {
        if (pool.token0() != address(weth) || pool.token1() != address(usdg)) revert PoolMismatch();
        USDG = usdg;
        WETH = weth;
        POOL = pool;
    }

    /// WETH pays its unwrap here.
    receive() external payable {
        if (msg.sender != address(WETH)) revert UnexpectedEth();
    }

    /// @notice Sell exactly `amountIn` of the caller's USDG (approved to this contract) and pay
    ///         `to` the ETH, at least `minEthOut` of it.
    function sell(uint256 amountIn, uint256 minEthOut, address to)
        external
        nonReentrant
        returns (uint256 ethOut)
    {
        _payer = msg.sender;
        (int256 amount0,) =
            POOL.swap(address(this), false, int256(amountIn), MAX_SQRT_PRICE_LIMIT, "");
        _payer = address(0);
        ethOut = uint256(-amount0);
        if (ethOut < minEthOut) revert TooLittleReceived(ethOut, minEthOut);
        WETH.withdraw(ethOut);
        (bool ok,) = to.call{ value: ethOut }("");
        if (!ok) revert NativeTransferFailed();
        emit Swapped(msg.sender, to, amountIn, ethOut);
    }

    function uniswapV3SwapCallback(int256, int256 amount1Delta, bytes calldata) external {
        if (msg.sender != address(POOL) || _payer == address(0)) revert NotPool();
        if (amount1Delta > 0) USDG.safeTransferFrom(_payer, msg.sender, uint256(amount1Delta));
    }
}
