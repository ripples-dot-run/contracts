// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {
    ILaunchPositionManager,
    ILaunchPositionManagerConfig
} from "../interfaces/ILaunchPositionManager.sol";
import { CompoundLiquidity } from "../libraries/CompoundLiquidity.sol";
import { CurveCut } from "../libraries/CurveCut.sol";
import { ClaimsSettlement } from "../libraries/ClaimsSettlement.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { ReentrancyGuard } from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import { IPoolManager } from "v4-core/src/interfaces/IPoolManager.sol";
import { IUnlockCallback } from "v4-core/src/interfaces/callback/IUnlockCallback.sol";
import { StateLibrary } from "v4-core/src/libraries/StateLibrary.sol";
import { TickMath } from "v4-core/src/libraries/TickMath.sol";
import { BalanceDelta, BalanceDeltaLibrary } from "v4-core/src/types/BalanceDelta.sol";
import { Currency } from "v4-core/src/types/Currency.sol";
import { PoolId } from "v4-core/src/types/PoolId.sol";
import { PoolKey } from "v4-core/src/types/PoolKey.sol";
import { PoolMath } from "../libraries/PoolMath.sol";
import { ITokenLaunchpad } from "../interfaces/ITokenLaunchpad.sol";
import { IPullEscrow } from "../interfaces/IPullEscrow.sol";
import { ILaunchHook, Phase, SeedPlan } from "../hook/interfaces/ILaunchHook.sol";
import { IEtherAllocationVesting } from "./EtherLocker.sol";
import { IFeeLiquidityClaims, IFeeLiquidityLaunchpad } from "./FeeLiquidityLocker.sol";

/// @notice `FeeLiquidityLocker` with the launch token held inside the PoolManager from the first
///         block: every token the launch has promised is an ERC-6909 claim of this contract's,
///         never a token balance.
///
/// The seed's own unlock pays the curve's tokens and the rest of what the factory supplied into
/// the PoolManager, and mints the rest as this contract's claims: the reserve the permanent
/// position pairs and, on a linked launch, the minters' slice. Tokens a linked collection's
/// contribution buys are minted as claims too. At graduation the claims are burned inside the
/// settlement's unlock, the reserve into the permanent position and the minters' part out to
/// them, so the settlement is the one `FeeLiquidityLocker` makes, to the unit. Token trackers
/// read the pool holding the supply and this contract holding none of it.
///
/// Every amount comes from this contract's counters (`tokenReserve`, `allocationSlice`,
/// `minterTokens`) and never from a balance. Claims anybody else mints or transfers to it are
/// never burned, and tokens sent to it are `free` and go to the treasury through `sweepToken`;
/// neither changes what the launch settles.
///
/// What follows is `FeeLiquidityLocker`'s own account, which holds unchanged for the quote:
///
/// `EtherLocker` with one more source of quote: the share of every trade fee that
/// `FeeLiquidityHook` credits to this contract. Everything `EtherLocker` and `LPLocker` say about
/// custody, the curve, the permanent position and `free` still holds; read them first. Four things
/// are different:
///
/// **The fee's liquidity share joins the permanent position.** `settleGraduation` claims what the
/// hook holds for this launch before it opens its own unlock, so that quote is part of `free` and
/// pairs with the token reserve like the raise does. Quote the position cannot pair stays here
/// for the first deposit rather than going to the treasury.
///
/// **After graduation it is deposited, never withdrawn.** `compound` claims what has accrued
/// since, and mints it as a quote-only position through the PositionManager to the dead address,
/// one tick step beyond both the live price and the pool's time-weighted average on the quote
/// side (see `CompoundLiquidity`). Only the factory's compounder may call it, so the moment is a
/// keeper's decision; where the money goes, and at what price, is not anybody's.
///
/// **A launch that never graduates gives its share up.** From `RELEASE_AFTER` past the seed,
/// `release` sends the share this contract has received to the treasury, so a raise that never
/// closes does not hold it forever. A later graduation pairs whatever the market earns after.
///
/// **No escrow of its own.** Every share of the trade fee is the hook's to pay and no position
/// here earns a pool fee, so nothing is ever credited on this contract's ledger.
///
/// The quote is never swept. Every unit of it this contract holds is the market's: the raise, the
/// fee's liquidity share, or the rounding of one of them. `sweepNative` and `sweepToken` refuse
/// it, and the one way any of it reaches the treasury is `release`.
contract FeeLiquidityClaimsLocker is IUnlockCallback, IPullEscrow, ReentrancyGuard {
    using BalanceDeltaLibrary for BalanceDelta;
    using SafeERC20 for IERC20;
    using StateLibrary for IPoolManager;

    address public constant BURN_SINK = 0x000000000000000000000000000000000000dEaD;
    /// How long a launch has to graduate before its liquidity share goes to the treasury: a
    /// month is many times what a launch that is going to graduate takes.
    uint64 public constant RELEASE_AFTER = 30 days;
    IPoolManager public immutable POOL_MANAGER;
    address public immutable HOOK;
    /// Canonical v4 NFT manager, fixed from the hook at construction. `FeeLiquidityHook`
    /// registers no launch without one, so on this generation it is never zero.
    address public immutable POSITION_MANAGER;
    /// The permanent LP NFT held by BURN_SINK after graduation; zero while on the curve. The
    /// deposits `compound` makes are NFTs of their own and never replace this one.
    uint256 public positionTokenId;
    address public immutable FACTORY;
    address public immutable TOKEN;
    /// The asset the launch settles in. `address(0)` is the chain's own coin.
    address public immutable QUOTE;
    address public immutable TREASURY;
    address public immutable CREATOR;
    uint64 public immutable UNLOCK_AT;

    bool public seeded;
    bool public settled;
    bool public openingBought;
    /// The second trading opened, which is the second the hook's own launch clock started: both
    /// are set by the seed.
    uint64 public launchedAt;
    /// Every unit of the liquidity share `release` has sent to the treasury.
    uint256 public released;
    PoolKey private _key;
    int24 public tickLower;
    int24 public tickUpper;
    uint128 public liquidity;
    /// The three promises on the token side, each held as this contract's claims in the
    /// PoolManager and never as a token balance: the unsold reserve, the minters' slice, and the
    /// tokens their contributions bought, handed to the vesting with the slice at graduation.
    uint256 public tokenReserve;
    uint256 public allocationSlice;
    uint256 public minterTokens;
    address public allocationVesting;
    address public linkedCollection;
    mapping(address collection => bool) public isLinkedCollection;
    address[] public linkedCollections;
    bool public wavesOpen;
    bytes32 private _callbackHash;

    enum Job {
        Liquidity,
        Settle,
        Buy,
        Compound
    }

    struct CallbackData {
        PoolKey key;
        int24 tickLower;
        int24 tickUpper;
        int256 liquidityDelta;
        uint256 amount0Limit;
        uint256 amount1Limit;
        /// The tokens the factory sent: what the curve does not take is parked as claims.
        uint256 supplied;
    }

    struct BuyData {
        PoolKey key;
        bool quoteIsCurrency0;
        uint256 quoteIn;
        uint256 minTokensOut;
        address recipient;
    }

    event PermanentPositionBurned(
        bytes32 indexed poolId,
        address indexed positionManager,
        uint256 indexed tokenId,
        uint128 liquidity
    );
    event Seeded(bytes32 indexed poolId, uint128 liquidity, uint256 amount0, uint256 amount1);
    event GraduationSettled(
        bytes32 indexed poolId, uint128 liquidity, uint256 raisedQuote, uint256 burned
    );
    event AllocationSet(address indexed vesting, address indexed collection, uint256 slice);
    event WaveLinked(address indexed collection, uint256 count);
    /// A collection's routed mint revenue, spent on the curve for its minters. `quoteIn` is what
    /// the collection sent, `spent` what the curve took (the rest went back to the collection as
    /// revenue), `tokensOut` what the minters now hold here.
    event Contributed(address indexed from, uint256 quoteIn, uint256 spent, uint256 tokensOut);
    event OpeningBuy(address indexed recipient, uint256 quoteIn, uint256 tokensOut);
    event TokenSwept(address indexed token, address indexed to, uint256 amount);
    /// Fee liquidity deposited as a permanent quote-only position. `amount` is the quote the
    /// position took; `tokenId` is its PositionManager NFT, owned by the dead address.
    event Compounded(
        bytes32 indexed poolId,
        uint256 indexed tokenId,
        uint256 amount,
        int24 tickLower,
        int24 tickUpper,
        uint128 liquidity
    );
    /// A launch that had not graduated by `RELEASE_AFTER` sent `amount` of its liquidity share,
    /// in the quote, to `treasury`.
    event Released(bytes32 indexed poolId, address indexed treasury, uint256 amount);

    error NotFactory();
    error NotCollection();
    error WavesClosed();
    error AlreadyLinked();
    error NotPoolManager();
    error NotAContract();
    error AlreadySeeded();
    error NotSeeded();
    error AlreadySettled();
    error NotGraduated();
    error NotAuthorized();
    error ZeroLiquidity();
    error SlippageExceeded();
    error UnexpectedDebt();
    error InvalidCallback();
    error CallbackNotConsumed();
    error TransferMismatch();
    error NothingToSweep();
    error NothingToCollect();
    error AllocationAlreadySet();
    error AllocationUnset();
    error AlreadyBought();
    error InsufficientOutput();
    /// The value sent with a payable call is not the amount the call named, or value was sent
    /// to a launch that settles in an ERC-20.
    error WrongPayment();
    error NativeTransferFailed();
    error NotCompounder();
    error NotLocked();
    /// Less quote is on hand than the factory's minimum for one deposit, or the factory has
    /// closed deposits in this quote.
    error BelowMinimum();
    /// The quote belongs to the market and no sweep may move it.
    error QuoteNotSweepable();
    /// The launch opened less than `RELEASE_AFTER` ago.
    error ReleaseNotDue();
    /// The raise has cleared its target: settle it, which pairs the share, instead.
    error SettlementDue();
    /// The share received so far has all been released.
    error NothingToRelease();

    constructor(
        IPoolManager poolManager_,
        address hook_,
        address factory_,
        address token_,
        address quote_,
        address treasury_,
        address creator_,
        uint64 unlockAt_
    ) {
        if (
            address(poolManager_) == address(0) || hook_ == address(0) || factory_ == address(0)
                || token_ == address(0) || treasury_ == address(0)
        ) revert NotAuthorized();
        if (
            address(poolManager_).code.length == 0 || hook_.code.length == 0
                || factory_.code.length == 0 || token_.code.length == 0
                || (quote_ != address(0) && quote_.code.length == 0)
        ) revert NotAContract();
        POOL_MANAGER = poolManager_;
        HOOK = hook_;
        address positionManager;
        // Older immutable hooks do not expose NFT custody. New hooks seal this setting before
        // registering their first pool, so every locker in that generation uses the same rail.
        try ILaunchPositionManagerConfig(hook_).POSITION_MANAGER() returns (address configured) {
            positionManager = configured;
        } catch { }
        POSITION_MANAGER = positionManager;
        FACTORY = factory_;
        TOKEN = token_;
        QUOTE = quote_;
        TREASURY = treasury_;
        CREATOR = creator_;
        UNLOCK_AT = unlockAt_;
    }

    /// The PoolManager pays native currency here: the hook's claim of the fee's liquidity share,
    /// and what the permanent position and each deposit leave over. Anything else sent here is
    /// `free` and, on a native launch, goes into the market with the rest.
    receive() external payable { }

    /// @notice Open the pool, put the launch's curve position in it and park every other token
    ///         of the `supplied` ones the factory sent as this contract's claims, in the same
    ///         unlock. `slice` of them are a linked launch's minters'; the rest is the reserve.
    ///         The curve takes at most the plan's tokens and no quote, the limits
    ///         `FeeLiquidityPoolDeployer` hands `LPLocker.seedExact`, whose account this follows.
    function seedExact(
        PoolKey calldata key,
        SeedPlan calldata plan,
        uint256 supplied,
        uint256 slice
    ) external nonReentrant returns (uint128 seededLiquidity) {
        if (msg.sender != FACTORY) revert NotFactory();
        if (seeded) revert AlreadySeeded();
        seeded = true;
        if (plan.liquidity == 0) revert ZeroLiquidity();
        _key = key;
        tickLower = plan.tickLower;
        tickUpper = plan.tickUpper;
        liquidity = plan.liquidity;
        seededLiquidity = plan.liquidity;
        launchedAt = uint64(block.timestamp);

        POOL_MANAGER.initialize(key, plan.sqrtPriceX96);
        bool tokenIsCurrency0 = Currency.unwrap(key.currency0) == TOKEN;
        bytes memory res = _execute(
            Job.Liquidity,
            abi.encode(
                CallbackData({
                    key: key,
                    tickLower: plan.tickLower,
                    tickUpper: plan.tickUpper,
                    liquidityDelta: int256(uint256(plan.liquidity)),
                    amount0Limit: tokenIsCurrency0 ? plan.tokenAmount : 0,
                    amount1Limit: tokenIsCurrency0 ? 0 : plan.tokenAmount,
                    supplied: supplied
                })
            )
        );
        (uint256 used0, uint256 used1, uint256 parked) =
            abi.decode(res, (uint256, uint256, uint256));
        tokenReserve = parked - slice;
        allocationSlice = slice;
        emit Seeded(PoolId.unwrap(key.toId()), plan.liquidity, used0, used1);
    }

    /// @notice The creator's opening buy, inside the launch transaction. A native launch is
    ///         funded by the call's value; an ERC-20 launch by quote the factory already sent
    ///         here. What the curve did not take goes back to `recipient`.
    function openingBuy(uint256 quoteIn, uint256 minTokensOut, address recipient)
        external
        payable
        nonReentrant
        returns (uint256 tokensOut)
    {
        if (msg.sender != FACTORY) revert NotFactory();
        if (!seeded) revert NotSeeded();
        if (openingBought) revert AlreadyBought();
        openingBought = true;
        if (quoteIn == 0 || recipient == address(0)) revert NotAuthorized();
        _requireFunding(quoteIn);

        uint256 spent;
        (tokensOut, spent) = _buy(quoteIn, minTokensOut, recipient);
        if (spent < quoteIn) _transferQuote(recipient, quoteIn - spent);
        emit OpeningBuy(recipient, quoteIn, tokensOut);
    }

    /// @notice Bind the linked collection and its vesting to the slice the seed parked. See
    ///         `LPLocker.setAllocation`.
    function setAllocation(address vesting, address collection, uint256 slice, bool wavesOpen_)
        external
    {
        if (msg.sender != FACTORY) revert NotFactory();
        if (allocationVesting != address(0)) revert AllocationAlreadySet();
        if (
            vesting == address(0) || collection == address(0) || slice == 0
                || slice != allocationSlice
        ) revert AllocationUnset();
        if (vesting.code.length == 0 || collection.code.length == 0) revert NotAContract();
        linkedCollection = collection;
        allocationVesting = vesting;
        wavesOpen = wavesOpen_;
        _addLinkedCollection(collection);
        emit AllocationSet(vesting, collection, slice);
    }

    /// @notice Attach a later wave's collection. See `LPLocker.addWaveCollection`.
    function addWaveCollection(address collection) external {
        if (msg.sender != FACTORY) revert NotFactory();
        if (!wavesOpen) revert WavesClosed();
        if (allocationVesting == address(0)) revert AllocationUnset();
        if (settled) revert AlreadySettled();
        if (collection == address(0)) revert AllocationUnset();
        if (collection.code.length == 0) revert NotAContract();
        if (isLinkedCollection[collection]) revert AlreadyLinked();
        _addLinkedCollection(collection);
    }

    function linkedCollectionCount() external view returns (uint256) {
        return linkedCollections.length;
    }

    /// @notice Spend a linked collection's routed mint revenue on the curve for its minters.
    ///
    ///         A native launch takes it as the call's value; an ERC-20 launch pulls it from the
    ///         collection, which approved it a moment ago. The buy is exact input with the price
    ///         limit at the far end of the curve, so a contribution that lands when little of the
    ///         curve is left buys what there is and the rest goes back to the collection, which
    ///         counts it as ordinary revenue. The tokens stay in the pool as the minters' claims.
    /// @return spent The quote the curve took. `quoteIn - spent` was returned to the caller.
    function contribute(uint256 quoteIn) external payable nonReentrant returns (uint256 spent) {
        if (!isLinkedCollection[msg.sender]) revert NotCollection();
        if (settled) revert AlreadySettled();
        if (quoteIn == 0) revert NotAuthorized();
        if (QUOTE == address(0)) {
            if (msg.value != quoteIn) revert WrongPayment();
        } else {
            if (msg.value != 0) revert WrongPayment();
            _pullExact(IERC20(QUOTE), msg.sender, quoteIn);
        }

        uint256 tokensOut;
        (tokensOut, spent) = _buy(quoteIn, 0, address(this));
        minterTokens += tokensOut;
        if (spent < quoteIn) _transferQuote(msg.sender, quoteIn - spent);
        emit Contributed(msg.sender, quoteIn, spent, tokensOut);
    }

    function graduated() external view returns (bool) {
        Phase phase = ILaunchHook(HOOK).stateOf(_key.toId()).phase;
        return phase == Phase.Graduated || phase == Phase.Locked;
    }

    // solhint-disable-next-line func-name-mixedcase
    function GRADUATION_QUOTE() external view returns (uint256) {
        return ILaunchHook(HOOK).graduationQuote(_key.toId());
    }

    function realQuote() external view returns (uint256) {
        return ILaunchHook(HOOK).realQuote(_key.toId());
    }

    /// @notice Close the raise and put the permanent position in the pool, in one transaction.
    ///         See `LPLocker.settleGraduation` for why it is one transaction and what happens in
    ///         what order, and `EtherLocker.settleGraduation` for the minters' tokens. What is
    ///         new: the fee's liquidity share pairs into the permanent position beside the raise,
    ///         the quote it cannot pair stays here for the first deposit, and the token side comes
    ///         out of this contract's claims. What burns is what the counters say is unpaired,
    ///         never a balance.
    function settleGraduation()
        external
        nonReentrant
        returns (uint128 permanentLiquidity, uint256 burned)
    {
        if (!seeded) revert NotSeeded();
        if (settled) revert AlreadySettled();
        settled = true;

        PoolKey memory key = _key;
        PoolId poolId = key.toId();
        if (ILaunchHook(HOOK).stateOf(poolId).phase == Phase.Trading) {
            ILaunchHook(HOOK).graduate(poolId);
        }
        if (ILaunchHook(HOOK).stateOf(poolId).phase != Phase.Graduated) revert NotGraduated();
        // Swaps stopped at `graduate`, so this is every unit of the fee's liquidity share the
        // curve will ever earn. Claimed here, before this contract opens its own unlock, it is
        // part of `free(QUOTE)` below and pairs with the reserve like the raise does.
        _claimLiquidityShare();

        (int24 fullLower, int24 fullUpper) = PoolMath.fullRangeTicks(key.tickSpacing);
        uint256 reserve = tokenReserve;
        uint256 allocation = allocationSlice + minterTokens;
        tokenReserve = 0;
        allocationSlice = 0;
        minterTokens = 0;

        bytes memory res = _execute(
            Job.Settle,
            abi.encode(
                ClaimsSettlement.Settle({
                    poolManager: POOL_MANAGER,
                    positionManager: ILaunchPositionManager(POSITION_MANAGER),
                    key: key,
                    token: TOKEN,
                    curveLower: tickLower,
                    curveUpper: tickUpper,
                    curveLiquidity: liquidity,
                    fullLower: fullLower,
                    fullUpper: fullUpper,
                    tokenIn: reserve,
                    quoteIn: free(QUOTE),
                    tokenOut: allocation
                })
            )
        );
        (uint256 fitted, uint256 tokenLeft) = abi.decode(res, (uint256, uint256));
        // forge-lint: disable-next-line(unsafe-typecast)
        permanentLiquidity = uint128(fitted);

        tickLower = fullLower;
        tickUpper = fullUpper;
        liquidity = permanentLiquidity;

        // Quote the permanent position could not pair came back here with the unpaired tokens.
        // It stays in `free(QUOTE)` for the first deposit `compound` makes; the tokens burn, with
        // the minters' part when no minter contributed.
        burned = tokenLeft + _payAllocation(allocation);
        if (burned != 0) _transferExact(IERC20(TOKEN), BURN_SINK, burned);

        emit GraduationSettled(
            PoolId.unwrap(poolId),
            permanentLiquidity,
            ILaunchHook(HOOK).stateOf(poolId).raisedQuote,
            burned
        );
    }

    /// The minters' tokens, which the settlement took out of the claims: the reserved slice and
    /// whatever their routed quote bought. Returned unpaid when no minter contributed, in which
    /// case both fall through to the burn.
    function _payAllocation(uint256 amount) private returns (uint256 unpaid) {
        address vesting = allocationVesting;
        if (vesting == address(0) || amount == 0) return amount;
        if (IEtherAllocationVesting(vesting).totalContribution() == 0) return amount;
        _transferExact(IERC20(TOKEN), vesting, amount);
        IEtherAllocationVesting(vesting).onGraduation(amount);
    }

    /// @notice Deposit the quote this launch's trade fee has set aside as one more permanent
    ///         position, once the market is locked: claim what the hook holds for it, then mint
    ///         everything on hand as a quote-only position through the PositionManager to the
    ///         dead address. Nothing is swapped and no launch token moves; the position buys the
    ///         token only if the market falls into it.
    ///
    ///         Where the bid goes is read off the pool: it starts one tick step beyond both the
    ///         live price and the pool's time-weighted average, and the deposit waits while those
    ///         two are far apart (see `CompoundLiquidity`). One deposit carries at most a small
    ///         share of the permanent position's quote (`CompoundLiquidity.MAX_DEPOSIT_BPS`, or
    ///         the factory's minimum when that is more); the rest waits for the next. Only the
    ///         factory's compounder may call it, and only with at least the factory's minimum for
    ///         this quote on hand, so the one thing a keeper decides is when.
    /// @return tokenId The deposit's PositionManager NFT.
    /// @return added The deposit's liquidity.
    function compound() external nonReentrant returns (uint256 tokenId, uint128 added) {
        if (msg.sender != IFeeLiquidityLaunchpad(FACTORY).compounder()) revert NotCompounder();
        PoolId id = _key.toId();
        if (ILaunchHook(HOOK).stateOf(id).phase != Phase.Locked) revert NotLocked();
        _claimLiquidityShare();
        uint256 amount = free(QUOTE);
        uint256 minimum = IFeeLiquidityLaunchpad(FACTORY).minCompound(QUOTE);
        if (minimum == 0 || amount < minimum) revert BelowMinimum();

        bytes memory res = _execute(Job.Compound, abi.encode(amount, minimum));
        int24 lower;
        int24 upper;
        uint256 left;
        (tokenId, lower, upper, added, left) =
            abi.decode(res, (uint256, int24, int24, uint128, uint256));
        emit Compounded(PoolId.unwrap(id), tokenId, amount - left, lower, upper, added);
    }

    /// @notice Send the treasury the liquidity share of a launch that has not graduated
    ///         `RELEASE_AFTER` after it opened. Anyone may call it, and again whenever more share
    ///         has accrued, except while the raise stands at its target with the settlement open.
    ///
    ///         It claims what the hook owes the market and sends exactly the share this contract
    ///         has received and not yet released. Nothing else here moves: a linked collection's
    ///         contribution is spent on the curve the moment it arrives and counts toward the
    ///         raise from there, an opening buy spends or returns all it brought, and quote
    ///         anybody sends here directly still goes into the market at graduation.
    /// @return amount The quote sent to the treasury.
    function release() external nonReentrant returns (uint256 amount) {
        if (!seeded) revert NotSeeded();
        if (settled) revert AlreadySettled();
        if (block.timestamp < uint256(launchedAt) + RELEASE_AFTER) revert ReleaseNotDue();
        // A raise that has cleared its target is about to pair the share; sending it to the
        // treasury first would only make the permanent position shallower.
        if (ILaunchHook(HOOK).graduationReady(_key.toId())) revert SettlementDue();
        _claimLiquidityShare();
        // What the hook has paid this contract is the share, whoever asked it to pay, and what
        // was released before has already left.
        uint256 share = IFeeLiquidityClaims(HOOK).claimed(QUOTE, address(this)) - released;
        uint256 held = free(QUOTE);
        amount = share < held ? share : held;
        if (amount == 0) revert NothingToRelease();
        released += amount;
        address to = treasury();
        _transferQuote(to, amount);
        emit Released(PoolId.unwrap(_key.toId()), to, amount);
    }

    /// What the hook holds for this launch's liquidity, brought here. It has to happen outside
    /// this contract's own unlock: the hook's claim opens one of its own, and the PoolManager
    /// refuses a second while one is open.
    function _claimLiquidityShare() private {
        if (ILaunchHook(HOOK).owed(QUOTE, address(this)) != 0) ILaunchHook(HOOK).claim(QUOTE);
    }

    /// @notice `LPLocker.collectFees`, which always finds nothing here. Every pool
    ///         `FeeLiquidityHook` keys carries a zero pool fee, so no position, the curve
    ///         included, ever accrues one: creator, platform and liquidity income is the hook's,
    ///         in its own escrow. The call stays for the readers that already make it, and
    ///         answers what `EtherLocker` would.
    function collectFees() external view returns (uint256 amount0, uint256 amount1) {
        if (!seeded) revert NotSeeded();
        if (liquidity == 0) revert NothingToCollect();
        return (0, 0);
    }

    function unlockCallback(bytes calldata raw) external returns (bytes memory) {
        if (msg.sender != address(POOL_MANAGER)) revert NotPoolManager();
        bytes32 expected = _callbackHash;
        if (expected == bytes32(0) || keccak256(raw) != expected) revert InvalidCallback();
        delete _callbackHash;

        (Job job, bytes memory payload) = abi.decode(raw, (Job, bytes));
        if (job == Job.Liquidity) return _runLiquidity(abi.decode(payload, (CallbackData)));
        if (job == Job.Settle) return _runSettle(abi.decode(payload, (ClaimsSettlement.Settle)));
        if (job == Job.Buy) return _runBuy(abi.decode(payload, (BuyData)));
        (uint256 amount, uint256 minimum) = abi.decode(payload, (uint256, uint256));
        return _runCompound(amount, minimum);
    }

    /// The quote goes in as this contract's credit and `CompoundLiquidity` spends what its cap
    /// admits on the deposit; the rest, and what the rounding leaves, is taken back here and
    /// stays `free` for the next one.
    function _runCompound(uint256 amount, uint256 minimum) private returns (bytes memory) {
        PoolKey memory key = _key;
        _settleCurrency(Currency.wrap(QUOTE), amount);
        CompoundLiquidity.Deposit memory d = CompoundLiquidity.Deposit({
            poolManager: POOL_MANAGER,
            positionManager: ILaunchPositionManager(POSITION_MANAGER),
            key: key,
            quoteIsCurrency0: Currency.unwrap(key.currency0) == QUOTE,
            amount: amount,
            permanentLiquidity: liquidity,
            minimum: minimum
        });
        (uint256 tokenId, int24 lower, int24 upper, uint128 added, uint256 left) =
            CompoundLiquidity.deposit(d);
        return abi.encode(tokenId, lower, upper, added, left);
    }

    /// The seed, the one deposit this job makes. With no fee collection on this generation it is
    /// never asked to remove anything. The token side is paid for the curve and the parked tokens
    /// in one settlement, and the parked part is minted back as this contract's claims.
    function _runLiquidity(CallbackData memory data) private returns (bytes memory) {
        (BalanceDelta delta,) = POOL_MANAGER.modifyLiquidity(
            data.key,
            IPoolManager.ModifyLiquidityParams({
                tickLower: data.tickLower,
                tickUpper: data.tickUpper,
                liquidityDelta: data.liquidityDelta,
                salt: bytes32(0)
            }),
            ""
        );
        uint256 owed0 = _debt(delta.amount0());
        uint256 owed1 = _debt(delta.amount1());
        if (owed0 > data.amount0Limit || owed1 > data.amount1Limit) revert SlippageExceeded();
        bool tokenIsCurrency0 = Currency.unwrap(data.key.currency0) == TOKEN;
        uint256 parked = data.supplied - (tokenIsCurrency0 ? owed0 : owed1);
        _settleCurrency(data.key.currency0, tokenIsCurrency0 ? owed0 + parked : owed0);
        _settleCurrency(data.key.currency1, tokenIsCurrency0 ? owed1 : owed1 + parked);
        POOL_MANAGER.mint(address(this), _tokenId(), parked);
        return abi.encode(owed0, owed1, parked);
    }

    /// The settlement's unlock, run by `ClaimsSettlement` in this contract's context. Always the
    /// PositionManager NFT to the dead address: the hook registers no launch on this generation
    /// without a manager, so `EtherLocker`'s direct position path cannot be reached.
    function _runSettle(ClaimsSettlement.Settle memory d) private returns (bytes memory) {
        (uint256 tokenId, uint128 fitted, uint256 tokenLeft) = ClaimsSettlement.run(d);
        positionTokenId = tokenId;
        emit PermanentPositionBurned(PoolId.unwrap(d.key.toId()), POSITION_MANAGER, tokenId, fitted);
        return abi.encode(uint256(fitted), tokenLeft);
    }

    /// An exact-input buy on the curve from this contract, with the price limit at the far end of
    /// the range so an oversized order fills to the top and leaves the rest unspent. The quote is
    /// settled from this contract's own balance (value just received, or quote just pulled) and
    /// the tokens are taken to `recipient`, or minted as this contract's claims when that is this
    /// contract. Nothing is refunded in here: the caller returns the
    /// unspent part once the unlock is over, so no stranger's code runs inside it.
    ///
    /// An order larger than the curve has left is cut to what reaches its end before the swap
    /// (`CurveCut.cut`, the launch router's arithmetic). The hook charges a buy on the whole
    /// amount it is handed, so without the cut the creator's opening buy, or a contribution that
    /// lands at the top, would pay the fee and the creator's tax on the part handed back.
    function _buy(uint256 quoteIn, uint256 minTokensOut, address recipient)
        private
        returns (uint256 tokensOut, uint256 spent)
    {
        PoolKey memory key = _key;
        bytes memory res = _execute(
            Job.Buy,
            abi.encode(
                BuyData({
                    key: key,
                    quoteIsCurrency0: Currency.unwrap(key.currency0) == QUOTE,
                    quoteIn: quoteIn,
                    minTokensOut: minTokensOut,
                    recipient: recipient
                })
            )
        );
        (tokensOut, spent) = abi.decode(res, (uint256, uint256));
    }

    function _runBuy(BuyData memory d) private returns (bytes memory) {
        int24 endTick = d.quoteIsCurrency0 ? tickLower : tickUpper;
        uint256 amount = CurveCut.cut(
            POOL_MANAGER,
            ILaunchHook(HOOK),
            d.key,
            d.quoteIsCurrency0,
            endTick,
            liquidity,
            d.quoteIn
        );
        BalanceDelta delta = POOL_MANAGER.swap(
            d.key,
            IPoolManager.SwapParams({
                zeroForOne: d.quoteIsCurrency0,
                amountSpecified: -int256(amount),
                sqrtPriceLimitX96: TickMath.getSqrtPriceAtTick(endTick)
            }),
            ""
        );
        (int128 quoteSide, int128 tokenSide) = d.quoteIsCurrency0
            ? (delta.amount0(), delta.amount1())
            : (delta.amount1(), delta.amount0());
        uint256 spent = _debt(quoteSide);
        uint256 tokensOut = _credit(tokenSide);
        if (tokensOut < d.minTokensOut) revert InsufficientOutput();

        Currency quoteCurrency = d.quoteIsCurrency0 ? d.key.currency0 : d.key.currency1;
        Currency tokenCurrency = d.quoteIsCurrency0 ? d.key.currency1 : d.key.currency0;
        _settleCurrency(quoteCurrency, spent);
        if (tokensOut > 0) {
            // A contribution buys for the minters, whose tokens stay in the pool as claims.
            if (d.recipient == address(this)) {
                POOL_MANAGER.mint(address(this), _tokenId(), tokensOut);
            } else {
                POOL_MANAGER.take(tokenCurrency, d.recipient, tokensOut);
            }
        }
        return abi.encode(tokensOut, spent);
    }

    function poolKey() external view returns (PoolKey memory) {
        return _key;
    }

    function poolId() external view returns (bytes32) {
        return PoolId.unwrap(_key.toId());
    }

    /// @notice Forward an ERC-20 held directly by the locker to the treasury. Only `free`, and
    ///         never the quote: on this generation all of it is the market's.
    function sweepToken(IERC20 token) external nonReentrant returns (uint256 amount) {
        if (address(token) == address(0)) revert NotAuthorized();
        if (address(token) == QUOTE) revert QuoteNotSweepable();
        amount = free(address(token));
        if (amount == 0) revert NothingToSweep();
        address to = treasury();
        _transferExact(token, to, amount);
        emit TokenSwept(address(token), to, amount);
    }

    /// @notice Forward native currency held directly by the locker to the treasury, on a launch
    ///         that settles in an ERC-20. On a native launch the coin is the quote, and all of it
    ///         is the market's.
    function sweepNative() external nonReentrant returns (uint256 amount) {
        if (QUOTE == address(0)) revert QuoteNotSweepable();
        amount = free(address(0));
        if (amount == 0) revert NothingToSweep();
        address to = treasury();
        _sendNative(to, amount);
        emit TokenSwept(address(0), to, amount);
    }

    /// The only balance a whole-balance read here may touch. Everything the launch has promised
    /// on the token side is held as claims, so every unit held here is free: on the token side,
    /// only what somebody sent.
    function free(address token) public view returns (uint256) {
        return token == address(0) ? address(this).balance : IERC20(token).balanceOf(address(this));
    }

    /// This contract's ERC-6909 id for the launch token in the PoolManager.
    function _tokenId() private view returns (uint256) {
        return uint256(uint160(TOKEN));
    }

    /// @notice `IPullEscrow`, kept for the readers that ask it of every locker. Nothing is ever
    ///         credited here on this generation, so every balance is zero and a claim finds
    ///         nothing.
    function owed(address, address) external pure returns (uint256) {
        return 0;
    }

    function totalOwed(address) external pure returns (uint256) {
        return 0;
    }

    function claim(address) external pure returns (uint256) {
        revert NothingOwed();
    }

    function claimFor(address, address) external pure returns (uint256) {
        revert NothingOwed();
    }

    function treasury() public view returns (address) {
        if (FACTORY.code.length == 0) return TREASURY;
        try ITokenLaunchpad(FACTORY).treasury() returns (address current) {
            if (current != address(0)) return current;
        } catch { }
        return TREASURY;
    }

    function _execute(Job job, bytes memory payload) private returns (bytes memory result) {
        bytes memory raw = abi.encode(job, payload);
        _callbackHash = keccak256(raw);
        result = POOL_MANAGER.unlock(raw);
        if (_callbackHash != bytes32(0)) revert CallbackNotConsumed();
    }

    /// Pay the PoolManager what a position or a swap owes. Native currency is settled with value
    /// and needs no sync; an ERC-20 is synced, transferred and settled, weighed on the way.
    function _settleCurrency(Currency currency, uint256 amount) private {
        if (amount == 0) return;
        if (currency.isAddressZero()) {
            if (POOL_MANAGER.settle{ value: amount }() != amount) revert TransferMismatch();
            return;
        }
        IERC20 token = IERC20(Currency.unwrap(currency));
        POOL_MANAGER.sync(currency);
        uint256 before = token.balanceOf(address(this));
        token.safeTransfer(address(POOL_MANAGER), amount);
        uint256 afterBalance = token.balanceOf(address(this));
        if (afterBalance > before || before - afterBalance != amount) revert TransferMismatch();
        if (POOL_MANAGER.settle() != amount) revert TransferMismatch();
    }

    function _addLinkedCollection(address collection) private {
        isLinkedCollection[collection] = true;
        linkedCollections.push(collection);
        emit WaveLinked(collection, linkedCollections.length);
    }

    /// The funding a payable buy has to carry: the value itself on a native launch, and no value
    /// at all on an ERC-20 one, whose quote the factory transferred here before the call.
    function _requireFunding(uint256 quoteIn) private view {
        if (QUOTE == address(0)) {
            if (msg.value != quoteIn) revert WrongPayment();
        } else {
            if (msg.value != 0) revert WrongPayment();
            if (IERC20(QUOTE).balanceOf(address(this)) < quoteIn) revert WrongPayment();
        }
    }

    /// Return quote a buy did not spend, in whichever form the launch settles in.
    function _transferQuote(address to, uint256 amount) private {
        if (QUOTE == address(0)) {
            _sendNative(to, amount);
        } else {
            _transferExact(IERC20(QUOTE), to, amount);
        }
    }

    function _sendNative(address to, uint256 amount) private {
        (bool ok,) = to.call{ value: amount }("");
        if (!ok) revert NativeTransferFailed();
    }

    function _pullExact(IERC20 token, address from, uint256 amount) private {
        uint256 fromBefore = token.balanceOf(from);
        uint256 balanceBefore = token.balanceOf(address(this));
        token.safeTransferFrom(from, address(this), amount);
        uint256 fromAfter = token.balanceOf(from);
        uint256 balanceAfter = token.balanceOf(address(this));
        if (
            fromAfter > fromBefore || fromBefore - fromAfter != amount
                || balanceAfter < balanceBefore || balanceAfter - balanceBefore != amount
        ) revert TransferMismatch();
    }

    function _transferExact(IERC20 token, address to, uint256 amount) private {
        uint256 senderBefore = token.balanceOf(address(this));
        uint256 receiverBefore = token.balanceOf(to);
        token.safeTransfer(to, amount);
        uint256 senderAfter = token.balanceOf(address(this));
        uint256 receiverAfter = token.balanceOf(to);
        if (senderAfter > senderBefore || senderBefore - senderAfter != amount) {
            revert TransferMismatch();
        }
        if (receiverAfter < receiverBefore || receiverAfter - receiverBefore != amount) {
            revert TransferMismatch();
        }
    }

    function _debt(int128 amount) private pure returns (uint256) {
        if (amount > 0) revert UnexpectedDebt();
        // forge-lint: disable-next-line(unsafe-typecast)
        return uint256(uint128(-amount));
    }

    function _credit(int128 amount) private pure returns (uint256) {
        if (amount < 0) revert UnexpectedDebt();
        // forge-lint: disable-next-line(unsafe-typecast)
        return uint256(uint128(amount));
    }
}
