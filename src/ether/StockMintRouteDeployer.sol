// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import { IERC20Metadata } from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import { ReentrancyGuard } from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import { IPoolManager } from "v4-core/src/interfaces/IPoolManager.sol";
import { PoolKey } from "v4-core/src/types/PoolKey.sol";
import { PoolIdLibrary } from "v4-core/src/types/PoolId.sol";
import { Currency } from "v4-core/src/types/Currency.sol";
import { StateLibrary } from "v4-core/src/libraries/StateLibrary.sol";
import { IQuoteRegistry } from "../interfaces/IQuoteRegistry.sol";
import {
    NativeStockMintConverter,
    IMintV3Factory,
    IMintV3Pool
} from "./NativeStockMintConverter.sol";

interface IStockRouteV3Liquidity {
    function liquidity() external view returns (uint128);
}

/// @notice Canonical, immutable converters for approved stock quotes. Each route gets its own
/// CREATE2 address; an earlier caller cannot choose or replace the route used by another launch.
/// The issuer catalog and executable-price/depth policy are checked by the launcher separately.
contract StockMintRouteDeployer is ReentrancyGuard {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    uint256 public constant STOCK_ROUTE_VERSION = 1;
    uint24 public constant MAX_POOL_FEE_PPM = 100_000;
    address public immutable WETH;
    address public immutable BRIDGE;
    address public immutable V3_FACTORY;
    address public immutable V3_POOL;
    IPoolManager public immutable POOL_MANAGER;
    IQuoteRegistry public immutable QUOTE_REGISTRY;
    mapping(bytes32 key => address converter) public converters;

    event ConverterCreated(bytes32 indexed routeKey, address indexed quote, address converter);
    error InvalidRoute();
    error QuoteNotApproved();
    error QuoteDecimalsMismatch();
    error InsufficientLiquidity();
    // Same selector as NativeStockMintConverter.preview; it is the only successful quote result.
    error ConversionQuote(uint256 bridgeOut, uint256 quoteOut);

    constructor(
        address weth,
        address bridge,
        address v3Factory,
        address v3Pool,
        IPoolManager manager,
        IQuoteRegistry registry
    ) {
        if (
            weth.code.length == 0 || bridge.code.length == 0 || v3Factory.code.length == 0
                || v3Pool.code.length == 0 || address(manager).code.length == 0
                || address(registry).code.length == 0 || weth == bridge
                || IERC20Metadata(weth).decimals() != 18 || IERC20Metadata(bridge).decimals() != 6
                || registry.defaultQuote() != address(0)
        ) revert InvalidRoute();
        IMintV3Pool pool = IMintV3Pool(v3Pool);
        address a = pool.token0();
        address b = pool.token1();
        if (
            a >= b || !((a == weth && b == bridge) || (a == bridge && b == weth))
                || pool.factory() != v3Factory || pool.fee() > MAX_POOL_FEE_PPM
                || IMintV3Factory(v3Factory).getPool(weth, bridge, pool.fee()) != v3Pool
        ) revert InvalidRoute();
        WETH = weth;
        BRIDGE = bridge;
        V3_FACTORY = v3Factory;
        V3_POOL = v3Pool;
        POOL_MANAGER = manager;
        QUOTE_REGISTRY = registry;
    }

    function routeKey(address quote, PoolKey memory stockPool) public pure returns (bytes32) {
        return keccak256(abi.encode(quote, stockPool));
    }

    function converterInitCodeHash(address quote, PoolKey memory stockPool)
        public
        view
        returns (bytes32)
    {
        return keccak256(
            abi.encodePacked(
                type(NativeStockMintConverter).creationCode,
                abi.encode(WETH, BRIDGE, quote, V3_FACTORY, V3_POOL, POOL_MANAGER, stockPool)
            )
        );
    }

    /// Prediction remains available after a route loses liquidity, so old transactions can be
    /// reconciled without silently choosing a replacement. Creation always rechecks admission.
    function predictConverter(address quote, PoolKey memory stockPool)
        public
        view
        returns (address)
    {
        return address(
            uint160(
                uint256(
                    keccak256(
                        abi.encodePacked(
                            bytes1(0xff),
                            address(this),
                            routeKey(quote, stockPool),
                            converterInitCodeHash(quote, stockPool)
                        )
                    )
                )
            )
        );
    }

    function getOrCreate(address quote, PoolKey calldata stockPool)
        external
        nonReentrant
        returns (address)
    {
        return _getOrCreate(quote, stockPool);
    }

    /// Exact two-hop execution before any artwork spend. Converter creation, swaps, transfers,
    /// cache changes and value all revert; sending this as a transaction cannot retain funds.
    function preview(address quote, PoolKey calldata stockPool, uint256 deadline)
        external
        payable
        nonReentrant
    {
        address converter = _getOrCreate(quote, stockPool);
        NativeStockMintConverter(converter).preview{ value: msg.value }(deadline);
        revert InvalidRoute(); // The canonical implementation always reverts its quote.
    }

    function _getOrCreate(address quote, PoolKey memory stockPool)
        private
        returns (address converter)
    {
        _validate(quote, stockPool);
        bytes32 key = routeKey(quote, stockPool);
        converter = converters[key];
        if (converter != address(0)) return converter;
        converter = address(
            new NativeStockMintConverter{ salt: key }(
                WETH, BRIDGE, quote, V3_FACTORY, V3_POOL, POOL_MANAGER, stockPool
            )
        );
        converters[key] = converter;
        emit ConverterCreated(key, quote, converter);
    }

    function _validate(address quote, PoolKey memory stockPool) private view {
        if (
            quote == address(0) || quote == WETH || quote == BRIDGE || quote.code.length == 0
                || address(stockPool.hooks) != address(0) || stockPool.fee > MAX_POOL_FEE_PPM
                || stockPool.tickSpacing <= 0 || stockPool.tickSpacing > 32767
        ) revert InvalidRoute();
        address a = Currency.unwrap(stockPool.currency0);
        address b = Currency.unwrap(stockPool.currency1);
        if (a >= b || !((a == BRIDGE && b == quote) || (a == quote && b == BRIDGE))) {
            revert InvalidRoute();
        }
        if (!QUOTE_REGISTRY.approvedQuote(quote)) revert QuoteNotApproved();
        IQuoteRegistry.QuoteEconomics memory economics = QUOTE_REGISTRY.quoteEconomics(quote);
        if (economics.decimals != IERC20Metadata(quote).decimals()) revert QuoteDecimalsMismatch();
        (uint160 sqrtPrice,,,) = POOL_MANAGER.getSlot0(stockPool.toId());
        if (sqrtPrice == 0) revert InvalidRoute();
        if (
            POOL_MANAGER.getLiquidity(stockPool.toId()) == 0
                || IStockRouteV3Liquidity(V3_POOL).liquidity() == 0
        ) revert InsufficientLiquidity();
    }
}
