// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { ReentrancyGuard } from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import { IPoolManager } from "v4-core/src/interfaces/IPoolManager.sol";
import { IUnlockCallback } from "v4-core/src/interfaces/callback/IUnlockCallback.sol";
import { StateLibrary } from "v4-core/src/libraries/StateLibrary.sol";
import { TransientStateLibrary } from "v4-core/src/libraries/TransientStateLibrary.sol";
import { TickMath } from "v4-core/src/libraries/TickMath.sol";
import { Currency } from "v4-core/src/types/Currency.sol";
import { PoolKey } from "v4-core/src/types/PoolKey.sol";
import { PoolIdLibrary } from "v4-core/src/types/PoolId.sol";

interface IMintWETH is IERC20 {
    function deposit() external payable;
}

interface IMintV3Pool {
    function token0() external view returns (address);
    function token1() external view returns (address);
    function fee() external view returns (uint24);
    function factory() external view returns (address);
    function swap(
        address recipient,
        bool zeroForOne,
        int256 amountSpecified,
        uint160 limit,
        bytes calldata data
    ) external returns (int256 amount0, int256 amount1);
}

interface IMintV3Factory {
    function getPool(address tokenA, address tokenB, uint24 fee) external view returns (address);
}

interface INativeStockMintConverter {
    function QUOTE() external view returns (address);
    function convert(uint256 minBridgeOut, uint256 minQuoteOut, uint256 deadline)
        external
        payable
        returns (uint256 quoteOut);
}

/// @notice One immutable native-to-stock route, intended for a collection's paid-mint share.
/// The caller chooses positive output floors on BOTH hops. There is no arbitrary route, recipient,
/// spender, calldata, admin, allowance, retry, or retained user balance. Both swaps and the NFT mint
/// revert together. A quote from a UI is a slippage choice, not an on-chain price oracle.
contract NativeStockMintConverter is INativeStockMintConverter, IUnlockCallback, ReentrancyGuard {
    using SafeERC20 for IERC20;
    using TransientStateLibrary for IPoolManager;
    using StateLibrary for IPoolManager;
    using PoolIdLibrary for PoolKey;

    address public immutable WETH;
    address public immutable BRIDGE;
    address public immutable QUOTE;
    address public immutable V3_POOL;
    address public immutable V3_FACTORY;
    IPoolManager public immutable POOL_MANAGER;
    uint256 public constant MAX_DEADLINE_DELAY = 10 minutes;
    PoolKey private _stockPool;
    bool private immutable _wethIsToken0;
    uint256 private _v3Remaining;
    bool private _v4Active;

    event Converted(address indexed caller, uint256 nativeIn, uint256 bridgeOut, uint256 quoteOut);
    error ConversionQuote(uint256 bridgeOut, uint256 quoteOut);
    error InvalidRoute();
    error InvalidQuote();
    error Expired();
    error UnauthorizedCallback();
    error UnexpectedPayment();
    error SlippageExceeded();

    constructor(
        address weth,
        address bridge,
        address quote,
        address v3Factory,
        address v3Pool,
        IPoolManager manager,
        PoolKey memory stockPool_
    ) {
        if (
            weth.code.length == 0 || bridge.code.length == 0 || quote.code.length == 0
                || v3Factory.code.length == 0 || v3Pool.code.length == 0
                || address(manager).code.length == 0 || weth == bridge || weth == quote
                || bridge == quote || address(stockPool_.hooks) != address(0)
        ) revert InvalidRoute();
        IMintV3Pool pool = IMintV3Pool(v3Pool);
        address token0 = pool.token0();
        address token1 = pool.token1();
        if (
            !((token0 == weth && token1 == bridge) || (token0 == bridge && token1 == weth))
                || pool.factory() != v3Factory
                || IMintV3Factory(v3Factory).getPool(weth, bridge, pool.fee()) != v3Pool
        ) revert InvalidRoute();
        address c0 = Currency.unwrap(stockPool_.currency0);
        address c1 = Currency.unwrap(stockPool_.currency1);
        if (c0 >= c1 || !((c0 == bridge && c1 == quote) || (c0 == quote && c1 == bridge))) {
            revert InvalidRoute();
        }
        (uint160 sqrtPrice,,,) = manager.getSlot0(stockPool_.toId());
        if (sqrtPrice == 0) revert InvalidRoute();
        WETH = weth;
        BRIDGE = bridge;
        QUOTE = quote;
        V3_FACTORY = v3Factory;
        V3_POOL = v3Pool;
        POOL_MANAGER = manager;
        _stockPool = stockPool_;
        _wethIsToken0 = token0 == weth;
    }

    function stockPool() external view returns (PoolKey memory) {
        return _stockPool;
    }

    function convert(uint256 minBridgeOut, uint256 minQuoteOut, uint256 deadline)
        external
        payable
        nonReentrant
        returns (uint256 quoteOut)
    {
        (, quoteOut) = _convert(minBridgeOut, minQuoteOut, deadline);
    }

    /// @notice Call with eth_call and the intended native share. Every state change reverts,
    /// even if accidentally sent as a transaction; successful quoting has this exact error.
    function preview(uint256 deadline) external payable nonReentrant {
        (uint256 bridgeOut, uint256 quoteOut) = _convert(1, 1, deadline);
        revert ConversionQuote(bridgeOut, quoteOut);
    }

    function _convert(uint256 minBridgeOut, uint256 minQuoteOut, uint256 deadline)
        private
        returns (uint256 bridgeOut, uint256 quoteOut)
    {
        if (
            msg.value == 0 || msg.value > uint256(uint128(type(int128).max)) || minBridgeOut == 0
                || minQuoteOut == 0
        ) revert InvalidQuote();
        if (deadline < block.timestamp || deadline > block.timestamp + MAX_DEADLINE_DELAY) {
            revert Expired();
        }
        uint256 wethBefore = IERC20(WETH).balanceOf(address(this));
        uint256 bridgeBefore = IERC20(BRIDGE).balanceOf(address(this));
        uint256 quoteBefore = IERC20(QUOTE).balanceOf(address(this));
        IMintWETH(WETH).deposit{ value: msg.value }();
        if (IERC20(WETH).balanceOf(address(this)) != wethBefore + msg.value) {
            revert UnexpectedPayment();
        }
        _v3Remaining = msg.value;
        IMintV3Pool(V3_POOL)
            .swap(
                address(this),
                _wethIsToken0,
                int256(msg.value),
                _wethIsToken0 ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1,
                ""
            );
        if (_v3Remaining != 0 || IERC20(WETH).balanceOf(address(this)) != wethBefore) {
            revert UnexpectedPayment();
        }
        bridgeOut = IERC20(BRIDGE).balanceOf(address(this)) - bridgeBefore;
        if (bridgeOut < minBridgeOut || bridgeOut > uint256(uint128(type(int128).max))) {
            revert SlippageExceeded();
        }
        _v4Active = true;
        POOL_MANAGER.unlock(abi.encode(bridgeOut));
        _v4Active = false;
        if (IERC20(BRIDGE).balanceOf(address(this)) != bridgeBefore) revert UnexpectedPayment();
        quoteOut = IERC20(QUOTE).balanceOf(address(this)) - quoteBefore;
        if (quoteOut < minQuoteOut) revert SlippageExceeded();
        uint256 recipientBefore = IERC20(QUOTE).balanceOf(msg.sender);
        IERC20(QUOTE).safeTransfer(msg.sender, quoteOut);
        if (
            IERC20(QUOTE).balanceOf(address(this)) != quoteBefore
                || IERC20(QUOTE).balanceOf(msg.sender) != recipientBefore + quoteOut
        ) revert UnexpectedPayment();
        emit Converted(msg.sender, msg.value, bridgeOut, quoteOut);
    }

    function uniswapV3SwapCallback(int256 amount0Delta, int256 amount1Delta, bytes calldata)
        external
    {
        if (msg.sender != V3_POOL || _v3Remaining == 0) revert UnauthorizedCallback();
        (int256 debt, int256 received) =
            _wethIsToken0 ? (amount0Delta, amount1Delta) : (amount1Delta, amount0Delta);
        if (debt <= 0 || received >= 0 || uint256(debt) > _v3Remaining) revert UnexpectedPayment();
        _v3Remaining -= uint256(debt);
        IERC20(WETH).safeTransfer(V3_POOL, uint256(debt));
    }

    function unlockCallback(bytes calldata raw) external returns (bytes memory) {
        if (msg.sender != address(POOL_MANAGER) || !_v4Active) revert UnauthorizedCallback();
        // Consume the authorization before a pool call. No callback can open a second job.
        _v4Active = false;
        uint256 amount = abi.decode(raw, (uint256));
        PoolKey memory key = _stockPool;
        bool zeroForOne = Currency.unwrap(key.currency0) == BRIDGE;
        POOL_MANAGER.swap(
            key,
            IPoolManager.SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: -int256(amount),
                sqrtPriceLimitX96: zeroForOne
                    ? TickMath.MIN_SQRT_PRICE + 1
                    : TickMath.MAX_SQRT_PRICE - 1
            }),
            ""
        );
        Currency input = Currency.wrap(BRIDGE);
        Currency output = Currency.wrap(QUOTE);
        int256 debt = POOL_MANAGER.currencyDelta(address(this), input);
        int256 credit = POOL_MANAGER.currencyDelta(address(this), output);
        if (debt != -int256(amount) || credit <= 0) revert UnexpectedPayment();
        POOL_MANAGER.sync(input);
        IERC20(BRIDGE).safeTransfer(address(POOL_MANAGER), amount);
        if (POOL_MANAGER.settle() != amount) revert UnexpectedPayment();
        POOL_MANAGER.take(output, address(this), uint256(credit));
        return "";
    }
}
