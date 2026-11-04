// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { ReentrancyGuard } from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import { IPoolManager } from "v4-core/src/interfaces/IPoolManager.sol";
import { IUnlockCallback } from "v4-core/src/interfaces/callback/IUnlockCallback.sol";
import { LPFeeLibrary } from "v4-core/src/libraries/LPFeeLibrary.sol";
import { TickMath } from "v4-core/src/libraries/TickMath.sol";
import { BalanceDelta, BalanceDeltaLibrary } from "v4-core/src/types/BalanceDelta.sol";
import { Currency } from "v4-core/src/types/Currency.sol";
import { PoolId, PoolIdLibrary } from "v4-core/src/types/PoolId.sol";
import { PoolKey } from "v4-core/src/types/PoolKey.sol";
import { IClankerFactory, IClankerHookV2, IClankerLocker, IWETH9Deposit } from "./IClanker.sol";

/// @notice Buys a Clanker v4 coin with ETH for a recipient, in the coin's own Uniswap v4 pool
///         against WETH. An Upwell's mints on Base buy through it (docs/plans/2026-10-24-upwell.md).
///
///         It has no owner and holds nothing between calls. The pool is found from the coin
///         alone: Clanker's factory names the hook and locker it deployed the coin with, the
///         locker holds the pool key, and the hook confirms it opened that pool for that locker.
///         A token the factory did not deploy, a hook other than Clanker's two v2 hooks, and a
///         pair other than WETH are refused. Clanker's hook keeps a protocol fee and the pool's LP
///         fee out of every buy, which is why the caller's floor is on coins received.
contract UpwellClankerVenue is IUnlockCallback, ReentrancyGuard {
    using SafeERC20 for IERC20;
    using BalanceDeltaLibrary for BalanceDelta;
    using PoolIdLibrary for PoolKey;

    IClankerFactory public immutable CLANKER;
    IPoolManager public immutable POOL_MANAGER;
    address public immutable WETH;
    /// Clanker's static and dynamic fee hooks, v2. The v1 hooks are not offered: they do not
    /// say which locker opened a pool.
    address public immutable STATIC_HOOK;
    address public immutable DYNAMIC_HOOK;

    bytes32 private _callbackHash;

    struct CallbackData {
        PoolKey key;
        bool wethIs0;
        uint256 amountIn;
        address recipient;
    }

    event Bought(address indexed coin, address indexed recipient, uint256 spent, uint256 bought);

    error ZeroAddress();
    error ZeroAmount();
    error InvalidRecipient();
    error AmountTooLarge();
    error NotAContract();
    error HookMismatch();
    error NotClankerCoin();
    error SnipeWindow();
    error SlippageExceeded();
    error NotPoolManager();
    error InvalidCallback();
    error CallbackNotConsumed();
    error UnexpectedDelta();
    error PartialFill();

    constructor(
        IClankerFactory clanker,
        IPoolManager poolManager,
        address weth,
        address staticHook,
        address dynamicHook
    ) {
        if (
            address(clanker) == address(0) || address(poolManager) == address(0)
                || weth == address(0) || staticHook == address(0) || dynamicHook == address(0)
        ) revert ZeroAddress();
        if (
            address(clanker).code.length == 0 || address(poolManager).code.length == 0
                || weth.code.length == 0
        ) revert NotAContract();
        _checkHook(staticHook, address(clanker), address(poolManager), weth);
        _checkHook(dynamicHook, address(clanker), address(poolManager), weth);
        CLANKER = clanker;
        POOL_MANAGER = poolManager;
        WETH = weth;
        STATIC_HOOK = staticHook;
        DYNAMIC_HOOK = dynamicHook;
    }

    /// @notice Whether `coin` is a Clanker launch an Upwell can buy: deployed by Clanker's
    ///         factory through one of its v2 hooks, in a pool against WETH. A launch inside its
    ///         MEV window is buyable; `buy` waits it out.
    function isBuyable(address coin) external view returns (bool ok) {
        (, ok) = _poolKey(coin);
    }

    /// @notice The pool every buy of `coin` goes through.
    function poolKeyOf(address coin) public view returns (PoolKey memory key) {
        bool ok;
        (key, ok) = _poolKey(coin);
        if (!ok) revert NotClankerCoin();
    }

    /// @notice When `coin`'s MEV module stops pricing buys, or zero when it already has. `buy`
    ///         refuses before then.
    function snipeWindowEnd(address coin) external view returns (uint256) {
        return _snipeWindowEnd(poolKeyOf(coin));
    }

    /// @notice Spend `msg.value` on `coin` and send at least `minOut` of it to `recipient`. The
    ///         whole value is spent or the call fails, so `spent` is always `msg.value`.
    function buy(address coin, address recipient, uint256 minOut)
        external
        payable
        nonReentrant
        returns (uint256 bought, uint256 spent)
    {
        if (msg.value == 0) revert ZeroAmount();
        if (recipient == address(0)) revert ZeroAddress();
        // Coins taken to this contract could never leave it.
        if (recipient == address(this)) revert InvalidRecipient();
        // V4 deltas are int128 and an exact input is a negative int256.
        if (msg.value > uint256(uint128(type(int128).max))) revert AmountTooLarge();
        PoolKey memory key = poolKeyOf(coin);
        // Inside the window the hook's sniper auction either refuses a plain swap or prices it
        // at up to 80%; an Upwell's mint waits.
        if (block.timestamp < _snipeWindowEnd(key)) revert SnipeWindow();

        IWETH9Deposit(WETH).deposit{ value: msg.value }();
        uint256 before = IERC20(coin).balanceOf(recipient);
        bytes memory raw = abi.encode(
            CallbackData({
                key: key,
                wethIs0: Currency.unwrap(key.currency0) == WETH,
                amountIn: msg.value,
                recipient: recipient
            })
        );
        _callbackHash = keccak256(raw);
        POOL_MANAGER.unlock(raw);
        if (_callbackHash != bytes32(0)) revert CallbackNotConsumed();

        bought = IERC20(coin).balanceOf(recipient) - before;
        if (bought < minOut || bought == 0) revert SlippageExceeded();
        spent = msg.value;
        emit Bought(coin, recipient, spent, bought);
    }

    function unlockCallback(bytes calldata raw) external returns (bytes memory) {
        if (msg.sender != address(POOL_MANAGER)) revert NotPoolManager();
        bytes32 expected = _callbackHash;
        if (expected == bytes32(0) || keccak256(raw) != expected) revert InvalidCallback();
        delete _callbackHash;

        CallbackData memory data = abi.decode(raw, (CallbackData));
        BalanceDelta delta = POOL_MANAGER.swap(
            data.key,
            IPoolManager.SwapParams({
                zeroForOne: data.wethIs0,
                amountSpecified: -int256(data.amountIn),
                sqrtPriceLimitX96: data.wethIs0
                    ? TickMath.MIN_SQRT_PRICE + 1
                    : TickMath.MAX_SQRT_PRICE - 1
            }),
            ""
        );
        (int128 wethDelta, int128 coinDelta) =
            data.wethIs0 ? (delta.amount0(), delta.amount1()) : (delta.amount1(), delta.amount0());
        if (wethDelta > 0 || coinDelta <= 0) revert UnexpectedDelta();
        // The hook takes its fee out of the input before the swap, so a full fill owes exactly
        // the input. Anything less ran out of pool and would leave WETH behind.
        // forge-lint: disable-next-line(unsafe-typecast)
        if (uint256(uint128(-wethDelta)) != data.amountIn) revert PartialFill();

        (Currency weth, Currency coin) = data.wethIs0
            ? (data.key.currency0, data.key.currency1)
            : (data.key.currency1, data.key.currency0);
        POOL_MANAGER.sync(weth);
        IERC20(WETH).safeTransfer(address(POOL_MANAGER), data.amountIn);
        if (POOL_MANAGER.settle() != data.amountIn) revert PartialFill();
        // forge-lint: disable-next-line(unsafe-typecast)
        POOL_MANAGER.take(coin, data.recipient, uint256(uint128(coinDelta)));
        return "";
    }

    function _poolKey(address coin) private view returns (PoolKey memory key, bool ok) {
        if (coin == address(0) || coin == WETH) return (key, false);
        IClankerFactory.DeploymentInfo memory info = CLANKER.tokenDeploymentInfo(coin);
        if (info.token != coin) return (key, false);
        if (info.hook != STATIC_HOOK && info.hook != DYNAMIC_HOOK) return (key, false);

        key = IClankerLocker(info.locker).tokenRewards(coin).poolKey;
        (address c0, address c1) = coin < WETH ? (coin, WETH) : (WETH, coin);
        if (
            Currency.unwrap(key.currency0) != c0 || Currency.unwrap(key.currency1) != c1
                || key.fee != LPFeeLibrary.DYNAMIC_FEE_FLAG || address(key.hooks) != info.hook
        ) return (key, false);

        PoolId id = key.toId();
        IClankerHookV2 hook = IClankerHookV2(info.hook);
        ok = hook.locker(id) == info.locker && hook.poolCreationTimestamp(id) != 0;
    }

    /// The hook's own test (`mevModuleOperational`) as views: the module prices swaps until it
    /// switches itself off or its two minutes are up, whichever comes first.
    function _snipeWindowEnd(PoolKey memory key) private view returns (uint256) {
        IClankerHookV2 hook = IClankerHookV2(address(key.hooks));
        PoolId id = key.toId();
        if (!hook.mevModuleEnabled(id)) return 0;
        return hook.poolCreationTimestamp(id) + hook.MAX_MEV_MODULE_DELAY();
    }

    function _checkHook(address hook, address clanker, address poolManager, address weth)
        private
        view
    {
        if (hook.code.length == 0) revert NotAContract();
        IClankerHookV2 h = IClankerHookV2(hook);
        if (h.factory() != clanker || h.poolManager() != poolManager || h.weth() != weth) {
            revert HookMismatch();
        }
        // The v1 hooks answer everything above but keep their lockers private, so this call is
        // what tells a v2 hook from a v1.
        h.locker(PoolId.wrap(bytes32(0)));
    }
}
