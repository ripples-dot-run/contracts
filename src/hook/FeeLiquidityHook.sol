// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import { Ownable, Ownable2Step } from "@openzeppelin/contracts/access/Ownable2Step.sol";
import { ReentrancyGuard } from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import { IHooks } from "v4-core/src/interfaces/IHooks.sol";
import { IPoolManager } from "v4-core/src/interfaces/IPoolManager.sol";
import { IUnlockCallback } from "v4-core/src/interfaces/callback/IUnlockCallback.sol";
import { Hooks } from "v4-core/src/libraries/Hooks.sol";
import { SafeCast } from "v4-core/src/libraries/SafeCast.sol";
import { StateLibrary } from "v4-core/src/libraries/StateLibrary.sol";
import { TickMath } from "v4-core/src/libraries/TickMath.sol";
import { BalanceDelta } from "v4-core/src/types/BalanceDelta.sol";
import {
    BeforeSwapDelta,
    BeforeSwapDeltaLibrary,
    toBeforeSwapDelta
} from "v4-core/src/types/BeforeSwapDelta.sol";
import { Currency } from "v4-core/src/types/Currency.sol";
import { PoolId, PoolIdLibrary } from "v4-core/src/types/PoolId.sol";
import { PoolKey } from "v4-core/src/types/PoolKey.sol";
import { ILaunchPositionManager } from "../interfaces/ILaunchPositionManager.sol";
import { ITokenLaunchpad } from "../interfaces/ITokenLaunchpad.sol";
import { HookFeeMath } from "../libraries/HookFeeMath.sol";
import { PoolMath } from "../libraries/PoolMath.sol";
import { SeedMath } from "../libraries/SeedMath.sol";
import {
    ILaunchHook,
    LaunchConfig,
    LaunchState,
    Phase,
    RegisterParams,
    SeedPlan
} from "./interfaces/ILaunchHook.sol";

/// @notice `QuoteFeeHook` for the generation whose trade fee deepens the launch's own market.
///
/// Everything `QuoteFeeHook` says about the curve, the fee taken in the quote on every swap
/// shape, the opening tax and the creator's tax holds here unchanged; read it first. Two things
/// are different, and nothing else is:
///
/// **The trade fee splits three ways.** `TREASURY_SHARE_BPS` of it goes to the treasury, the
/// launch's `creatorFeeBps` (zero to `MAX_CREATOR_FEE_BPS`, fixed at registration) goes to the
/// creator's recipient, and the rest is credited to the launch's own locker. Every launch has a
/// locker of its own, so the locker's balance here is exactly what that one market's trading set
/// aside for liquidity. The locker pairs it into the permanent position at graduation and, after
/// that, deposits it as further quote-only positions that nobody can withdraw. The creator's tax
/// and the opening tax are not split and route as they always did.
///
/// **A locked pool admits more liquidity, one-sided and only from its locker.** After the
/// permanent position lands, the locker may add positions through the PositionManager whose
/// whole range sits on the quote side of the live price: above it when the quote is `currency0`,
/// at or below it when the quote is `currency1`. Such a position holds only the quote, so adding
/// it moves no price and takes no launch token out of anyone's hands; it is a bid that buys the
/// token only if the market falls into it. No position, the permanent one included, can ever
/// have liquidity removed.
///
/// Where the locker places that bid is read off the pool, never off its caller. Every swap moves
/// a time-weighted tick toward the price that held since the last one, and the locker starts each
/// deposit beyond both `averageTick` and the live price, waiting while the two are far apart.
contract FeeLiquidityHook is ILaunchHook, IUnlockCallback, Ownable2Step, ReentrancyGuard {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;
    using SafeCast for uint256;

    /// The pool charges nothing; the hook charges everything. Static, not dynamic: a dynamic fee
    /// would be one more thing an indexer has to read to price a trade.
    uint24 public constant POOL_FEE = 0;
    /// 200, matching the v4 pools already indexed on this chain, and the only spacing a Ripples
    /// pool uses. The design doc records what its 2% grid costs the opening price.
    int24 public constant TICK_SPACING = 200;
    /// How far past its target a curve continues before it ends, in basis points of the target:
    /// a tenth of the raise again. With the range continuing past the target, the buy that crosses
    /// it is an ordinary in-range swap for any router, the raise reads as ready from that block,
    /// and the settlement retires whatever the headroom did not sell. Sized so that one block of
    /// buying at the top cannot exhaust it before a keeper settles, and small enough that the
    /// tokens it holds come out of the reserve the permanent position would otherwise pair.
    uint16 public constant HEADROOM_BPS = 1_000;
    /// Where an opening tax taken in the launch token goes. Claiming it performs the burn. Kept
    /// for a launch that still opens with a token-denominated snipe rate; this hook's own fee and
    /// creator tax never land here, because neither is ever taken in the launch token.
    address public constant BURN_SINK = 0x000000000000000000000000000000000000dEaD;

    /// The treasury's share of every trade fee, in basis points of the fee. The creator's share is
    /// chosen per launch and the locker takes the rest, so the two variable legs always sum to
    /// what the treasury does not take.
    uint96 public constant TREASURY_SHARE_BPS = 3_000;
    /// The most of the trade fee a launch may give its creator: everything the treasury does not
    /// take. A launch at the ceiling still leaves its locker the units the two floored shares
    /// drop, a wei or two a trade.
    uint96 public constant MAX_CREATOR_FEE_BPS = 7_000;
    /// The time constant of each pool's average tick, in seconds. A deposit placed against it
    /// can only be moved by a price somebody holds, against every other trader, for much of half
    /// an hour, and a lasting move is followed within the hour.
    uint64 public constant AVERAGE_PERIOD = 30 minutes;

    uint96 internal constant BPS_DENOMINATOR = 10_000;
    uint96 internal constant MAX_TRADE_FEE_BPS = 1_000;
    /// The ceiling on a creator's own charge, and the ceiling on what the two of them together
    /// can take out of one trade. The second is the one a trader cares about: whatever a future
    /// owner does to the trade fee, a Ripples market can never charge more than 20% of a swap.
    uint96 internal constant MAX_CREATOR_TAX_BPS = 1_000;
    uint96 internal constant MAX_TOTAL_TRADE_FEE_BPS = 2_000;
    uint96 internal constant MAX_SNIPE_BPS = 9_900;
    /// A ceiling on how long a launch may tax its opening, so a launchpad cannot register a
    /// market that taxes forever.
    uint64 internal constant MAX_SNIPE_WINDOW = 1 days;
    /// The average is kept in ticks times this, so a swap a second apart still moves it by the
    /// fraction of a tick it should rather than rounding to nothing.
    int256 internal constant AVERAGE_SCALE = 1e18;

    IPoolManager public immutable POOL_MANAGER;

    /// Canonical ERC-721 position manager, fixed once, before the first launch. Required here:
    /// the locker's later deposits are minted through it, so `register` refuses every launch
    /// until it is set, and a launch can never end up with fee liquidity it has no way to deposit.
    address public POSITION_MANAGER;
    /// The permanent position's NFT id, represented as the salt used by Uniswap v4.
    mapping(PoolId poolId => bytes32 salt) public permanentPositionSalt;

    error PositionManagerSealed();
    event PositionManagerConfigured(address indexed positionManager);

    /// @notice Set the PositionManager once, before registering any launch.
    function setPositionManager(address positionManager) external onlyOwner {
        if (POSITION_MANAGER != address(0)) revert PositionManagerSealed();
        if (positionManager.code.length == 0) revert NotAContract();
        if (address(ILaunchPositionManager(positionManager).poolManager()) != address(POOL_MANAGER))
        {
            revert InvalidConfig();
        }
        POSITION_MANAGER = positionManager;
        emit PositionManagerConfigured(positionManager);
    }

    /// Launchpads permitted to register launches. The hook is mined once and outlives every
    /// factory that uses it, so a factory redeploy is an entry here rather than a new hook.
    mapping(address launchpad => bool allowed) public allowedLaunchpad;

    mapping(PoolId poolId => LaunchConfig) private _configs;
    mapping(PoolId poolId => SeedPlan) private _plans;
    mapping(PoolId poolId => LaunchState) private _states;
    mapping(PoolId poolId => mapping(address account => bool)) private _snipeExempt;
    mapping(address token => PoolId poolId) private _poolIdOfToken;

    /// The pull-escrow ledger. Every key here is the quote: this hook never charges its fee, its
    /// creator tax or its opening tax in the launch token, so `owed[token]` for a launch token is
    /// always empty.
    mapping(address token => mapping(address account => uint256 amount)) public owed;
    mapping(address token => uint256 amount) public totalOwed;
    /// Everything this hook has ever paid `account` in `token`. A launch's locker reads its own
    /// entry to know how much of what it holds is the fee's liquidity share, which its balance
    /// cannot tell it: `claimFor` pays it without its taking part, and anyone can add to that
    /// balance with a plain transfer.
    mapping(address token => mapping(address account => uint256 amount)) public claimed;

    /// A pool's time-weighted tick, in ticks times `AVERAGE_SCALE`, and the second it last moved.
    /// One slot per pool.
    struct TickAverage {
        int128 scaled;
        uint64 updatedAt;
    }

    mapping(PoolId poolId => TickAverage) private _averages;

    /// Guards the one unlock this contract ever opens, the same shape `LPLocker` uses.
    bytes32 private _callbackHash;

    error NotPoolManager();
    error NotLaunchpad();
    error NotLocker();
    error NotContributor();
    error NotCreator();
    error NotOurPool();
    error AlreadyRegistered();
    error UnknownPool();
    error WrongOpeningPrice();
    error WrongSeedPosition();
    error LiquidityClosed();
    error StillLocked();
    error NotTrading();
    error ExactOutputClosed();
    error CurveRangeExceeded();
    error AlreadyGraduated();
    error BelowThreshold();
    error SnipeWindowOpen();
    error InvalidConfig();
    error ZeroAddress();
    error NotAContract();
    error InvalidCallback();
    error CallbackNotConsumed();

    constructor(IPoolManager poolManager, address owner_) Ownable(owner_) {
        if (address(poolManager) == address(0)) revert ZeroAddress();
        if (address(poolManager).code.length == 0) revert NotAContract();
        POOL_MANAGER = poolManager;
        // Reverts unless this contract's address encodes exactly the permissions below, which is
        // what makes a mis-mined deploy fail here rather than at the first launch.
        Hooks.validateHookPermissions(IHooks(address(this)), getHookPermissions());
    }

    /// The permission bitmap, and the low 14 bits the hook's address must carry: `0x2ACC`, the
    /// same bits `QuoteFeeHook` carries. The deposits need no permission of their own: they pass
    /// through `beforeAddLiquidity`, which every Ripples hook already gates.
    ///
    /// `beforeInitialize` refuses a pool that is not a registered launch and refuses to open a
    /// registered one at any price but its own. `beforeAddLiquidity` and `beforeRemoveLiquidity`
    /// keep every LP but the launch's locker out, permanently. `beforeSwap` refuses a trade
    /// before the launch's liquidity is in place, moves the pool's average tick, and charges the
    /// fee on the two swap shapes where the quote is the specified side; `afterSwap` charges it
    /// on the other two, where the quote is unspecified. Both return deltas rather than reverting
    /// or transferring, which is why both return-delta bits are set.
    function getHookPermissions() public pure returns (Hooks.Permissions memory) {
        return Hooks.Permissions({
            beforeInitialize: true,
            afterInitialize: false,
            beforeAddLiquidity: true,
            afterAddLiquidity: false,
            beforeRemoveLiquidity: true,
            afterRemoveLiquidity: false,
            beforeSwap: true,
            afterSwap: true,
            beforeDonate: false,
            afterDonate: false,
            beforeSwapReturnDelta: true,
            afterSwapReturnDelta: true,
            afterAddLiquidityReturnDelta: false,
            afterRemoveLiquidityReturnDelta: false
        });
    }

    function setLaunchpad(address launchpad, bool allowed) external onlyOwner {
        if (launchpad == address(0)) revert ZeroAddress();
        allowedLaunchpad[launchpad] = allowed;
        emit LaunchpadSet(launchpad, allowed);
    }

    /// @inheritdoc ILaunchHook
    function register(RegisterParams calldata params)
        external
        returns (PoolKey memory key, SeedPlan memory plan)
    {
        if (!allowedLaunchpad[msg.sender]) revert NotLaunchpad();
        if (POSITION_MANAGER == address(0)) revert InvalidConfig();
        _validate(params);

        key = poolKeyFor(params.token, params.quote);
        PoolId poolId = key.toId();
        if (_configs[poolId].token != address(0)) revert AlreadyRegistered();
        if (PoolId.unwrap(_poolIdOfToken[params.token]) != bytes32(0)) revert AlreadyRegistered();

        plan = _plan(
            params.vQuoteInit,
            params.vTokenInit,
            params.graduationQuote,
            Currency.unwrap(key.currency0) == params.token
        );
        _plans[poolId] = plan;

        _configs[poolId] = LaunchConfig({
            token: params.token,
            quote: params.quote,
            locker: params.locker,
            creator: params.creator,
            contributor: params.contributor,
            launchpad: msg.sender,
            treasury: _launchpadTreasury(msg.sender),
            tradeFeeBps: params.tradeFeeBps,
            creatorFeeBps: params.creator == address(0) ? 0 : params.creatorFeeBps,
            creatorTaxBps: params.creator == address(0) ? 0 : params.creatorTaxBps,
            creatorFeeRecipient: params.creator,
            snipeMaxBps: params.snipeMaxBps,
            snipeWindow: params.snipeWindow,
            registeredAt: uint64(block.timestamp),
            // The opening tax and the graduation window run from the moment trading opens, which
            // is the seed, not this call. `beforeAddLiquidity` sets it.
            launchedAt: 0,
            graduationQuote: params.graduationQuote
        });
        _states[poolId].phase = Phase.Registered;
        _poolIdOfToken[params.token] = poolId;

        if (params.creator != address(0)) _snipeExempt[poolId][params.creator] = true;
        for (uint256 i = 0; i < params.snipeExempt.length; i++) {
            if (params.snipeExempt[i] != address(0)) {
                _snipeExempt[poolId][params.snipeExempt[i]] = true;
            }
        }

        emit LaunchRegistered(
            poolId,
            params.token,
            params.quote,
            params.locker,
            params.creator,
            params.graduationQuote,
            plan.sqrtPriceX96,
            plan.tickLower,
            plan.tickUpper,
            plan.liquidity
        );
    }

    function _validate(RegisterParams calldata p) private view {
        if (p.token == address(0) || p.locker == address(0)) revert ZeroAddress();
        if (p.token == p.quote) revert InvalidConfig();
        if (p.token.code.length == 0 || p.locker.code.length == 0) revert NotAContract();
        if (p.quote != address(0) && p.quote.code.length == 0) revert NotAContract();
        if (p.tradeFeeBps > MAX_TRADE_FEE_BPS) revert InvalidConfig();
        if (p.creatorFeeBps > MAX_CREATOR_FEE_BPS) revert InvalidConfig();
        if (p.creatorTaxBps > MAX_CREATOR_TAX_BPS) revert InvalidConfig();
        if (p.tradeFeeBps + p.creatorTaxBps > MAX_TOTAL_TRADE_FEE_BPS) revert InvalidConfig();
        if (p.snipeMaxBps > MAX_SNIPE_BPS) revert InvalidConfig();
        if (p.snipeWindow > MAX_SNIPE_WINDOW) revert InvalidConfig();
    }

    /// The launchpad's payout address at registration, kept as the fallback for a launchpad that
    /// later stops answering. `treasury()` prefers the live answer, so rotating the treasury
    /// reaches launches that are already trading.
    function _launchpadTreasury(address launchpad) private view returns (address) {
        address current = _liveTreasury(launchpad);
        if (current == address(0)) revert InvalidConfig();
        return current;
    }

    /// @inheritdoc ILaunchHook
    function poolKeyFor(address token, address quote) public view returns (PoolKey memory) {
        (address currency0, address currency1) = token < quote ? (token, quote) : (quote, token);
        return PoolKey({
            currency0: Currency.wrap(currency0),
            currency1: Currency.wrap(currency1),
            fee: POOL_FEE,
            tickSpacing: TICK_SPACING,
            hooks: IHooks(address(this))
        });
    }

    /// @inheritdoc ILaunchHook
    function planFor(
        address token,
        address quote,
        uint256 vQuoteInit,
        uint256 vTokenInit,
        uint256 targetQuote
    ) external pure returns (SeedPlan memory) {
        return _plan(vQuoteInit, vTokenInit, targetQuote, token < quote);
    }

    function _plan(
        uint256 vQuoteInit,
        uint256 vTokenInit,
        uint256 targetQuote,
        bool tokenIsCurrency0
    ) private pure returns (SeedPlan memory plan) {
        (
            uint160 sqrtPriceX96,
            int24 tickLower,
            int24 tickUpper,
            uint128 liquidity,
            uint256 tokenAmount
        ) = SeedMath.planWithHeadroom(
            vQuoteInit, vTokenInit, targetQuote, HEADROOM_BPS, TICK_SPACING, tokenIsCurrency0
        );
        plan = SeedPlan({
            sqrtPriceX96: sqrtPriceX96,
            tickLower: tickLower,
            tickUpper: tickUpper,
            liquidity: liquidity,
            tokenAmount: tokenAmount
        });
    }

    /// @dev Only a registered launch may open a pool keyed to this hook, only its locker or its
    ///      launchpad may open it, and only at the price the launch was registered with.
    function beforeInitialize(address sender, PoolKey calldata key, uint160 sqrtPriceX96)
        external
        view
        returns (bytes4)
    {
        if (msg.sender != address(POOL_MANAGER)) revert NotPoolManager();
        if (address(key.hooks) != address(this)) revert NotOurPool();
        PoolId poolId = key.toId();
        LaunchConfig storage config = _config(poolId);
        if (_states[poolId].phase != Phase.Registered) revert AlreadyRegistered();
        if (sender != config.locker && sender != config.launchpad) revert NotLocker();
        if (sqrtPriceX96 != _plans[poolId].sqrtPriceX96) revert WrongOpeningPrice();
        return IHooks.beforeInitialize.selector;
    }

    /// @dev Every position is admitted from the launch's own locker and from nobody else: the
    ///      curve, once, at exactly the registered ticks and liquidity; after graduation the
    ///      permanent full-range position, once, after the curve position has been retired; and
    ///      once locked, the locker's fee-liquidity deposits, each a fresh PositionManager NFT
    ///      holding only the quote. Nothing is admitted while the curve trades.
    function beforeAddLiquidity(
        address sender,
        PoolKey calldata key,
        IPoolManager.ModifyLiquidityParams calldata params,
        bytes calldata
    ) external returns (bytes4) {
        if (msg.sender != address(POOL_MANAGER)) revert NotPoolManager();
        PoolId poolId = key.toId();
        LaunchConfig storage config = _config(poolId);
        LaunchState storage state = _states[poolId];
        _checkLiquidityCaller(
            sender, config.locker, state.phase == Phase.Graduated || state.phase == Phase.Locked
        );
        if (state.phase == Phase.Registered) {
            SeedPlan storage plan = _plans[poolId];
            if (
                params.tickLower != plan.tickLower || params.tickUpper != plan.tickUpper
                    || params.salt != bytes32(0)
                    || params.liquidityDelta != int256(uint256(plan.liquidity))
            ) revert WrongSeedPosition();
            state.phase = Phase.Trading;
            state.liquidity = plan.liquidity;
            // The launch clock starts here, because this is where trading starts. Registering in
            // one block and seeding in a later one would otherwise ship a launch whose opening
            // tax had already decayed and whose graduation window was already satisfied.
            config.launchedAt = uint64(block.timestamp);
            // The pool was initialized a moment ago at the registered price, so the average's
            // first window is the opening price rather than an empty slot read as tick zero.
            _averages[poolId] = TickAverage({
                // A tick times 1e18 is far inside an int128.
                // forge-lint: disable-next-line(unsafe-typecast)
                scaled: int128(int256(_tick(poolId)) * AVERAGE_SCALE),
                updatedAt: uint64(block.timestamp)
            });
            emit LaunchSeeded(poolId, plan.liquidity, plan.tickLower, plan.tickUpper);
        } else if (state.phase == Phase.Graduated) {
            (int24 fullLower, int24 fullUpper) = PoolMath.fullRangeTicks(TICK_SPACING);
            if (
                state.liquidity != 0 || params.tickLower != fullLower
                    || params.tickUpper != fullUpper || params.salt == bytes32(0)
                    || params.liquidityDelta <= 0
            ) revert WrongSeedPosition();
            permanentPositionSalt[poolId] = params.salt;
            uint128 liquidity = uint256(params.liquidityDelta).toUint128();
            state.phase = Phase.Locked;
            state.liquidity = liquidity;
            emit GraduationSettled(poolId, liquidity);
        } else if (state.phase == Phase.Locked) {
            // A deposit of the launch's fee liquidity. Its whole range has to sit on the quote
            // side of the live price, so it holds no launch token and the add moves nothing. Its
            // salt may be neither zero, which the PositionManager never uses, nor the permanent
            // NFT's, so the permanent position's liquidity, which is what `state.liquidity`
            // records, can never change.
            int24 tick = _tick(poolId);
            if (
                params.salt == bytes32(0) || params.salt == permanentPositionSalt[poolId]
                    || (Currency.unwrap(key.currency0) == config.quote
                            ? params.tickLower <= tick
                            : params.tickUpper > tick)
            ) revert WrongSeedPosition();
        } else {
            revert LiquidityClosed();
        }
        return IHooks.beforeAddLiquidity.selector;
    }

    /// @dev Principal can leave only when the entire curve position retires at graduation.
    ///      Once locked, the permanent position and every fee-liquidity deposit are permanent.
    ///      Zero-delta fee collection remains available on the permanent position alone, as on
    ///      `QuoteFeeHook`; a deposit is refused even that, and with a zero pool fee it would
    ///      collect nothing.
    function beforeRemoveLiquidity(
        address sender,
        PoolKey calldata key,
        IPoolManager.ModifyLiquidityParams calldata params,
        bytes calldata
    ) external returns (bytes4) {
        if (msg.sender != address(POOL_MANAGER)) revert NotPoolManager();
        PoolId poolId = key.toId();
        LaunchConfig storage config = _config(poolId);
        LaunchState storage state = _states[poolId];
        _checkLiquidityCaller(sender, config.locker, state.phase == Phase.Locked);
        if (params.liquidityDelta > 0) revert WrongSeedPosition();
        if (params.liquidityDelta == 0) {
            int24 lower;
            int24 upper;
            if (state.phase == Phase.Trading) {
                lower = _plans[poolId].tickLower;
                upper = _plans[poolId].tickUpper;
            } else if (state.phase == Phase.Locked) {
                (lower, upper) = PoolMath.fullRangeTicks(TICK_SPACING);
            } else {
                revert StillLocked();
            }
            if (
                state.liquidity == 0 || params.tickLower != lower || params.tickUpper != upper
                    || params.salt != permanentPositionSalt[poolId]
            ) revert WrongSeedPosition();
            return IHooks.beforeRemoveLiquidity.selector;
        }
        if (state.phase == Phase.Graduated) {
            // The curve position comes out whole or not at all. A partial retirement would leave
            // the market trading a curve nobody registered, which is the one thing every guard
            // above exists to prevent.
            SeedPlan storage plan = _plans[poolId];
            if (
                params.tickLower != plan.tickLower || params.tickUpper != plan.tickUpper
                    || params.salt != bytes32(0)
                    || uint256(-params.liquidityDelta) != state.liquidity
            ) revert WrongSeedPosition();
            // The raise, recorded off the position that is about to leave rather than off the
            // reading `graduate` took. This is the quote the locker is about to receive, at the
            // price and the liquidity the removal itself will settle at, so what the launch says
            // it raised and what the locker has in hand are the same number.
            state.raisedQuote = realQuote(poolId);
            emit GraduationRaiseSettled(poolId, state.raisedQuote);
        } else {
            // A locked position has no principal exit, regardless of custody or elapsed time.
            revert StillLocked();
        }

        uint256 removed = uint256(-params.liquidityDelta);
        // The cast only runs when `removed` is below `state.liquidity`, which is a `uint128`.
        // forge-lint: disable-next-line(unsafe-typecast)
        state.liquidity = removed >= state.liquidity ? 0 : state.liquidity - uint128(removed);
        return IHooks.beforeRemoveLiquidity.selector;
    }

    /// Only the registered locker can seed or retire the curve. At settlement and after it,
    /// the configured manager must also report that same locker as its original caller. Merely
    /// admitting the manager address would let every user create positions in this pool, which
    /// matters more here than on `QuoteFeeHook`: a locked pool still takes deposits.
    function _checkLiquidityCaller(address sender, address locker, bool permanent) private view {
        address positionManager = POSITION_MANAGER;
        if (permanent) {
            if (
                sender != positionManager
                    || ILaunchPositionManager(positionManager).msgSender() != locker
            ) revert NotLocker();
        } else if (sender != locker) {
            revert NotLocker();
        }
    }

    /// @dev A launch trades from the block its liquidity lands in until the raise closes, and
    ///      again from the block the permanent position lands in. A swap at any other moment is
    ///      refused, for the same three reasons `LaunchHook.beforeSwap` gives. A swap that is
    ///      admitted first moves the pool's average tick, from the price the pool held before it.
    ///
    ///      No longer `view`: on an exact-in buy and an exact-out sell, the quote is the swap's
    ///      **specified** side, and `beforeSwapReturnDelta` is the only way a hook may take a cut
    ///      of that side. It reduces the amount the pool actually swaps (an exact-in buy) or
    ///      raises the amount the pool must pay out (an exact-out sell) by the fee, and mints the
    ///      difference to itself as an ERC-6909 claim exactly the way `afterSwap` already does for
    ///      the other two shapes. `_charge` runs the same tax-then-fee-then-creator-tax split
    ///      either way; only which hook callback calls it, and on what side, has moved.
    ///
    ///      The exact-output-buy refusal below is unchanged from `LaunchHook`, and deliberately
    ///      so. It used to be the only way to avoid taxing an exact-output buy's quote leg at a
    ///      rate the curve's nonlinearity made worth many times an exact-input buy's; that reason
    ///      is gone once the tax can be taken from the quote on every shape, but lifting the
    ///      refusal is a separate change from moving the fee, and this one keeps it in place.
    function beforeSwap(
        address sender,
        PoolKey calldata key,
        IPoolManager.SwapParams calldata params,
        bytes calldata
    ) external returns (bytes4, BeforeSwapDelta, uint24) {
        if (msg.sender != address(POOL_MANAGER)) revert NotPoolManager();
        PoolId poolId = key.toId();
        LaunchState storage state = _states[poolId];
        Phase phase = state.phase;
        // Only a funded curve or permanent position can trade. An empty pool must never move
        // a price that terminals could report as a funded trade.
        if (phase == Phase.Trading || phase == Phase.Locked) {
            if (state.liquidity == 0) revert NotTrading();
        } else {
            revert NotTrading();
        }
        _observe(poolId);
        // A positive `amountSpecified` is v4's exact-output swap: the caller names what they
        // receive and the pool decides what they pay.
        if (params.amountSpecified > 0 && _taxedBuy(poolId, key, sender, params.zeroForOne)) {
            revert ExactOutputClosed();
        }

        return (IHooks.beforeSwap.selector, _chargeSpecifiedQuote(poolId, key, params, sender), 0);
    }

    /// The fee on the two swap shapes where the quote is the swap's specified side: an exact-in
    /// buy and an exact-out sell. v4 flips which side is specified on an exact-output swap, so
    /// testing for it here is the same test `_charge` always ran, read one step earlier. Returns
    /// `ZERO_DELTA` on the other two shapes, which `afterSwap` charges instead.
    ///
    /// Split out of `beforeSwap` itself, which already carries the phase and tax-window checks:
    /// combined into one function the locals below leave solc no way to lay out the stack.
    function _chargeSpecifiedQuote(
        PoolId poolId,
        PoolKey calldata key,
        IPoolManager.SwapParams calldata params,
        address sender
    ) private returns (BeforeSwapDelta) {
        LaunchConfig storage config = _configs[poolId];
        bool quoteIsCurrency0 = Currency.unwrap(key.currency0) == config.quote;
        bool exactInput = params.amountSpecified < 0;
        if ((exactInput == params.zeroForOne) != quoteIsCurrency0) {
            return BeforeSwapDeltaLibrary.ZERO_DELTA;
        }

        uint256 grossQuote = uint256(exactInput ? -params.amountSpecified : params.amountSpecified);
        uint256 total = _charge(
            poolId,
            sender,
            Currency.wrap(config.quote),
            params.zeroForOne == quoteIsCurrency0,
            grossQuote
        );
        if (total == 0) return BeforeSwapDeltaLibrary.ZERO_DELTA;
        // Positive on both shapes: an exact-in buy's `amountToSwap` moves from `-grossQuote`
        // toward zero (the pool swaps less), and an exact-out sell's moves further from zero
        // (the pool must pay out more, and keeps the difference). v4 checks the result cannot
        // cross zero, so a fee that would consume the whole specified amount reverts there
        // rather than silently flipping the trade's direction.
        return toBeforeSwapDelta(total.toInt128(), 0);
    }

    /// Whether this swap is a buy the opening tax would charge: quote into the pool and launch
    /// token out, by a caller the launch did not exempt, at a moment the rate is still above zero.
    /// The same three conditions `_charge` applies, read one step earlier.
    ///
    /// It is the test an exact-output buy is refused on. `LaunchHook` keeps this refusal because
    /// a hook may take its afterSwap delta only out of the swap's unspecified side, which put the
    /// opening tax on the tokens an exact-input buy receives and on the quote an exact-output buy
    /// pays, and the same rate on those two legs is not the same penalty on a nonlinear curve.
    /// This hook can charge the quote on either shape, which removes that asymmetry, but lifting
    /// the refusal on the strength of it is a separate change: this hook keeps refusing an
    /// exact-output buy for as long as the tax would bite, unchanged from today. A sell is never
    /// taxed and is never refused here, an exempt caller's opening buy is untouched, and exact
    /// output reopens by itself in the second the rate reaches zero.
    function _taxedBuy(PoolId poolId, PoolKey calldata key, address sender, bool zeroForOne)
        private
        view
        returns (bool)
    {
        LaunchConfig storage config = _configs[poolId];
        bool quoteIsCurrency0 = Currency.unwrap(key.currency0) == config.quote;
        if (zeroForOne != quoteIsCurrency0 || _snipeExempt[poolId][sender]) return false;
        return HookFeeMath.snipeBps(
            config.launchedAt, config.snipeWindow, config.snipeMaxBps, block.timestamp
        ) != 0;
    }

    /// @dev The fee and the opening tax, taken out of the swap's quote side always, plus the
    ///      range guard. `beforeSwap` already took them on an exact-in buy and an exact-out sell;
    ///      this only fires on the other two shapes, where the quote is the swap's unspecified
    ///      side and `afterSwapReturnDelta` is what lets a hook take it. The tax is charged first
    ///      and the fee on what is left, which is the order the curve rail used and the order
    ///      `beforeSwap` applies too.
    function afterSwap(
        address sender,
        PoolKey calldata key,
        IPoolManager.SwapParams calldata params,
        BalanceDelta delta,
        bytes calldata
    ) external returns (bytes4, int128) {
        if (msg.sender != address(POOL_MANAGER)) revert NotPoolManager();
        PoolId poolId = key.toId();
        _config(poolId);
        _requireInRange(poolId, _states[poolId].phase);
        return
            (IHooks.afterSwap.selector, _chargeUnspecifiedQuote(poolId, key, params, delta, sender));
    }

    /// The fee on the two swap shapes where the quote is the swap's unspecified side: an
    /// exact-in sell and an exact-out buy. The other two are `beforeSwap`'s, and charging them
    /// again here would tax one trade twice, in two currencies, so this only fires when the
    /// unspecified side (whatever it turns out to be) is the quote; the launch-token case
    /// returns zero and leaves the trade alone.
    ///
    /// Split out of `afterSwap` itself for the same reason `_chargeSpecifiedQuote` is split out
    /// of `beforeSwap`: combined into one function the locals leave solc no way to lay out the
    /// stack.
    function _chargeUnspecifiedQuote(
        PoolId poolId,
        PoolKey calldata key,
        IPoolManager.SwapParams calldata params,
        BalanceDelta delta,
        address sender
    ) private returns (int128) {
        (bool isCurrency1, uint256 amount) = HookFeeMath.unspecified(
            delta, params.amountSpecified, params.zeroForOne
        );
        if (amount == 0) return 0;

        LaunchConfig storage config = _configs[poolId];
        bool quoteIsCurrency0 = Currency.unwrap(key.currency0) == config.quote;
        if (isCurrency1 == quoteIsCurrency0) return 0;

        uint256 total = _charge(
            poolId,
            sender,
            Currency.wrap(config.quote),
            params.zeroForOne == quoteIsCurrency0,
            amount
        );
        return total.toInt128();
    }

    /// The whole of what a swap owes the launch, in the quote: the opening tax first, then the
    /// trade fee and the creator's tax on what is left, which is the order the curve rail applied.
    /// The fee and the tax are charged on the same base, so a creator moving their slider changes
    /// what a trader pays and nothing else.
    ///
    /// Called from `beforeSwap` on the quote's specified shapes and from `afterSwap` on its
    /// unspecified ones, with the same four arguments either way: `_charge` and `_settle` do not
    /// know or care which callback reached them, because a launch's payout is the same figure
    /// whichever side of the swap the currency happened to be moving on.
    /// @param isBuy Whether the swap moved quote into the pool and the launch token out.
    function _charge(PoolId poolId, address sender, Currency currency, bool isBuy, uint256 amount)
        private
        returns (uint256 total)
    {
        LaunchConfig storage config = _configs[poolId];

        uint256 taxBps = isBuy && !_snipeExempt[poolId][sender]
            ? HookFeeMath.snipeBps(
                config.launchedAt, config.snipeWindow, config.snipeMaxBps, block.timestamp
            )
            : 0;
        uint256 tax = HookFeeMath.share(amount, taxBps);
        uint256 fee = HookFeeMath.share(amount - tax, config.tradeFeeBps);
        uint256 creatorTax = HookFeeMath.share(amount - tax, config.creatorTaxBps);
        total = tax + fee + creatorTax;
        if (total == 0) return 0;

        // Settled as a claim rather than a transfer: nothing leaves the PoolManager during a
        // swap, so no recipient's token can revert somebody else's trade.
        POOL_MANAGER.mint(address(this), currency.toId(), total);
        _settle(poolId, config, Currency.unwrap(currency), tax, taxBps, creatorTax, fee);
    }

    /// Every leg of a charge, credited off one resolution of the launch's payout addresses.
    ///
    /// All three run through here rather than the tax keeping a path of its own, because
    /// `treasury` reaches into the launchpad on every call and asking it twice in one swap pays
    /// for the same answer twice. `currencyToken` is always the quote on this hook, so the
    /// `BURN_SINK` branch below never fires in practice; it stays because `_settle` is otherwise
    /// identical to `LaunchHook`'s and a launch-token-denominated tax is `InvalidConfig` to
    /// register, not something this function should assume can never reach it.
    ///
    /// The creator's tax is credited whole and never reaches the split below it. That is the
    /// point of it: the trade fee is the platform's charge and the creator takes a share, and
    /// this is the creator's own charge and the platform takes none of it.
    ///
    /// The trade fee's third leg, the launch locker's, is a credit like the other two and claimed
    /// the same way, so a trade still moves nothing.
    function _settle(
        PoolId poolId,
        LaunchConfig storage config,
        address currencyToken,
        uint256 tax,
        uint256 taxBps,
        uint256 creatorTax,
        uint256 fee
    ) private {
        address treasuryTo = treasury(poolId);
        if (tax != 0) {
            address to = currencyToken == config.token ? BURN_SINK : treasuryTo;
            _credit(currencyToken, to, tax);
            emit SnipeTaxCharged(poolId, currencyToken, to, tax, taxBps);
        }
        address creatorTo = config.creatorFeeRecipient;
        if (creatorTax != 0) {
            _credit(currencyToken, creatorTo, creatorTax);
            emit CreatorTaxCharged(poolId, currencyToken, creatorTo, creatorTax);
        }
        if (fee == 0) return;

        // The creator is paid from the launch's first trade and for the rest of its life. A
        // creator who earns nothing until graduation earns nothing on the launches that never
        // reach it, which is most of them, and the curve is where their work actually happens.
        uint256 creatorShare = HookFeeMath.share(fee, config.creatorFeeBps);
        if (creatorShare != 0) {
            _credit(currencyToken, creatorTo, creatorShare);
            emit TradeFeeCharged(poolId, currencyToken, creatorTo, creatorShare);
        }
        uint256 treasuryShare = HookFeeMath.share(fee, TREASURY_SHARE_BPS);
        if (treasuryShare != 0) {
            _credit(currencyToken, treasuryTo, treasuryShare);
            emit TradeFeeCharged(poolId, currencyToken, treasuryTo, treasuryShare);
        }
        // Both shares above are floored and `creatorFeeBps` is held to what the treasury leaves,
        // so this never underflows, and the odd units of every split stay in the market.
        uint256 liquidityShare = fee - creatorShare - treasuryShare;
        if (liquidityShare != 0) {
            address lockerTo = config.locker;
            _credit(currencyToken, lockerTo, liquidityShare);
            emit TradeFeeCharged(poolId, currencyToken, lockerTo, liquidityShare);
        }
    }

    /// A bounded position has ends, and v4 moves the price past them for free because there is no
    /// liquidity there to charge. A swap that would end outside the curve is refused, so the
    /// price a terminal reads is always one somebody paid.
    function _requireInRange(PoolId poolId, Phase phase) private view {
        if (phase != Phase.Trading && phase != Phase.Graduated) return;
        SeedPlan storage plan = _plans[poolId];
        (uint160 sqrtPriceX96,,,) = POOL_MANAGER.getSlot0(poolId);
        if (
            sqrtPriceX96 < TickMath.getSqrtPriceAtTick(plan.tickLower)
                || sqrtPriceX96 > TickMath.getSqrtPriceAtTick(plan.tickUpper)
        ) revert CurveRangeExceeded();
    }

    /// @inheritdoc ILaunchHook
    function graduate(PoolId poolId) external {
        LaunchConfig storage config = _config(poolId);
        // Closing the raise and settling it are one decision, so they are one caller. Swaps are
        // refused from this call until the permanent position lands and there is no way back to
        // `Trading`, so a stranger who could close the raise on its own could shut a market for
        // everyone whenever the settlement is unavailable: a stock quote whose issuer has blocked
        // the locker leaves the market tradeable and the settlement impossible. The locker's
        // `settleGraduation` stays open to anyone and reverts whole when the settlement fails, so
        // finishing a graduation is still nobody's privilege; leaving one half done is no longer
        // anybody's option.
        if (msg.sender != config.locker) revert NotLocker();
        LaunchState storage state = _states[poolId];
        if (state.phase != Phase.Trading) revert AlreadyGraduated();
        // The tax counts toward nothing here, but the window still has to close before the raise
        // is called done: a launch whose opening minute is taxed at 99% has not found its price.
        if (block.timestamp < uint256(config.launchedAt) + config.snipeWindow) {
            revert SnipeWindowOpen();
        }
        uint256 raised = realQuote(poolId);
        if (raised < config.graduationQuote) revert BelowThreshold();

        // Swaps stop here and reopen when the permanent position lands. `raised` is what the
        // position holds at this price; `beforeRemoveLiquidity` records it again off the removal
        // itself, and with trading closed between the two they agree.
        state.phase = Phase.Graduated;
        state.raisedQuote = raised;
        emit Graduated(poolId, raised, config.graduationQuote);
    }

    /// @inheritdoc ILaunchHook
    function recordContribution(PoolId poolId, uint256 amount) external {
        LaunchConfig storage config = _config(poolId);
        if (msg.sender != config.contributor || config.contributor == address(0)) {
            revert NotContributor();
        }
        LaunchState storage state = _states[poolId];
        if (state.phase != Phase.Registered && state.phase != Phase.Trading) {
            revert AlreadyGraduated();
        }
        uint256 total = state.contributedQuote + amount;
        state.contributedQuote = total;
        emit ContributionRecorded(poolId, msg.sender, amount, total);
    }

    /// @notice Take what this hook owes you. `NothingOwed()` at zero.
    function claim(address token) external nonReentrant returns (uint256 amount) {
        return _claim(token, msg.sender);
    }

    /// @notice Take what this hook owes `account` and pay it to `account`. Permissionless, and
    ///         it never pays anyone but `account`, which is how the treasury's fees are swept
    ///         without the treasury holding a key that touches a launch, and how the opening
    ///         tax reaches the burn sink.
    function claimFor(address token, address account)
        external
        nonReentrant
        returns (uint256 amount)
    {
        return _claim(token, account);
    }

    function _claim(address token, address account) private returns (uint256 amount) {
        amount = owed[token][account];
        if (amount == 0) revert NothingOwed();
        owed[token][account] = 0;
        totalOwed[token] -= amount;
        claimed[token][account] += amount;
        bytes memory raw = abi.encode(token, account, amount);
        _callbackHash = keccak256(raw);
        POOL_MANAGER.unlock(raw);
        if (_callbackHash != bytes32(0)) revert CallbackNotConsumed();
        emit Claimed(token, account, amount);
    }

    /// @dev The one unlock this contract opens: burn the claim the fee was settled as, and take
    ///      the underlying straight to the account it is owed to. A recipient whose issuer has
    ///      blocked them reverts here, in their own transaction, and their balance stays owed.
    function unlockCallback(bytes calldata raw) external returns (bytes memory) {
        if (msg.sender != address(POOL_MANAGER)) revert NotPoolManager();
        bytes32 expected = _callbackHash;
        if (expected == bytes32(0) || keccak256(raw) != expected) revert InvalidCallback();
        delete _callbackHash;

        (address token, address account, uint256 amount) =
            abi.decode(raw, (address, address, uint256));
        Currency currency = Currency.wrap(token);
        POOL_MANAGER.burn(address(this), currency.toId(), amount);
        POOL_MANAGER.take(currency, account, amount);
        return "";
    }

    function _credit(address token, address account, uint256 amount) private {
        owed[token][account] += amount;
        totalOwed[token] += amount;
        emit Credited(token, account, amount);
    }

    /// @notice The payout address for this launch: the launchpad's current one, or the one
    ///         recorded at registration if the launchpad no longer answers.
    function treasury(PoolId poolId) public view returns (address) {
        LaunchConfig storage config = _configs[poolId];
        address current = _liveTreasury(config.launchpad);
        return current == address(0) ? config.treasury : current;
    }

    /// The launchpad's `treasury()`, or zero when it has no code, reverts, or answers with
    /// anything but one word. `try` alone catches only the revert: an answer of the wrong shape
    /// would fail to decode in the caller and take every swap on the launch down with it.
    function _liveTreasury(address launchpad) private view returns (address) {
        if (launchpad.code.length == 0) return address(0);
        (bool ok, bytes memory answer) =
            launchpad.staticcall(abi.encodeCall(ITokenLaunchpad.treasury, ()));
        if (!ok || answer.length != 32) return address(0);
        return abi.decode(answer, (address));
    }

    function configOf(PoolId poolId) external view returns (LaunchConfig memory) {
        return _configs[poolId];
    }

    function planOf(PoolId poolId) external view returns (SeedPlan memory) {
        return _plans[poolId];
    }

    function stateOf(PoolId poolId) external view returns (LaunchState memory) {
        return _states[poolId];
    }

    /// @inheritdoc ILaunchHook
    function realQuote(PoolId poolId) public view returns (uint256) {
        LaunchState storage state = _states[poolId];
        if (state.phase == Phase.None) return 0;
        if (state.phase == Phase.Locked) return state.raisedQuote;
        if (state.phase == Phase.Registered) return state.contributedQuote;
        // The curve position has been retired and the settled figure recorded. There is no
        // geometry left to read the raise off, so the record is the answer from here on.
        if (state.phase == Phase.Graduated && state.liquidity == 0) return state.raisedQuote;

        SeedPlan storage plan = _plans[poolId];
        (uint160 sqrtPriceX96,,,) = POOL_MANAGER.getSlot0(poolId);
        bool quoteIsCurrency0 = _configs[poolId].quote < _configs[poolId].token;
        uint256 held = SeedMath.quoteHeld(
            sqrtPriceX96,
            TickMath.getSqrtPriceAtTick(plan.tickLower),
            TickMath.getSqrtPriceAtTick(plan.tickUpper),
            state.liquidity,
            quoteIsCurrency0
        );
        return held + state.contributedQuote;
    }

    function graduationQuote(PoolId poolId) external view returns (uint256) {
        return _configs[poolId].graduationQuote;
    }

    function graduationReady(PoolId poolId) external view returns (bool) {
        LaunchConfig storage config = _configs[poolId];
        if (_states[poolId].phase != Phase.Trading) return false;
        if (block.timestamp < uint256(config.launchedAt) + config.snipeWindow) return false;
        return realQuote(poolId) >= config.graduationQuote;
    }

    function snipeTaxBps(PoolId poolId) external view returns (uint256) {
        LaunchConfig storage config = _configs[poolId];
        return HookFeeMath.snipeBps(
            config.launchedAt, config.snipeWindow, config.snipeMaxBps, block.timestamp
        );
    }

    function snipeExempt(PoolId poolId, address account) external view returns (bool) {
        return _snipeExempt[poolId][account];
    }

    function poolIdOfToken(address token) external view returns (PoolId) {
        return _poolIdOfToken[token];
    }

    /// @notice The pool's time-weighted tick as of this second, rounded toward zero: the stored
    ///         average, advanced by the live tick for the time since a swap last moved it. A
    ///         price first reached in this block has had no time to count, so it carries no
    ///         weight here, however far it moved.
    function averageTick(PoolId poolId) external view returns (int24) {
        // Between the stored average and a live tick, so it fits an int24.
        // forge-lint: disable-next-line(unsafe-typecast)
        return int24(_advance(_averages[poolId], _tick(poolId)) / AVERAGE_SCALE);
    }

    /// Move the pool's average toward the tick it held since the last swap. Called before the
    /// swap, so the tick read is the price that held, and only once a second: a later swap in
    /// the same second has no elapsed time to weigh.
    function _observe(PoolId poolId) private {
        TickAverage memory average = _averages[poolId];
        if (average.updatedAt == block.timestamp) return;
        _averages[poolId] = TickAverage({
            scaled: _advance(average, _tick(poolId)), updatedAt: uint64(block.timestamp)
        });
    }

    /// `average + (tick - average) * min(elapsed, AVERAGE_PERIOD) / AVERAGE_PERIOD`, scaled. A
    /// pool left alone for a whole period reads as its live tick.
    function _advance(TickAverage memory average, int24 tick) private view returns (int128) {
        uint256 elapsed = block.timestamp - average.updatedAt;
        if (elapsed > AVERAGE_PERIOD) elapsed = AVERAGE_PERIOD;
        int256 scaled = average.scaled;
        int256 moved = (int256(tick) * AVERAGE_SCALE - scaled) * int256(elapsed)
            / int256(uint256(AVERAGE_PERIOD));
        // Between the stored average and the scaled tick, both of which fit.
        // forge-lint: disable-next-line(unsafe-typecast)
        return int128(scaled + moved);
    }

    function _tick(PoolId poolId) private view returns (int24 tick) {
        (, tick,,) = POOL_MANAGER.getSlot0(poolId);
    }

    /// @inheritdoc ILaunchHook
    function setCreatorFeeRecipient(PoolId poolId, address recipient) external {
        LaunchConfig storage config = _config(poolId);
        // Only the address the income is going to may redirect it, which for a launch nobody has
        // moved yet is the creator. A launch registered with no creator has nobody holding that
        // right, and no transaction comes from the zero address, so its fee splits between the
        // treasury and its locker, 30 and 70, for good.
        if (msg.sender != config.creatorFeeRecipient) revert NotCreator();
        if (recipient == address(0)) revert ZeroAddress();
        config.creatorFeeRecipient = recipient;
        // A recipient the launch trades through would otherwise pay the opening tax on the
        // launch's own routing, which is the same reason the creator is exempted at registration.
        _snipeExempt[poolId][recipient] = true;
        emit CreatorFeeRecipientSet(poolId, msg.sender, recipient);
    }

    function _config(PoolId poolId) private view returns (LaunchConfig storage config) {
        config = _configs[poolId];
        if (config.token == address(0)) revert UnknownPool();
    }

    /// No other hook callback is enabled by this contract's address, so none is ever invoked.
    /// A call to any other selector is not part of a Ripples launch and is refused.
    fallback() external {
        revert NotOurPool();
    }
}
