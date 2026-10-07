// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { IPoolManager } from "v4-core/src/interfaces/IPoolManager.sol";
import { Currency } from "v4-core/src/types/Currency.sol";
import { PoolId } from "v4-core/src/types/PoolId.sol";
import { PoolKey } from "v4-core/src/types/PoolKey.sol";
import { EtherLocker } from "./EtherLocker.sol";
import { EtherLockerDeployer } from "./EtherLockerDeployer.sol";
import { IHookPoolManager } from "../libraries/PoolDeployer.sol";
import { ILaunchHook, RegisterParams, SeedPlan } from "../hook/interfaces/ILaunchHook.sol";

/// @notice Opens an ether-generation launch's market: the locker, the hook registration, the
///         pool and the curve position, in the one order they can happen in. `PoolDeployer` for
///         `EtherLocker`; read that library for the reasoning. The seed is single sided in the
///         launch token whatever the quote is, so nothing here moves the quote and a native quote
///         changes nothing on this path.
library EtherPoolDeployer {
    using SafeERC20 for IERC20;

    error SeedSupplyTooThin();
    error PoolKeyMismatch();

    struct OpenParams {
        address hook;
        address token;
        address quote;
        address creator;
        address treasury;
        uint256 seedable;
        uint256 vQuoteInit;
        uint256 vTokenInit;
        uint256 graduationQuote;
        uint96 tradeFeeBps;
        uint96 creatorFeeBps;
        uint96 creatorTaxBps;
        uint96 snipeMaxBps;
        uint64 snipeWindow;
        uint64 unlockAt;
        bool linked;
        address[] snipeExempt;
    }

    struct Opened {
        address locker;
        bytes32 poolId;
        uint128 liquidity;
        int24 tickLower;
        int24 tickUpper;
        uint160 sqrtPriceX96;
        uint256 tokenSeeded;
    }

    function open(OpenParams memory o) external returns (Opened memory out) {
        IPoolManager poolManager = IHookPoolManager(o.hook).POOL_MANAGER();
        out.locker = EtherLockerDeployer.deployLocker(
            poolManager,
            EtherLockerDeployer.LockerParams({
                hook: o.hook,
                token: o.token,
                quote: o.quote,
                treasury: o.treasury,
                creator: o.creator,
                creatorFeeBps: o.creatorFeeBps,
                unlockAt: o.unlockAt
            })
        );

        (PoolKey memory key, SeedPlan memory plan) =
            ILaunchHook(o.hook).register(_registerParams(o, out.locker));
        if (
            Currency.unwrap(key.currency0) != (o.token < o.quote ? o.token : o.quote)
                || Currency.unwrap(key.currency1) != (o.token < o.quote ? o.quote : o.token)
        ) revert PoolKeyMismatch();
        if (plan.tokenAmount > o.seedable) revert SeedSupplyTooThin();

        bool tokenIsCurrency0 = Currency.unwrap(key.currency0) == o.token;
        IERC20(o.token).safeTransfer(out.locker, o.seedable);
        EtherLocker(payable(out.locker))
            .seedExact(
                key,
                plan.sqrtPriceX96,
                plan.tickLower,
                plan.tickUpper,
                plan.liquidity,
                tokenIsCurrency0 ? plan.tokenAmount : 0,
                tokenIsCurrency0 ? 0 : plan.tokenAmount
            );

        out.poolId = PoolId.unwrap(key.toId());
        out.liquidity = plan.liquidity;
        out.tickLower = plan.tickLower;
        out.tickUpper = plan.tickUpper;
        out.sqrtPriceX96 = plan.sqrtPriceX96;
        out.tokenSeeded = plan.tokenAmount;
    }

    /// The launch as the hook records it. The locker leads the exempt list because the opening
    /// tax keys on the address that calls the PoolManager, and a linked launch's locker is also
    /// the contributor so it may call the hook's contribution accounting (which this generation
    /// leaves unused: a contribution is a buy).
    function _registerParams(OpenParams memory o, address locker)
        private
        pure
        returns (RegisterParams memory p)
    {
        address[] memory exempt = new address[](o.snipeExempt.length + 1);
        exempt[0] = locker;
        for (uint256 i = 0; i < o.snipeExempt.length; i++) {
            exempt[i + 1] = o.snipeExempt[i];
        }
        p = RegisterParams({
            token: o.token,
            quote: o.quote,
            locker: locker,
            creator: o.creator,
            contributor: o.linked ? locker : address(0),
            vQuoteInit: o.vQuoteInit,
            vTokenInit: o.vTokenInit,
            graduationQuote: o.graduationQuote,
            tradeFeeBps: o.tradeFeeBps,
            creatorFeeBps: o.creatorFeeBps,
            creatorTaxBps: o.creatorTaxBps,
            snipeMaxBps: o.snipeMaxBps,
            snipeWindow: o.snipeWindow,
            snipeExempt: exempt
        });
    }
}
