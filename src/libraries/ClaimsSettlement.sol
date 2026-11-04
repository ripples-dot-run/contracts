// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { IPoolManager } from "v4-core/src/interfaces/IPoolManager.sol";
import { StateLibrary } from "v4-core/src/libraries/StateLibrary.sol";
import { TickMath } from "v4-core/src/libraries/TickMath.sol";
import { BalanceDelta, BalanceDeltaLibrary } from "v4-core/src/types/BalanceDelta.sol";
import { Currency } from "v4-core/src/types/Currency.sol";
import { PoolKey } from "v4-core/src/types/PoolKey.sol";
import { ILaunchPositionManager } from "../interfaces/ILaunchPositionManager.sol";
import { PermanentLiquidity } from "./PermanentLiquidity.sol";
import { PoolDeployer } from "./PoolDeployer.sol";

/// @notice The graduation settlement of a launch whose token side is held as its locker's
///         ERC-6909 claims: `FeeLiquidityLocker`'s settlement job, with the reserve burned out of
///         the claims where that locker paid it in from its balance.
/// @dev Called by `delegatecall` from inside `FeeLiquidityClaimsLocker`'s own unlock, so every
///      call to the PoolManager is the locker's. It lives outside the locker because the locker's
///      deployer library carries the locker's whole creation code and would not fit EIP-170 with
///      it inside.
///
///      The curve comes out whole; the reserve and the minters' part leave the claims in one burn,
///      and the quote on hand is paid in. The permanent position is fitted at the live price to
///      everything but the minters' part and minted through the PositionManager to the dead
///      address (`PermanentLiquidity`). What it could not pair is taken back to the locker, and
///      so is the minters' part, which the locker pays out or burns.
library ClaimsSettlement {
    using BalanceDeltaLibrary for BalanceDelta;
    using SafeERC20 for IERC20;
    using StateLibrary for IPoolManager;

    error ZeroLiquidity();
    error UnexpectedDebt();
    error TransferMismatch();

    struct Settle {
        IPoolManager poolManager;
        ILaunchPositionManager positionManager;
        PoolKey key;
        address token;
        int24 curveLower;
        int24 curveUpper;
        uint128 curveLiquidity;
        int24 fullLower;
        int24 fullUpper;
        /// The reserve, burned out of the claims into the permanent position.
        uint256 tokenIn;
        /// The quote on hand, paid in beside the curve's raise.
        uint256 quoteIn;
        /// The minters' claims, burned beside the reserve and taken out to the locker.
        uint256 tokenOut;
    }

    /// @return tokenId The permanent position's PositionManager NFT, owned by the dead address.
    /// @return fitted The permanent position's liquidity.
    /// @return tokenLeft The launch tokens the position could not pair, now in the locker.
    function run(Settle memory d)
        external
        returns (uint256 tokenId, uint128 fitted, uint256 tokenLeft)
    {
        bool tokenIsCurrency0 = Currency.unwrap(d.key.currency0) == d.token;
        (uint256 avail0, uint256 avail1) = _retireCurve(d, tokenIsCurrency0);
        fitted = _fitFullRange(d, avail0, avail1);
        uint256 left0;
        uint256 left1;
        (tokenId, left0, left1) = PermanentLiquidity.mint(
            PermanentLiquidity.MintParams({
                poolManager: d.poolManager,
                positionManager: d.positionManager,
                key: d.key,
                tickLower: d.fullLower,
                tickUpper: d.fullUpper,
                liquidity: fitted,
                available0: avail0,
                available1: avail1
            })
        );
        tokenLeft = tokenIsCurrency0 ? left0 : left1;
        if (d.tokenOut != 0) d.poolManager.take(Currency.wrap(d.token), address(this), d.tokenOut);
    }

    function _retireCurve(Settle memory d, bool tokenIsCurrency0)
        private
        returns (uint256 avail0, uint256 avail1)
    {
        (BalanceDelta removed,) = d.poolManager
            .modifyLiquidity(
                d.key,
                IPoolManager.ModifyLiquidityParams({
                    tickLower: d.curveLower,
                    tickUpper: d.curveUpper,
                    liquidityDelta: -int256(uint256(d.curveLiquidity)),
                    salt: bytes32(0)
                }),
                ""
            );
        avail0 = _credit(removed.amount0());
        avail1 = _credit(removed.amount1());

        d.poolManager.burn(address(this), uint256(uint160(d.token)), d.tokenIn + d.tokenOut);
        _settleQuote(d.poolManager, tokenIsCurrency0 ? d.key.currency1 : d.key.currency0, d.quoteIn);
        avail0 += tokenIsCurrency0 ? d.tokenIn : d.quoteIn;
        avail1 += tokenIsCurrency0 ? d.quoteIn : d.tokenIn;
    }

    function _fitFullRange(Settle memory d, uint256 avail0, uint256 avail1)
        private
        view
        returns (uint128 fitted)
    {
        (uint160 sqrtPriceX96,,,) = d.poolManager.getSlot0(d.key.toId());
        fitted = PoolDeployer.fitLiquidity(
            sqrtPriceX96,
            TickMath.getSqrtPriceAtTick(d.fullLower),
            TickMath.getSqrtPriceAtTick(d.fullUpper),
            avail0,
            avail1,
            d.key.tickSpacing
        );
        if (fitted == 0) revert ZeroLiquidity();
    }

    /// The locker's `_settleCurrency`: native quote with value, an ERC-20 synced, transferred and
    /// settled, weighed on the way.
    function _settleQuote(IPoolManager poolManager, Currency currency, uint256 amount) private {
        if (amount == 0) return;
        if (currency.isAddressZero()) {
            if (poolManager.settle{ value: amount }() != amount) revert TransferMismatch();
            return;
        }
        IERC20 quote = IERC20(Currency.unwrap(currency));
        poolManager.sync(currency);
        uint256 before = quote.balanceOf(address(this));
        quote.safeTransfer(address(poolManager), amount);
        uint256 afterBalance = quote.balanceOf(address(this));
        if (afterBalance > before || before - afterBalance != amount) revert TransferMismatch();
        if (poolManager.settle() != amount) revert TransferMismatch();
    }

    function _credit(int128 amount) private pure returns (uint256) {
        if (amount < 0) revert UnexpectedDebt();
        // forge-lint: disable-next-line(unsafe-typecast)
        return uint256(uint128(amount));
    }
}
