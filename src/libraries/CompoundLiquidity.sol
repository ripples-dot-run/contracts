// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import { IPoolManager } from "v4-core/src/interfaces/IPoolManager.sol";
import { SqrtPriceMath } from "v4-core/src/libraries/SqrtPriceMath.sol";
import { StateLibrary } from "v4-core/src/libraries/StateLibrary.sol";
import { TickMath } from "v4-core/src/libraries/TickMath.sol";
import { PoolId } from "v4-core/src/types/PoolId.sol";
import { PoolKey } from "v4-core/src/types/PoolKey.sol";
import { ILaunchPositionManager } from "../interfaces/ILaunchPositionManager.sol";
import { PermanentLiquidity } from "./PermanentLiquidity.sol";
import { PoolDeployer } from "./PoolDeployer.sol";

/// The pool's own time-weighted tick, as `FeeLiquidityHook` keeps it.
interface IAverageTick {
    function averageTick(PoolId poolId) external view returns (int24);
}

/// @notice Deposits a locked launch's fee liquidity as one more permanent position: quote only,
///         on the quote side of the price, minted through the PositionManager to the dead
///         address by `PermanentLiquidity`, the same route the permanent position took.
/// @dev Called by `delegatecall` from inside the locker's own unlock, after the locker has settled
///      the quote into the PoolManager as its own credit. It lives outside the locker because the
///      locker's deployer library carries the locker's whole creation code and sits close to
///      EIP-170 already.
///
///      Where the deposit goes is read off the pool and nothing else: the live tick, and the
///      time-weighted tick the pool's hook keeps. A deposit waits while the two are far apart,
///      and otherwise starts one tick step beyond whichever of them is further toward the quote
///      side. A price somebody moved in this block has no weight in the average, so a buy just
///      before the deposit cannot lift the bid toward it, and a sale just before it either trips
///      the wait or moves the bid out by no more than the span.
///
///      With the quote as `currency0` (native ETH always is) the position runs up to the highest
///      usable tick. The pool's price is the launch token per quote, so that range is every token
///      price below the current one down to zero: a standing bid that buys the token only as it
///      falls into it. With the quote as `currency1` the same bid is the mirror image, from the
///      lowest usable tick up. Nothing here swaps.
library CompoundLiquidity {
    using StateLibrary for IPoolManager;

    /// How far the live tick may stand from the average for a deposit to go ahead: about 10.5%
    /// in price, room for a market's ordinary drift and none to park a bid far from where the
    /// market has been trading.
    int256 internal constant MAX_SPAN = 1_000;
    /// The most one deposit may carry, in basis points of the quote the permanent position holds
    /// at the live price; what is over it waits for a later deposit. A price held against the
    /// market for the whole averaging period moves the bid to it, and the sale that follows is
    /// paid out of the bid at that price: the one thing that bounds what such a sale takes is the
    /// size of the bid. At one percent of the depth, the two fees the pump pays on the way in and
    /// out cost more than the whole deposit, whatever the pump's size.
    uint256 internal constant MAX_DEPOSIT_BPS = 100;
    uint256 internal constant BPS = 10_000;

    /// The live price has moved too far from the pool's average to place a deposit against
    /// either; the fee liquidity keeps accruing until the two agree again.
    error PriceOffAverage(int24 liveTick, int24 averageTick);
    /// The bid would have no width: the price sits at the far end of the usable range.
    error EmptyRange();
    error ZeroLiquidity();

    struct Deposit {
        IPoolManager poolManager;
        ILaunchPositionManager positionManager;
        PoolKey key;
        bool quoteIsCurrency0;
        /// The quote on hand, already settled into the PoolManager as the locker's credit.
        uint256 amount;
        /// The permanent position's liquidity, which sizes the cap.
        uint128 permanentLiquidity;
        /// The factory's minimum for one deposit, the least the cap may be.
        uint256 minimum;
    }

    /// @return tokenId The PositionManager NFT, owned by the dead address.
    /// @return tickLower The deposit's lower tick.
    /// @return tickUpper The deposit's upper tick.
    /// @return liquidity The deposit's liquidity.
    /// @return left The quote the cap and the rounding left over, taken back to the locker.
    function deposit(Deposit memory d)
        external
        returns (uint256 tokenId, int24 tickLower, int24 tickUpper, uint128 liquidity, uint256 left)
    {
        (tickLower, tickUpper) = range(d.poolManager, d.key, d.quoteIsCurrency0);
        (uint160 price,,,) = d.poolManager.getSlot0(d.key.toId());
        uint256 amount;
        (amount, left) = _admit(d, price);
        uint256 rounding;
        (tokenId, liquidity, rounding) = _mint(d, price, amount, tickLower, tickUpper);
        left += rounding;
    }

    function _mint(Deposit memory d, uint160 price, uint256 amount, int24 lower, int24 upper)
        private
        returns (uint256 tokenId, uint128 liquidity, uint256 left)
    {
        PermanentLiquidity.MintParams memory p = PermanentLiquidity.MintParams({
            poolManager: d.poolManager,
            positionManager: d.positionManager,
            key: d.key,
            tickLower: lower,
            tickUpper: upper,
            liquidity: 0,
            available0: d.quoteIsCurrency0 ? amount : 0,
            available1: d.quoteIsCurrency0 ? 0 : amount
        });
        p.liquidity = PoolDeployer.fitLiquidity(
            price,
            TickMath.getSqrtPriceAtTick(lower),
            TickMath.getSqrtPriceAtTick(upper),
            p.available0,
            p.available1,
            d.key.tickSpacing
        );
        if (p.liquidity == 0) revert ZeroLiquidity();
        uint256 left0;
        uint256 left1;
        (tokenId, left0, left1) = PermanentLiquidity.mint(p);
        liquidity = p.liquidity;
        left = left0 + left1;
    }

    /// What this deposit carries, and what goes back. The excess was settled in as credit with
    /// the rest, so it is taken back here and stays free for the next deposit.
    function _admit(Deposit memory d, uint160 price)
        private
        returns (uint256 amount, uint256 over)
    {
        amount = d.amount;
        uint256 most = cap(price, d.key.tickSpacing, d.quoteIsCurrency0, d.permanentLiquidity);
        if (most < d.minimum) most = d.minimum;
        if (amount <= most) return (amount, 0);
        over = amount - most;
        amount = most;
        d.poolManager.take(
            d.quoteIsCurrency0 ? d.key.currency0 : d.key.currency1, address(this), over
        );
    }

    /// @notice The most one deposit may carry: `MAX_DEPOSIT_BPS` of the quote the permanent
    ///         position holds at `price`, which is the depth a held price has to be bought
    ///         against.
    function cap(uint160 price, int24 tickSpacing, bool quoteIsCurrency0, uint128 permanentLiquidity)
        public
        pure
        returns (uint256)
    {
        int256 spacing = tickSpacing;
        uint256 held = quoteIsCurrency0
            ? SqrtPriceMath.getAmount0Delta(
                price,
                TickMath.getSqrtPriceAtTick(int24((int256(TickMath.MAX_TICK) / spacing) * spacing)),
                permanentLiquidity,
                false
            )
            : SqrtPriceMath.getAmount1Delta(
                TickMath.getSqrtPriceAtTick(int24((int256(TickMath.MIN_TICK) / spacing) * spacing)),
                price,
                permanentLiquidity,
                false
            );
        return held * MAX_DEPOSIT_BPS / BPS;
    }

    /// @notice The range a deposit made now would take. Reverts `PriceOffAverage` exactly when
    ///         the deposit would.
    ///
    ///         A keeper does not call this: a linked library's selectors are built from its
    ///         internal type names, so an ordinary ABI call reverts with no data, and the answer
    ///         would skip the locker's own checks (phase, compounder, minimum). Simulate the
    ///         locker's `compound()` from the compounder instead. It runs every check, reverts with
    ///         the reason when one fails, and otherwise returns the NFT id and liquidity it would
    ///         mint; the range is in the `Compounded` event of the transaction that sends it.
    /// @dev The near end is the first initializable tick strictly beyond both the live tick and
    ///      the average on the quote side: above both when the quote is `currency0`, below both
    ///      when it is `currency1`. Beyond the live tick is what the hook admits; beyond the
    ///      average is what keeps the bid off a price moved for the occasion.
    function range(IPoolManager poolManager, PoolKey memory key, bool quoteIsCurrency0)
        public
        view
        returns (int24 tickLower, int24 tickUpper)
    {
        PoolId id = key.toId();
        (, int24 live,,) = poolManager.getSlot0(id);
        int24 average = IAverageTick(address(key.hooks)).averageTick(id);
        int256 span = int256(live) - int256(average);
        if (span > MAX_SPAN || span < -MAX_SPAN) revert PriceOffAverage(live, average);

        int256 spacing = key.tickSpacing;
        // Truncation toward zero keeps both usable ends inside the tick bounds and on the grid.
        int256 minUsable = (int256(TickMath.MIN_TICK) / spacing) * spacing;
        int256 maxUsable = (int256(TickMath.MAX_TICK) / spacing) * spacing;
        int256 lower;
        int256 upper;
        if (quoteIsCurrency0) {
            lower = _floor(live > average ? live : average, spacing) + spacing;
            upper = maxUsable;
        } else {
            lower = minUsable;
            upper = -_floor(-int256(live < average ? live : average), spacing) - spacing;
        }
        if (lower < minUsable || upper > maxUsable || lower >= upper) revert EmptyRange();
        // Both ends sit inside the usable bounds, which fit an int24.
        // forge-lint: disable-next-line(unsafe-typecast)
        return (int24(lower), int24(upper));
    }

    /// The initializable tick at or below `tick`.
    function _floor(int256 tick, int256 spacing) private pure returns (int256) {
        int256 q = tick / spacing;
        if (tick < 0 && tick % spacing != 0) q -= 1;
        return q * spacing;
    }
}
