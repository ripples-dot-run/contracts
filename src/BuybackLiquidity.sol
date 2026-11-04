// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { Ownable, Ownable2Step } from "@openzeppelin/contracts/access/Ownable2Step.sol";
import { ReentrancyGuard } from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import { IPoolManager } from "v4-core/src/interfaces/IPoolManager.sol";
import { IUnlockCallback } from "v4-core/src/interfaces/callback/IUnlockCallback.sol";
import { IHooks } from "v4-core/src/interfaces/IHooks.sol";
import { SqrtPriceMath } from "v4-core/src/libraries/SqrtPriceMath.sol";
import { StateLibrary } from "v4-core/src/libraries/StateLibrary.sol";
import { TransientStateLibrary } from "v4-core/src/libraries/TransientStateLibrary.sol";
import { TickMath } from "v4-core/src/libraries/TickMath.sol";
import { BalanceDelta } from "v4-core/src/types/BalanceDelta.sol";
import { Currency } from "v4-core/src/types/Currency.sol";
import { PoolId } from "v4-core/src/types/PoolId.sol";
import { PoolKey } from "v4-core/src/types/PoolKey.sol";
import { ILaunchHook, LaunchState, Phase } from "./hook/interfaces/ILaunchHook.sol";
import { ILaunchPositionManager } from "./interfaces/ILaunchPositionManager.sol";
import { LiquidityAmounts } from "./libraries/LiquidityAmounts.sol";

/// @title BuybackLiquidity
/// @notice Turns the platform's buyback share into permanent $RIPPLES liquidity instead of a burn.
///
///         The live $RIPPLES pool is closed to every liquidity add once Locked, so the position
///         lives in a second, hookless pool of the same pair (fee 0, same spacing). Each run the
///         keeper triggers: buy $RIPPLES in the live pool with half of the WETH on hand, move the
///         hookless pool toward the live price with the contract's own inventory, then mint a
///         full-range position through the canonical PositionManager to the dead address. What
///         does not fit stays here for the next run.
///
///         Bounds, all enforced here: keeper only, one run per `interval`, a buy of at most
///         `CAP_BPS` of the quote the live pool's permanent position holds, the buy never fills
///         beyond `LIMIT_SPAN` ticks over the keeper's anchor, the run refuses a live price more
///         than `MAX_SPAN` ticks from that anchor, aligning the hookless pool spends no more than
///         the run's own buy and moves it at most `ALIGN_STEP` ticks, and a mint only happens with
///         the hookless pool within `ALIGN_SPAN` ticks of the live price. A run that cannot align
///         keeps its inventory for the next one. The owner (the Safe) can pause, retune the
///         keeper, the minimum and the interval, and pull the buffer. The positions themselves are
///         dead-owned: nobody, this contract included, can remove them.
contract BuybackLiquidity is IUnlockCallback, Ownable2Step, ReentrancyGuard {
    using SafeERC20 for IERC20;
    using StateLibrary for IPoolManager;
    using TransientStateLibrary for IPoolManager;

    uint256 public constant BPS = 10_000;
    /// One run's buy is at most this share of the quote the live permanent position holds.
    uint256 public constant CAP_BPS = 100;
    /// The live tick must be within this many ticks of the keeper's anchor (about 10%).
    int24 public constant MAX_SPAN = 1_000;
    /// The buy stops at this many ticks past the anchor (about 5%).
    int24 public constant LIMIT_SPAN = 500;
    /// A mint needs the hookless pool within this many ticks of the live price (about 1.5%):
    /// wider than the 1% gap the live pool's fee lets arbitrage leave open.
    int24 public constant ALIGN_SPAN = 150;
    /// One run moves the hookless pool at most this far toward the live price.
    int24 public constant ALIGN_STEP = 100_000;
    uint24 public constant POOL_FEE = 0;
    address public constant BURN_SINK = 0x000000000000000000000000000000000000dEaD;
    // Canonical v4 PositionManager actions: MINT_POSITION, SETTLE, SETTLE, each settle paying the
    // open delta from the manager's own balance, which `_mintDead` funds first.
    bytes internal constant MINT_AND_SETTLE = hex"020b0b";
    uint256 internal constant FIT_STEPS = 8;

    IPoolManager public immutable POOL_MANAGER;
    ILaunchPositionManager public immutable POSITION_MANAGER;
    ILaunchHook public immutable HOOK;
    IERC20 public immutable QUOTE;
    IERC20 public immutable TOKEN;
    int24 public immutable TICK_SPACING;
    bool public immutable QUOTE_IS_0;
    int24 internal immutable MIN_USABLE;
    int24 internal immutable MAX_USABLE;

    address public keeper;
    uint256 public minRun;
    uint64 public interval;
    uint64 public lastRun;
    bool public paused;

    uint256 public runs;
    uint256 public totalQuoteSpent;
    uint256 public totalTokensBought;
    uint256 public totalQuoteLocked;
    uint256 public totalTokensLocked;
    uint256[] public positions;

    bytes32 private _callbackHash;

    struct Result {
        uint256 spent;
        uint256 bought;
        uint256 tokenId;
        uint128 liquidity;
        uint256 lockedQuote;
        uint256 lockedTokens;
    }

    event Run(
        uint256 indexed run,
        uint256 spent,
        uint256 bought,
        uint256 indexed tokenId,
        uint128 liquidity,
        uint256 lockedQuote,
        uint256 lockedTokens
    );
    event KeeperSet(address indexed keeper);
    event MinRunSet(uint256 minRun);
    event IntervalSet(uint64 interval);
    event PausedSet(bool paused);
    event Recovered(address indexed asset, address indexed to, uint256 amount);

    error ZeroAddress();
    error NotAContract();
    error InvalidPair();
    error NotKeeper();
    error IsPaused();
    error TooSoon();
    error BelowMinimum();
    error LiveNotLocked();
    error PriceOffAnchor(int24 live, int24 anchor);
    error PriceRanAhead(int24 live, int24 anchor);
    error NothingBought();
    error LiquidityDoesNotFit();
    error InvalidPosition();
    error UnexpectedDelta();
    error NotPoolManager();
    error InvalidCallback();
    error CallbackNotConsumed();

    constructor(
        IPoolManager poolManager,
        ILaunchPositionManager positionManager,
        ILaunchHook hook,
        IERC20 quote,
        IERC20 token,
        int24 tickSpacing,
        address owner_,
        address keeper_
    ) Ownable(owner_) {
        if (
            address(poolManager) == address(0) || address(positionManager) == address(0)
                || address(hook) == address(0) || address(quote) == address(0)
                || address(token) == address(0) || keeper_ == address(0)
        ) revert ZeroAddress();
        if (address(quote) == address(token)) revert InvalidPair();
        if (
            address(poolManager).code.length == 0 || address(positionManager).code.length == 0
                || address(hook).code.length == 0 || address(quote).code.length == 0
                || address(token).code.length == 0
        ) revert NotAContract();
        if (address(positionManager.poolManager()) != address(poolManager)) revert InvalidPair();

        POOL_MANAGER = poolManager;
        POSITION_MANAGER = positionManager;
        HOOK = hook;
        QUOTE = quote;
        TOKEN = token;
        TICK_SPACING = tickSpacing;
        QUOTE_IS_0 = address(quote) < address(token);
        MIN_USABLE = int24((int256(TickMath.MIN_TICK) / int256(tickSpacing)) * int256(tickSpacing));
        MAX_USABLE = int24((int256(TickMath.MAX_TICK) / int256(tickSpacing)) * int256(tickSpacing));

        keeper = keeper_;
        minRun = 0.01 ether;
        interval = 1 hours;
        emit KeeperSet(keeper_);
        emit MinRunSet(minRun);
        emit IntervalSet(interval);
    }

    /// @notice The pool $RIPPLES trades in: the launch hook's, closed to liquidity once Locked.
    function liveKey() public view returns (PoolKey memory) {
        return _key(IHooks(address(HOOK)));
    }

    /// @notice The pool the positions live in: same pair, same spacing, no hook, no fee.
    function lockedKey() public view returns (PoolKey memory) {
        return _key(IHooks(address(0)));
    }

    function livePoolId() external view returns (PoolId) {
        return liveKey().toId();
    }

    function lockedPoolId() external view returns (PoolId) {
        return lockedKey().toId();
    }

    /// @notice Quote and tokens waiting here for the next run.
    function pending() external view returns (uint256 quote, uint256 tokens) {
        return (QUOTE.balanceOf(address(this)), TOKEN.balanceOf(address(this)));
    }

    /// @notice The most one run may spend on the buy: `CAP_BPS` of the quote the live pool's
    ///         permanent position holds at the current price.
    function cap() public view returns (uint256) {
        PoolKey memory live = liveKey();
        PoolId id = live.toId();
        LaunchState memory state = HOOK.stateOf(id);
        if (state.phase != Phase.Locked) revert LiveNotLocked();
        (uint160 price,,,) = POOL_MANAGER.getSlot0(id);
        uint256 held = QUOTE_IS_0
            ? SqrtPriceMath.getAmount0Delta(
                price, TickMath.getSqrtPriceAtTick(MAX_USABLE), state.liquidity, false
            )
            : SqrtPriceMath.getAmount1Delta(
                TickMath.getSqrtPriceAtTick(MIN_USABLE), price, state.liquidity, false
            );
        return held * CAP_BPS / BPS;
    }

    /// @notice Whether the keeper's next `run` would pass the pause, interval and balance checks.
    function ready() external view returns (bool) {
        return !paused && block.timestamp >= uint256(lastRun) + interval
            && QUOTE.balanceOf(address(this)) >= minRun;
    }

    function positionCount() external view returns (uint256) {
        return positions.length;
    }

    /// @notice Buy, align, lock. `anchorTick` is the keeper's time-weighted live tick; the run
    ///         refuses a live price far from it and the buy never fills past it by more than
    ///         `LIMIT_SPAN`.
    function run(int24 anchorTick) external nonReentrant returns (Result memory r) {
        if (msg.sender != keeper) revert NotKeeper();
        if (paused) revert IsPaused();
        if (block.timestamp < uint256(lastRun) + interval) revert TooSoon();
        uint256 budget = QUOTE.balanceOf(address(this));
        if (budget < minRun) revert BelowMinimum();
        uint256 buy = _sizeBuy(budget, anchorTick);

        bytes memory data =
            abi.encode(buy, budget - buy, TOKEN.balanceOf(address(this)), anchorTick);
        _callbackHash = keccak256(data);
        r = abi.decode(POOL_MANAGER.unlock(data), (Result));
        if (_callbackHash != bytes32(0)) revert CallbackNotConsumed();
        _record(r);
    }

    /// Half the budget, capped; refuses a live price off the anchor; opens the hookless pool at
    /// the live price when it does not exist yet.
    function _sizeBuy(uint256 budget, int24 anchorTick) private returns (uint256 buy) {
        PoolKey memory live = liveKey();
        (uint160 price, int24 tick,,) = POOL_MANAGER.getSlot0(live.toId());
        if (!_within(tick, anchorTick, MAX_SPAN)) revert PriceOffAnchor(tick, anchorTick);
        // Already past the buy's limit: the price ran more than LIMIT_SPAN ahead of the anchor,
        // so the run refuses rather than chase it.
        uint160 limit = _limitPrice(anchorTick);
        if (QUOTE_IS_0 ? price <= limit : price >= limit) revert PriceRanAhead(tick, anchorTick);

        buy = budget / 2;
        uint256 most = cap();
        if (buy > most) buy = most;
        if (buy == 0) revert BelowMinimum();

        PoolKey memory locked = lockedKey();
        (uint160 lockedPrice,,,) = POOL_MANAGER.getSlot0(locked.toId());
        if (lockedPrice == 0) POOL_MANAGER.initialize(locked, price);
    }

    function _record(Result memory r) private {
        lastRun = uint64(block.timestamp);
        runs += 1;
        totalQuoteSpent += r.spent;
        totalTokensBought += r.bought;
        totalQuoteLocked += r.lockedQuote;
        totalTokensLocked += r.lockedTokens;
        if (r.tokenId != 0) positions.push(r.tokenId);
        emit Run(
            runs, r.spent, r.bought, r.tokenId, r.liquidity, r.lockedQuote, r.lockedTokens
        );
    }

    function unlockCallback(bytes calldata raw) external returns (bytes memory) {
        if (msg.sender != address(POOL_MANAGER)) revert NotPoolManager();
        bytes32 expected = _callbackHash;
        if (expected == bytes32(0) || keccak256(raw) != expected) revert InvalidCallback();
        delete _callbackHash;

        (uint256 buy, uint256 rest, uint256 tokens, int24 anchorTick) =
            abi.decode(raw, (uint256, uint256, uint256, int24));
        Result memory r;

        // What a short fill leaves unspent joins this run's alignment and mint.
        (r.spent, r.bought) = _buy(buy, anchorTick);
        (uint256 quoteAvail, uint256 tokenAvail, bool aligned) =
            _align(rest + buy - r.spent, tokens + r.bought, buy, r.bought);
        if (aligned) {
            Mint memory m = _mint(quoteAvail, tokenAvail);
            r.tokenId = m.tokenId;
            r.liquidity = m.liquidity;
            (r.lockedQuote, r.lockedTokens) =
                QUOTE_IS_0 ? (m.amount0, m.amount1) : (m.amount1, m.amount0);
        }

        _square(Currency.wrap(address(QUOTE)));
        _square(Currency.wrap(address(TOKEN)));
        return abi.encode(r);
    }

    function setKeeper(address keeper_) external onlyOwner {
        if (keeper_ == address(0)) revert ZeroAddress();
        keeper = keeper_;
        emit KeeperSet(keeper_);
    }

    function setMinRun(uint256 minRun_) external onlyOwner {
        minRun = minRun_;
        emit MinRunSet(minRun_);
    }

    function setInterval(uint64 interval_) external onlyOwner {
        interval = interval_;
        emit IntervalSet(interval_);
    }

    function setPaused(bool paused_) external onlyOwner {
        paused = paused_;
        emit PausedSet(paused_);
    }

    /// @notice Pull from the buffer. Only what waits here moves; the positions are dead-owned.
    function recover(IERC20 asset, address to, uint256 amount) external onlyOwner nonReentrant {
        if (to == address(0)) revert ZeroAddress();
        asset.safeTransfer(to, amount);
        emit Recovered(address(asset), to, amount);
    }

    function _key(IHooks hooks) private view returns (PoolKey memory) {
        (address c0, address c1) = QUOTE_IS_0
            ? (address(QUOTE), address(TOKEN))
            : (address(TOKEN), address(QUOTE));
        return PoolKey({
            currency0: Currency.wrap(c0),
            currency1: Currency.wrap(c1),
            fee: POOL_FEE,
            tickSpacing: TICK_SPACING,
            hooks: hooks
        });
    }

    function _within(int24 a, int24 b, int24 span) private pure returns (bool) {
        int256 gap = int256(a) - int256(b);
        return gap <= int256(span) && gap >= -int256(span);
    }

    /// The price the buy may move the live pool to: LIMIT_SPAN ticks past the anchor in the
    /// buy's direction, inside the pool's bounds.
    function _limitPrice(int24 anchorTick) private view returns (uint160) {
        int256 limit = QUOTE_IS_0
            ? int256(anchorTick) - int256(LIMIT_SPAN)
            : int256(anchorTick) + int256(LIMIT_SPAN);
        if (limit < int256(TickMath.MIN_TICK) + 1) limit = int256(TickMath.MIN_TICK) + 1;
        if (limit > int256(TickMath.MAX_TICK) - 1) limit = int256(TickMath.MAX_TICK) - 1;
        // Clamped into the tick range just above.
        // forge-lint: disable-next-line(unsafe-typecast)
        return TickMath.getSqrtPriceAtTick(int24(limit));
    }

    /// A swap that paid quote and received tokens, as (spent, received).
    function _quoteInTokenOut(BalanceDelta delta) private view returns (uint256, uint256) {
        (int128 quoteDelta, int128 tokenDelta) = QUOTE_IS_0
            ? (delta.amount0(), delta.amount1())
            : (delta.amount1(), delta.amount0());
        if (quoteDelta > 0 || tokenDelta < 0) revert UnexpectedDelta();
        return (uint256(uint128(-quoteDelta)), uint256(uint128(tokenDelta)));
    }

    /// A swap that paid tokens and received quote, as (spent, received).
    function _tokenInQuoteOut(BalanceDelta delta) private view returns (uint256, uint256) {
        (int128 quoteDelta, int128 tokenDelta) = QUOTE_IS_0
            ? (delta.amount0(), delta.amount1())
            : (delta.amount1(), delta.amount0());
        if (quoteDelta < 0 || tokenDelta > 0) revert UnexpectedDelta();
        return (uint256(uint128(-tokenDelta)), uint256(uint128(quoteDelta)));
    }

    /// The buy in the live pool: exact input, stopping at the anchor's limit price.
    function _buy(uint256 amount, int24 anchorTick) private returns (uint256 spent, uint256 got) {
        BalanceDelta delta = _swapExactIn(liveKey(), QUOTE_IS_0, amount, _limitPrice(anchorTick));
        (spent, got) = _quoteInTokenOut(delta);
        if (got == 0) revert NothingBought();
    }

    function _swapExactIn(PoolKey memory key, bool zeroForOne, uint256 amountIn, uint160 limit)
        private
        returns (BalanceDelta)
    {
        return POOL_MANAGER.swap(
            key,
            IPoolManager.SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: -int256(amountIn),
                sqrtPriceLimitX96: limit
            }),
            ""
        );
    }

    /// Brings the hookless pool toward the live price with the inventory on hand. Whichever side
    /// is cheap there is what this contract buys, so every alignment trade is at or better than
    /// the live price, and it spends no more than this run's own buy (`quoteCap`, or `tokenCap`
    /// of tokens), so a keeper that pumps the live pool cannot drag the whole buffer after it.
    /// When that cannot close the gap, the run closes what it can and mints nothing, since
    /// liquidity added away from the live price is what a sandwich feeds on; the next run
    /// carries on from there.
    function _align(uint256 quoteAvail, uint256 tokenAvail, uint256 quoteCap, uint256 tokenCap)
        private
        returns (uint256, uint256, bool)
    {
        (int24 lockedTick, int24 liveTick, uint160 limit) = _alignTarget();
        if (_within(lockedTick, liveTick, ALIGN_SPAN)) return (quoteAvail, tokenAvail, true);

        // The tick is the token-per-quote price when the quote is currency0: higher means the
        // token is cheaper there.
        if (QUOTE_IS_0 ? lockedTick > liveTick : lockedTick < liveTick) {
            (uint256 spent, uint256 got) =
                _alignSwap(true, quoteAvail < quoteCap ? quoteAvail : quoteCap, limit);
            quoteAvail -= spent;
            tokenAvail += got;
        } else {
            (uint256 spent, uint256 got) =
                _alignSwap(false, tokenAvail < tokenCap ? tokenAvail : tokenCap, limit);
            tokenAvail -= spent;
            quoteAvail += got;
        }
        (, lockedTick,,) = POOL_MANAGER.getSlot0(lockedKey().toId());
        return (quoteAvail, tokenAvail, _within(lockedTick, liveTick, ALIGN_SPAN));
    }

    function _alignSwap(bool payQuote, uint256 amount, uint160 limit)
        private
        returns (uint256 spent, uint256 got)
    {
        if (amount == 0) return (0, 0);
        BalanceDelta delta =
            _swapExactIn(lockedKey(), payQuote == QUOTE_IS_0, amount, limit);
        return payQuote ? _quoteInTokenOut(delta) : _tokenInQuoteOut(delta);
    }

    /// Both pools' ticks, and the price an alignment swap stops at: the live price, or
    /// `ALIGN_STEP` ticks toward it when it is further. Until the first position lands the
    /// hookless pool is empty, so anyone can park its price far away for free and line the way
    /// back with one-spacing positions; a single swap crossing all of them would run out of gas,
    /// and this keeps each run's share of them bounded.
    function _alignTarget() private view returns (int24 lockedTick, int24 liveTick, uint160 limit) {
        uint160 livePrice;
        (livePrice, liveTick,,) = POOL_MANAGER.getSlot0(liveKey().toId());
        (, lockedTick,,) = POOL_MANAGER.getSlot0(lockedKey().toId());
        int256 gap = int256(liveTick) - int256(lockedTick);
        if (gap <= ALIGN_STEP && gap >= -ALIGN_STEP) return (lockedTick, liveTick, livePrice);
        int256 stop = gap > 0 ? int256(lockedTick) + ALIGN_STEP : int256(lockedTick) - ALIGN_STEP;
        // Between two ticks the pool already holds, so inside the tick range.
        // forge-lint: disable-next-line(unsafe-typecast)
        limit = TickMath.getSqrtPriceAtTick(int24(stop));
    }

    struct Mint {
        uint256 tokenId;
        uint128 liquidity;
        uint256 amount0;
        uint256 amount1;
    }

    function _mint(uint256 quoteAvail, uint256 tokenAvail) private returns (Mint memory m) {
        PoolKey memory key = lockedKey();
        (uint160 price,,,) = POOL_MANAGER.getSlot0(key.toId());
        (uint256 avail0, uint256 avail1) =
            QUOTE_IS_0 ? (quoteAvail, tokenAvail) : (tokenAvail, quoteAvail);
        (m.liquidity, m.amount0, m.amount1) = _fit(price, avail0, avail1);
        if (m.liquidity == 0) return m;
        m.tokenId = POSITION_MANAGER.nextTokenId();
        if (m.tokenId == 0) revert InvalidPosition();
        _mintDead(key, m);
    }

    /// Funds the PositionManager with exactly the rounded-up deposit and has it mint the
    /// position to the dead address.
    function _mintDead(PoolKey memory key, Mint memory m) private {
        bytes[] memory params = new bytes[](3);
        params[0] = abi.encode(
            key,
            MIN_USABLE,
            MAX_USABLE,
            uint256(m.liquidity),
            uint128(m.amount0),
            uint128(m.amount1),
            BURN_SINK,
            bytes("")
        );
        params[1] = abi.encode(key.currency0, uint256(0), false);
        params[2] = abi.encode(key.currency1, uint256(0), false);

        address manager = address(POSITION_MANAGER);
        if (m.amount0 != 0) POOL_MANAGER.take(key.currency0, manager, m.amount0);
        if (m.amount1 != 0) POOL_MANAGER.take(key.currency1, manager, m.amount1);
        POSITION_MANAGER.modifyLiquiditiesWithoutUnlock(MINT_AND_SETTLE, params);
        if (
            POSITION_MANAGER.ownerOf(m.tokenId) != BURN_SINK
                || POSITION_MANAGER.getPositionLiquidity(m.tokenId) != m.liquidity
        ) revert InvalidPosition();
    }

    /// The largest full-range liquidity whose rounded-up deposit fits what is on hand.
    function _fit(uint160 price, uint256 avail0, uint256 avail1)
        private
        view
        returns (uint128 liquidity, uint256 amount0, uint256 amount1)
    {
        uint160 lower = TickMath.getSqrtPriceAtTick(MIN_USABLE);
        uint160 upper = TickMath.getSqrtPriceAtTick(MAX_USABLE);
        if (avail0 > type(uint128).max) avail0 = type(uint128).max;
        if (avail1 > type(uint128).max) avail1 = type(uint128).max;
        liquidity = LiquidityAmounts.forAmounts(price, lower, upper, avail0, avail1);
        for (uint256 i = 0; i < FIT_STEPS; i++) {
            if (liquidity == 0) return (0, 0, 0);
            amount0 = SqrtPriceMath.getAmount0Delta(price, upper, liquidity, true);
            amount1 = SqrtPriceMath.getAmount1Delta(lower, price, liquidity, true);
            if (amount0 <= avail0 && amount1 <= avail1) return (liquidity, amount0, amount1);
            liquidity -= 1;
        }
        revert LiquidityDoesNotFit();
    }

    /// Settles a negative delta from this contract's balance, takes a positive one back here.
    function _square(Currency currency) private {
        int256 delta = POOL_MANAGER.currencyDelta(address(this), currency);
        if (delta < 0) {
            uint256 owe = uint256(-delta);
            POOL_MANAGER.sync(currency);
            IERC20(Currency.unwrap(currency)).safeTransfer(address(POOL_MANAGER), owe);
            if (POOL_MANAGER.settle() != owe) revert UnexpectedDelta();
        } else if (delta > 0) {
            POOL_MANAGER.take(currency, address(this), uint256(delta));
        }
    }
}
