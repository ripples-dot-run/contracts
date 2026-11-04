// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import { IPoolManager } from "v4-core/src/interfaces/IPoolManager.sol";
import { StateLibrary } from "v4-core/src/libraries/StateLibrary.sol";
import { SqrtPriceMath } from "v4-core/src/libraries/SqrtPriceMath.sol";
import { TickMath } from "v4-core/src/libraries/TickMath.sol";
import { PoolKey } from "v4-core/src/types/PoolKey.sol";
import { ILaunchPositionManager } from "../interfaces/ILaunchPositionManager.sol";

/// @notice Opens a canonical v4 NFT position whose withdrawal rights are permanently discarded.
/// @dev External library calls execute in the locker context. The curve's unlocked settlement
/// already holds credits for both currencies; this consumes them without a second unlock,
/// token approvals, or entrusting principal to another custody contract.
library PermanentLiquidity {
    using StateLibrary for IPoolManager;

    address internal constant BURN_SINK = 0x000000000000000000000000000000000000dEaD;
    // Canonical v4 PositionManager Actions: MINT_POSITION, SETTLE, SETTLE. OPEN_DELTA is zero.
    bytes internal constant MINT_AND_SETTLE = hex"020b0b";

    error InvalidPermanentPosition();
    error LiquidityDoesNotFit();

    struct MintParams {
        IPoolManager poolManager;
        ILaunchPositionManager positionManager;
        PoolKey key;
        int24 tickLower;
        int24 tickUpper;
        uint128 liquidity;
        uint256 available0;
        uint256 available1;
    }

    function mint(MintParams memory p)
        external
        returns (uint256 tokenId, uint256 left0, uint256 left1)
    {
        // A dead-owned NFT cannot collect LP fees. Ripples fees belong to the hook's escrow;
        // require the pool fee to be zero so this route can never strand those revenues.
        if (p.key.fee != 0 || p.liquidity == 0) revert InvalidPermanentPosition();
        (uint160 price,,,) = p.poolManager.getSlot0(p.key.toId());
        uint160 lower = TickMath.getSqrtPriceAtTick(p.tickLower);
        uint160 upper = TickMath.getSqrtPriceAtTick(p.tickUpper);
        uint256 amount0;
        uint256 amount1;
        if (price < upper) {
            amount0 = SqrtPriceMath.getAmount0Delta(
                price > lower ? price : lower, upper, p.liquidity, true
            );
        }
        if (price > lower) {
            amount1 = SqrtPriceMath.getAmount1Delta(
                lower, price < upper ? price : upper, p.liquidity, true
            );
        }
        if (
            amount0 > p.available0 || amount1 > p.available1 || amount0 > type(uint128).max
                || amount1 > type(uint128).max
        ) revert LiquidityDoesNotFit();

        tokenId = p.positionManager.nextTokenId();
        if (tokenId == 0) revert InvalidPermanentPosition();
        bytes[] memory params = new bytes[](3);
        params[0] = abi.encode(
            p.key,
            p.tickLower,
            p.tickUpper,
            uint256(p.liquidity),
            uint128(amount0),
            uint128(amount1),
            BURN_SINK,
            bytes("")
        );
        params[1] = abi.encode(p.key.currency0, uint256(0), false);
        params[2] = abi.encode(p.key.currency1, uint256(0), false);

        // Fund only the exact, rounded-up deposit. Unrelated balances on PositionManager
        // are never swept or counted as this launch's leftover quote.
        address manager = address(p.positionManager);
        if (amount0 != 0) p.poolManager.take(p.key.currency0, manager, amount0);
        if (amount1 != 0) p.poolManager.take(p.key.currency1, manager, amount1);
        p.positionManager.modifyLiquiditiesWithoutUnlock(MINT_AND_SETTLE, params);
        if (
            p.positionManager.ownerOf(tokenId) != BURN_SINK
                || p.positionManager.getPositionLiquidity(tokenId) != p.liquidity
        ) revert InvalidPermanentPosition();

        left0 = p.available0 - amount0;
        left1 = p.available1 - amount1;
        if (left0 != 0) p.poolManager.take(p.key.currency0, address(this), left0);
        if (left1 != 0) p.poolManager.take(p.key.currency1, address(this), left1);
    }
}
