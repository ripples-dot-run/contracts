// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import { IPoolManager } from "v4-core/src/interfaces/IPoolManager.sol";
import { FullMath } from "v4-core/src/libraries/FullMath.sol";
import { ProtocolFeeLibrary } from "v4-core/src/libraries/ProtocolFeeLibrary.sol";
import { SqrtPriceMath } from "v4-core/src/libraries/SqrtPriceMath.sol";
import { StateLibrary } from "v4-core/src/libraries/StateLibrary.sol";
import { TickMath } from "v4-core/src/libraries/TickMath.sol";
import { Currency } from "v4-core/src/types/Currency.sol";
import { PoolId, PoolIdLibrary } from "v4-core/src/types/PoolId.sol";
import { PoolKey } from "v4-core/src/types/PoolKey.sol";
import { ILaunchHook, LaunchConfig } from "../hook/interfaces/ILaunchHook.sol";

/// @notice How much of an exact-input buy a Ripples curve can still take, worked out before the
///         hook charges it.
/// @dev The quote-fee hooks charge an exact-input buy in `beforeSwap`, on the whole amount they
///      are handed, and only then does a price limit at the curve's end decide how much of that
///      amount fills. A buy sent whole past the end would pay the fee, the opening tax and the
///      creator's tax on the part that comes back. Whoever places such a buy cuts it first, to the
///      least amount whose net after those charges carries the price to the end, and keeps the
///      rest out of the swap.
///
///      `EtherLaunchRouter` inlines the two internal pieces, so it links nothing and every rail
///      that deploys it is unchanged. `FeeLiquidityLocker` calls `cut` by `delegatecall`, because
///      its deployer library carries its whole creation code and has no room for the arithmetic;
///      `address(this)` is then the locker, which is the address the hook sees swapping.
library CurveCut {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    /// The hook's rates are in basis points, the pool's fees in pips.
    uint256 internal constant BPS = 10_000;
    uint256 internal constant PIPS = 1_000_000;

    /// The pool's state and the curve's end, as the swap is about to see them.
    struct Walk {
        uint160 sqrtPriceX96;
        int24 tick;
        uint24 protocolFee;
        uint24 lpFee;
        uint160 limit;
        int24 endTick;
        int24 tickSpacing;
        uint128 liquidity;
        bool zeroForOne;
    }

    /// @notice `amountIn` cut to what carries the price from where it stands to `endTick`, or
    ///         `amountIn` itself when it reaches no further than that, when the input is not the
    ///         launch's quote, or when the price already stands at the end, where the swap
    ///         answers exactly as it would have.
    /// @param liquidity The curve's liquidity, which is the pool's anywhere inside the curve.
    function cut(
        IPoolManager poolManager,
        ILaunchHook hook,
        PoolKey memory key,
        bool zeroForOne,
        int24 endTick,
        uint128 liquidity,
        uint256 amountIn
    ) external view returns (uint256) {
        Walk memory w = Walk({
            sqrtPriceX96: 0,
            tick: 0,
            protocolFee: 0,
            lpFee: 0,
            limit: TickMath.getSqrtPriceAtTick(endTick),
            endTick: endTick,
            tickSpacing: key.tickSpacing,
            liquidity: liquidity,
            zeroForOne: zeroForOne
        });
        PoolId poolId = key.toId();
        (w.sqrtPriceX96, w.tick, w.protocolFee, w.lpFee) = poolManager.getSlot0(poolId);
        if (zeroForOne ? w.limit >= w.sqrtPriceX96 : w.limit <= w.sqrtPriceX96) return amountIn;

        uint256 r = room(w);
        if (amountIn <= r) return amountIn;
        uint256 g = grossFor(
            hook, poolId, Currency.unwrap(zeroForOne ? key.currency0 : key.currency1), r
        );
        return g < amountIn ? g : amountIn;
    }

    /// @notice The input `Pool.swap` consumes to carry the price from `w.sqrtPriceX96` to
    ///         `w.limit` over the curve's liquidity, or a few units more, never less.
    /// @dev The one delta below is exact to the unit for a single step. v4 walks the price a
    ///      bitmap word at a time, though, and rounds every step's input up on its own, by under
    ///      two units, so two units per step it can take are added. A pool fee is charged per step
    ///      on top of that, the way `SwapMath.computeSwapStep` charges it: no Ripples pool has an
    ///      LP fee and the protocol fee is off on 4663, but a manager that turns it on is still
    ///      served to the end of the curve rather than a fee short of it.
    function room(Walk memory w) internal pure returns (uint256 r) {
        r = w.zeroForOne
            ? SqrtPriceMath.getAmount0Delta(w.limit, w.sqrtPriceX96, w.liquidity, true)
            : SqrtPriceMath.getAmount1Delta(w.sqrtPriceX96, w.limit, w.liquidity, true);
        uint256 n = steps(w.tick, w.endTick, w.tickSpacing);
        r += 2 * n;
        uint24 swapFee = _swapFee(w.zeroForOne, w.protocolFee, w.lpFee);
        if (swapFee != 0) {
            // A fee of the whole input fills nothing whatever is sent, so nothing is cut.
            if (swapFee >= PIPS) return type(uint256).max;
            r = FullMath.mulDivRoundingUp(r, PIPS, PIPS - swapFee) + n;
        }
    }

    /// @notice The least buy whose net, after what the hook charges at this second, is at least
    ///         `r`; no limit at all when `input` is not the launch's quote.
    /// @dev The hook takes the opening tax first, then the trade fee and the creator's tax on what
    ///      is left, each floored, and swaps the rest. `afterTax` is the least that still leaves
    ///      `r` once the last two are taken: their floors only ever leave more. The gross is then
    ///      the least amount whose floored tax leaves `afterTax`, which is exact, because
    ///      `gross - floor(gross * taxBps / BPS)` is `ceil(gross * (BPS - taxBps) / BPS)`, and
    ///      that is at least `afterTax` precisely when `gross * (BPS - taxBps) >
    ///      (afterTax - 1) * BPS`. The rates are the hook's own, read at the timestamp the swap
    ///      runs at, and the tax is skipped exactly when the hook would skip it for the caller,
    ///      `address(this)`, which is the contract that calls the PoolManager.
    function grossFor(ILaunchHook hook, PoolId poolId, address input, uint256 r)
        internal
        view
        returns (uint256)
    {
        LaunchConfig memory config = hook.configOf(poolId);
        if (input != config.quote) return type(uint256).max;
        uint256 taxBps = hook.snipeExempt(poolId, address(this)) ? 0 : hook.snipeTaxBps(poolId);
        uint256 chargeBps = uint256(config.tradeFeeBps) + config.creatorTaxBps;
        // Neither reaches the whole trade on any Ripples hook; one that did would leave nothing to
        // size against.
        if (taxBps >= BPS || chargeBps >= BPS) return type(uint256).max;
        uint256 afterTax = FullMath.mulDivRoundingUp(r, BPS, BPS - chargeBps);
        return (afterTax - 1) * BPS / (BPS - taxBps) + 1;
    }

    /// @notice How many steps `Pool.swap` can take between `tick` and `endTick`: one per bitmap
    ///         word the walk touches, a word being 256 spacings, counting the partial words at
    ///         either end, and one more for the step of no input that crosses back into the curve
    ///         when the price rests exactly on one of its ends.
    function steps(int24 tick, int24 endTick, int24 tickSpacing) internal pure returns (uint256) {
        int256 span = int256(endTick) - int256(tick);
        // Both casts narrow values already known positive and far inside their types.
        // forge-lint: disable-next-line(unsafe-typecast)
        uint256 distance = uint256(span < 0 ? -span : span);
        // forge-lint: disable-next-line(unsafe-typecast)
        return distance / (256 * uint256(uint24(tickSpacing))) + 3;
    }

    /// The fee the pool itself takes on a swap in this direction, read the way `Pool.swap` reads
    /// it. The hook never overrides the LP fee.
    function _swapFee(bool zeroForOne, uint24 protocolFee, uint24 lpFee)
        private
        pure
        returns (uint24)
    {
        uint16 fee = zeroForOne
            ? ProtocolFeeLibrary.getZeroForOneFee(protocolFee)
            : ProtocolFeeLibrary.getOneForZeroFee(protocolFee);
        return fee == 0 ? lpFee : ProtocolFeeLibrary.calculateSwapFee(fee, lpFee);
    }
}
