// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { ReentrancyGuard } from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import { IPoolManager } from "v4-core/src/interfaces/IPoolManager.sol";
import { IUnlockCallback } from "v4-core/src/interfaces/callback/IUnlockCallback.sol";
import { IHooks } from "v4-core/src/interfaces/IHooks.sol";
import { TickMath } from "v4-core/src/libraries/TickMath.sol";
import { BalanceDelta, BalanceDeltaLibrary } from "v4-core/src/types/BalanceDelta.sol";
import { Currency } from "v4-core/src/types/Currency.sol";
import { PoolKey } from "v4-core/src/types/PoolKey.sol";
import { IPonsCurve, IPonsFactory } from "./IPons.sol";

/// @notice Buys a Pons v2 coin with ETH for a recipient: on the coin's Pons curve while the launch
///         is on it, in its Uniswap v4 pool once it has graduated. An Upwell's mints buy through
///         it (docs/plans/2026-10-24-upwell.md).
///
///         It has no owner and holds nothing between calls. The coin must be one Pons's live
///         factory launched, priced in ETH; clones of that factory emit the same events and are
///         refused by asking the factory itself. Pons keeps its fee and the coin's creator tax out
///         of every buy, which is why the caller's floor is on coins received rather than on ETH.
contract UpwellPonsVenue is IUnlockCallback, ReentrancyGuard {
    using BalanceDeltaLibrary for BalanceDelta;

    uint8 private constant ON_CURVE = 0;
    uint8 private constant SWEPT = 1;
    uint8 private constant IN_POOL = 2;

    IPonsFactory public immutable PONS;
    IPoolManager public immutable POOL_MANAGER;

    bytes32 private _callbackHash;

    struct CallbackData {
        PoolKey key;
        uint256 amountIn;
        address recipient;
    }

    event Bought(address indexed coin, address indexed recipient, uint256 spent, uint256 bought);

    error ZeroAddress();
    error ZeroAmount();
    error AmountTooLarge();
    error NotAContract();
    error NotPonsCoin();
    error NotTradable();
    error SnipeWindow();
    error SlippageExceeded();
    error NotPoolManager();
    error InvalidCallback();
    error CallbackNotConsumed();
    error UnexpectedDelta();
    error PartialFill();
    error NativeTransferFailed();
    error PoolManagerMismatch();
    error UnexpectedPayment();

    constructor(IPonsFactory pons, IPoolManager poolManager) {
        if (address(pons) == address(0) || address(poolManager) == address(0)) revert ZeroAddress();
        if (address(pons).code.length == 0 || address(poolManager).code.length == 0) {
            revert NotAContract();
        }
        if (pons.poolManager() != address(poolManager)) revert PoolManagerMismatch();
        PONS = pons;
        POOL_MANAGER = poolManager;
    }

    /// The curve refunds the part of a buy past what it had left, to whoever called it. Nothing
    /// else has a reason to pay this contract, and it could never pay anything back out.
    receive() external payable {
        if (!_reentrancyGuardEntered()) revert UnexpectedPayment();
    }

    /// @notice Whether `coin` is a Pons launch an Upwell can buy: made by the live factory, priced
    ///         in ETH, and not rescued.
    function isBuyable(address coin) public view returns (bool) {
        IPonsFactory.LaunchedToken memory launch = PONS.getLaunchedToken(coin);
        return launch.exists && launch.token == coin && launch.pairToken == address(0)
            && launch.phase <= IN_POOL;
    }

    /// @notice Spend `msg.value` on `coin` and send at least `minOut` of it to `recipient`. A buy
    ///         that completes the curve spends only what the curve had left to sell, and the rest
    ///         goes back to the recipient; `spent` is what the coins actually cost.
    function buy(address coin, address recipient, uint256 minOut)
        external
        payable
        nonReentrant
        returns (uint256 bought, uint256 spent)
    {
        if (msg.value == 0) revert ZeroAmount();
        if (recipient == address(0)) revert ZeroAddress();
        IPonsFactory.LaunchedToken memory launch = PONS.getLaunchedToken(coin);
        if (!launch.exists || launch.token != coin || launch.pairToken != address(0)) {
            revert NotPonsCoin();
        }

        uint256 before = IERC20(coin).balanceOf(recipient);
        uint256 refund;
        if (launch.phase == ON_CURVE) {
            refund = _buyOnCurve(launch.curve, recipient, minOut);
        } else {
            if (launch.phase == SWEPT) {
                PONS.createGraduatedPool(coin);
                launch = PONS.getLaunchedToken(coin);
            }
            if (launch.phase != IN_POOL) revert NotTradable();
            _buyInPool(coin, launch, recipient, msg.value);
        }
        bought = IERC20(coin).balanceOf(recipient) - before;
        if (bought < minOut || bought == 0) revert SlippageExceeded();
        spent = msg.value - refund;
        emit Bought(coin, recipient, spent, bought);
        // The refund goes last: a recipient that runs code when paid could otherwise move coins
        // in from elsewhere while they are being counted.
        if (refund != 0) {
            (bool ok,) = recipient.call{ value: refund }("");
            if (!ok) revert NativeTransferFailed();
        }
    }

    function unlockCallback(bytes calldata raw) external returns (bytes memory) {
        if (msg.sender != address(POOL_MANAGER)) revert NotPoolManager();
        bytes32 expected = _callbackHash;
        if (expected == bytes32(0) || keccak256(raw) != expected) revert InvalidCallback();
        delete _callbackHash;

        CallbackData memory data = abi.decode(raw, (CallbackData));
        // ETH is currency0 of every Pons pool, so buying the coin is zero for one.
        BalanceDelta delta = POOL_MANAGER.swap(
            data.key,
            IPoolManager.SwapParams({
                zeroForOne: true,
                amountSpecified: -int256(data.amountIn),
                sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1
            }),
            ""
        );
        int128 ethDelta = delta.amount0();
        int128 coinDelta = delta.amount1();
        if (ethDelta > 0 || coinDelta <= 0) revert UnexpectedDelta();
        // forge-lint: disable-next-line(unsafe-typecast)
        if (uint256(uint128(-ethDelta)) != data.amountIn) revert PartialFill();

        POOL_MANAGER.sync(data.key.currency0);
        if (POOL_MANAGER.settle{ value: data.amountIn }() != data.amountIn) revert PartialFill();
        // forge-lint: disable-next-line(unsafe-typecast)
        POOL_MANAGER.take(data.key.currency1, data.recipient, uint256(uint128(coinDelta)));
        return "";
    }

    function _buyOnCurve(address curve, address recipient, uint256 minOut)
        private
        returns (uint256 refund)
    {
        // The opening seconds of a launch tax a buy almost to nothing; an Upwell's mint waits.
        if (IPonsCurve(curve).currentSnipeTaxBps(recipient) != 0) revert SnipeWindow();
        uint256 held = address(this).balance - msg.value;
        // What arrives is measured at the recipient by the caller, not taken from the return.
        IPonsCurve(curve).buy{ value: msg.value }(msg.value, minOut, recipient);
        refund = address(this).balance - held;
    }

    function _buyInPool(
        address coin,
        IPonsFactory.LaunchedToken memory launch,
        address recipient,
        uint256 amountIn
    ) private {
        // V4 deltas are int128 and an exact input is a negative int256.
        if (amountIn > uint256(uint128(type(int128).max))) revert AmountTooLarge();
        PoolKey memory key = PoolKey({
            currency0: Currency.wrap(address(0)),
            currency1: Currency.wrap(coin),
            fee: launch.poolFee,
            tickSpacing: launch.tickSpacing,
            hooks: IHooks(PONS.memeHook())
        });
        bytes memory raw =
            abi.encode(CallbackData({ key: key, amountIn: amountIn, recipient: recipient }));
        _callbackHash = keccak256(raw);
        POOL_MANAGER.unlock(raw);
        if (_callbackHash != bytes32(0)) revert CallbackNotConsumed();
    }
}
