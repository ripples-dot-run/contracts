// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {
    ILaunchPositionManager,
    ILaunchPositionManagerConfig
} from "../interfaces/ILaunchPositionManager.sol";
import { PermanentLiquidity } from "../libraries/PermanentLiquidity.sol";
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
import { PoolDeployer } from "../libraries/PoolDeployer.sol";
import { ITokenLaunchpad } from "../interfaces/ITokenLaunchpad.sol";
import { IPullEscrow } from "../interfaces/IPullEscrow.sol";
import { ILaunchHook, Phase } from "../hook/interfaces/ILaunchHook.sol";

/// The vesting contract a linked launch reserves tokens for. Funded and stamped once, at
/// graduation, by the launch's own custodian, which is this contract.
interface IEtherAllocationVesting {
    function onGraduation(uint256 slice) external;
    function totalContribution() external view returns (uint256);
}

/// @notice A launch's liquidity on the ether generation, from its first block to its last.
///
/// `LPLocker` with the quote made a currency that may be the chain's own coin, and one change to
/// what a linked collection's routed mint revenue does. Everything `LPLocker`'s doc says about
/// custody, the two positions, the pull escrow and `free` still holds; read it first.
///
/// **The quote may be native.** `QUOTE == address(0)` is ETH itself, which v4 sorts as
/// `currency0` always. Where `LPLocker` pulls, pushes and weighs an ERC-20 this contract settles
/// with value, reads `address(this).balance`, and sends with a call. It has a `receive()`, because
/// the PoolManager pays a `take` of native currency to it, and nothing else may pay it: the
/// factory funds an opening buy and a collection funds a contribution through payable entry
/// points that account for every wei.
///
/// **A contribution is a buy.** On `LPLocker` a linked collection's routed quote sat in the
/// locker as quote, counted toward the raise and never moved the price, and the factory held
/// every linked launch to a seed rule sized for a raise that arrived entirely that way, which
/// capped a combined launch's target at about the reserve. Here the routed quote is spent on the
/// curve the moment it arrives, at the price everyone else pays, and the tokens it buys are held
/// for the minters and vest with the reserved slice at graduation. The raise is then always
/// quote the position itself holds, graduation always seeds exactly, and the target can sit at
/// Pons's multiple. The hook's own contribution accounting is unused on this generation.
contract EtherLocker is IUnlockCallback, IPullEscrow, ReentrancyGuard {
    using BalanceDeltaLibrary for BalanceDelta;
    using SafeERC20 for IERC20;
    using StateLibrary for IPoolManager;

    uint96 internal constant BPS_DENOMINATOR = 10_000;
    address public constant BURN_SINK = 0x000000000000000000000000000000000000dEaD;
    IPoolManager public immutable POOL_MANAGER;
    address public immutable HOOK;
    /// Canonical v4 NFT manager, fixed from the hook at construction; zero on legacy rails.
    address public immutable POSITION_MANAGER;
    /// The permanent LP NFT held by BURN_SINK after graduation; zero while on the curve.
    uint256 public positionTokenId;
    address public immutable FACTORY;
    address public immutable TOKEN;
    /// The asset the launch settles in. `address(0)` is the chain's own coin.
    address public immutable QUOTE;
    address public immutable TREASURY;
    address public immutable CREATOR;
    uint96 public immutable CREATOR_FEE_BPS;
    uint64 public immutable UNLOCK_AT;

    bool public seeded;
    bool public settled;
    bool public openingBought;
    mapping(address token => mapping(address account => uint256 amount)) public owed;
    mapping(address token => uint256 amount) public totalOwed;
    PoolKey private _key;
    int24 public tickLower;
    int24 public tickUpper;
    uint128 public liquidity;
    uint256 public tokenReserve;
    uint256 public allocationSlice;
    /// Launch token the minters' routed quote bought on the curve, held here for them and handed
    /// to the vesting with the reserved slice at graduation. Excluded from `free`.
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
        Buy
    }

    struct CallbackData {
        PoolKey key;
        int24 tickLower;
        int24 tickUpper;
        int256 liquidityDelta;
        uint256 amount0Limit;
        uint256 amount1Limit;
        address receiver;
    }

    struct SettleData {
        PoolKey key;
        int24 curveLower;
        int24 curveUpper;
        uint128 curveLiquidity;
        int24 fullLower;
        int24 fullUpper;
        uint256 tokenIn;
        uint256 quoteIn;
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
    event FeesCollected(
        address indexed creator,
        address indexed treasury,
        uint256 creatorAmount0,
        uint256 creatorAmount1,
        uint256 treasuryAmount0,
        uint256 treasuryAmount1
    );
    event TokenSwept(address indexed token, address indexed to, uint256 amount);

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
    error InvalidFeeSplit();
    error AllocationAlreadySet();
    error AllocationUnset();
    error AlreadyBought();
    error InsufficientOutput();
    /// The value sent with a payable call is not the amount the call named, or value was sent
    /// to a launch that settles in an ERC-20.
    error WrongPayment();
    error NativeTransferFailed();

    constructor(
        IPoolManager poolManager_,
        address hook_,
        address factory_,
        address token_,
        address quote_,
        address treasury_,
        address creator_,
        uint96 creatorFeeBps_,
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
        if (creatorFeeBps_ > BPS_DENOMINATOR) revert InvalidFeeSplit();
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
        CREATOR_FEE_BPS = creator_ == address(0) ? 0 : creatorFeeBps_;
        UNLOCK_AT = unlockAt_;
    }

    /// The PoolManager pays a `take` of native currency here: fee collections and the leftovers
    /// of the permanent position. Nothing else is meant to; whatever does is `free` and swept.
    receive() external payable { }

    /// @notice Open the pool and put the launch's curve position in it. See `LPLocker.seedExact`.
    function seedExact(
        PoolKey calldata key,
        uint160 sqrtPriceX96,
        int24 tickLower_,
        int24 tickUpper_,
        uint128 liquidity_,
        uint256 amount0Max,
        uint256 amount1Max
    ) external nonReentrant returns (uint128 seededLiquidity) {
        if (msg.sender != FACTORY) revert NotFactory();
        if (seeded) revert AlreadySeeded();
        seeded = true;
        if (liquidity_ == 0) revert ZeroLiquidity();
        _key = key;
        tickLower = tickLower_;
        tickUpper = tickUpper_;
        liquidity = liquidity_;
        seededLiquidity = liquidity_;

        POOL_MANAGER.initialize(key, sqrtPriceX96);
        bytes memory res = _execute(
            Job.Liquidity,
            abi.encode(
                CallbackData({
                    key: key,
                    tickLower: tickLower_,
                    tickUpper: tickUpper_,
                    liquidityDelta: int256(uint256(liquidity_)),
                    amount0Limit: amount0Max,
                    amount1Limit: amount1Max,
                    receiver: address(this)
                })
            )
        );
        (uint256 used0, uint256 used1) = abi.decode(res, (uint256, uint256));
        tokenReserve = IERC20(TOKEN).balanceOf(address(this));
        emit Seeded(PoolId.unwrap(key.toId()), liquidity_, used0, used1);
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

    /// @notice Bind the linked collection, its vesting and the reserved slice. See
    ///         `LPLocker.setAllocation`.
    function setAllocation(address vesting, address collection, uint256 slice, bool wavesOpen_)
        external
    {
        if (msg.sender != FACTORY) revert NotFactory();
        if (allocationVesting != address(0)) revert AllocationAlreadySet();
        if (vesting == address(0) || collection == address(0) || slice == 0) {
            revert AllocationUnset();
        }
        if (vesting.code.length == 0 || collection.code.length == 0) revert NotAContract();
        linkedCollection = collection;
        allocationVesting = vesting;
        allocationSlice = slice;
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
    ///         counts it as ordinary revenue. The tokens stay here for the minters.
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
    ///         what order. The one difference: the minters' tokens bought by contributions go to
    ///         the vesting beside the reserved slice.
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

        bool tokenIsCurrency0 = Currency.unwrap(key.currency0) == TOKEN;
        (int24 fullLower, int24 fullUpper) = PoolMath.fullRangeTicks(key.tickSpacing);
        uint256 reserve = tokenReserve;
        tokenReserve = 0;

        bytes memory res = _execute(
            Job.Settle,
            abi.encode(
                SettleData({
                    key: key,
                    curveLower: tickLower,
                    curveUpper: tickUpper,
                    curveLiquidity: liquidity,
                    fullLower: fullLower,
                    fullUpper: fullUpper,
                    tokenIn: reserve,
                    quoteIn: free(QUOTE)
                })
            )
        );
        (uint256 fitted, uint256 left0, uint256 left1) =
            abi.decode(res, (uint256, uint256, uint256));
        // forge-lint: disable-next-line(unsafe-typecast)
        permanentLiquidity = uint128(fitted);

        tickLower = fullLower;
        tickUpper = fullUpper;
        liquidity = permanentLiquidity;

        // Quote the permanent position could not pair. With contributions spent on the curve
        // this is rounding, not a share of the raise; it is the treasury's, credited.
        uint256 leftQuote = tokenIsCurrency0 ? left1 : left0;
        if (leftQuote != 0) _creditOwed(QUOTE, treasury(), leftQuote);

        _payAllocation();

        burned = free(TOKEN);
        if (burned != 0) _transferExact(IERC20(TOKEN), BURN_SINK, burned);

        emit GraduationSettled(
            PoolId.unwrap(poolId),
            permanentLiquidity,
            ILaunchHook(HOOK).stateOf(poolId).raisedQuote,
            burned
        );
    }

    /// The minters' tokens: the reserved slice and whatever their routed quote bought. Nothing
    /// when no minter contributed, in which case both fall through to the burn.
    function _payAllocation() private {
        address vesting = allocationVesting;
        uint256 amount = allocationSlice + minterTokens;
        allocationSlice = 0;
        minterTokens = 0;
        if (vesting == address(0) || amount == 0) return;
        if (IEtherAllocationVesting(vesting).totalContribution() == 0) return;
        _transferExact(IERC20(TOKEN), vesting, amount);
        IEtherAllocationVesting(vesting).onGraduation(amount);
    }

    /// @notice Sweep accrued swap fees without touching principal. See `LPLocker.collectFees`.
    function collectFees() external nonReentrant returns (uint256 amount0, uint256 amount1) {
        if (!seeded) revert NotSeeded();
        if (liquidity == 0) revert NothingToCollect();
        // The permanent NFT has no recoverable owner and the pool fee is zero. Creator,
        // platform and holder fees remain claimable through the hook, independently of it.
        if (positionTokenId != 0) return (0, 0);
        return _collectFees();
    }

    function _collectFees() private returns (uint256 amount0, uint256 amount1) {
        uint256 before0 = _balanceOf(_key.currency0, address(this));
        uint256 before1 = _balanceOf(_key.currency1, address(this));
        bytes memory res = _execute(
            Job.Liquidity,
            abi.encode(
                CallbackData({
                    key: _key,
                    tickLower: tickLower,
                    tickUpper: tickUpper,
                    liquidityDelta: 0,
                    amount0Limit: 0,
                    amount1Limit: 0,
                    receiver: address(this)
                })
            )
        );
        (amount0, amount1) = abi.decode(res, (uint256, uint256));
        _verifyReceived(_key.currency0, address(this), before0, amount0);
        _verifyReceived(_key.currency1, address(this), before1, amount1);

        address to = treasury();
        (uint256 creator0, uint256 treasury0) = _payOut(_key.currency0, to, amount0);
        (uint256 creator1, uint256 treasury1) = _payOut(_key.currency1, to, amount1);
        emit FeesCollected(CREATOR, to, creator0, creator1, treasury0, treasury1);
    }

    function unlockCallback(bytes calldata raw) external returns (bytes memory) {
        if (msg.sender != address(POOL_MANAGER)) revert NotPoolManager();
        bytes32 expected = _callbackHash;
        if (expected == bytes32(0) || keccak256(raw) != expected) revert InvalidCallback();
        delete _callbackHash;

        (Job job, bytes memory payload) = abi.decode(raw, (Job, bytes));
        if (job == Job.Liquidity) return _runLiquidity(abi.decode(payload, (CallbackData)));
        if (job == Job.Settle) return _runSettle(abi.decode(payload, (SettleData)));
        return _runBuy(abi.decode(payload, (BuyData)));
    }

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

        if (data.liquidityDelta > 0) {
            uint256 owed0 = _debt(delta.amount0());
            uint256 owed1 = _debt(delta.amount1());
            if (owed0 > data.amount0Limit || owed1 > data.amount1Limit) revert SlippageExceeded();
            _settleCurrency(data.key.currency0, owed0);
            _settleCurrency(data.key.currency1, owed1);
            return abi.encode(owed0, owed1);
        }

        uint256 amount0 = _credit(delta.amount0());
        uint256 amount1 = _credit(delta.amount1());
        if (amount0 < data.amount0Limit || amount1 < data.amount1Limit) revert SlippageExceeded();
        if (amount0 > 0) POOL_MANAGER.take(data.key.currency0, data.receiver, amount0);
        if (amount1 > 0) POOL_MANAGER.take(data.key.currency1, data.receiver, amount1);
        return abi.encode(amount0, amount1);
    }

    function _runSettle(SettleData memory d) private returns (bytes memory) {
        (uint256 avail0, uint256 avail1) = _retireCurve(d);
        uint128 fitted = _fitFullRange(d, avail0, avail1);
        (uint256 left0, uint256 left1) = _openPermanent(d, fitted, avail0, avail1);
        return abi.encode(uint256(fitted), left0, left1);
    }

    function _retireCurve(SettleData memory d) private returns (uint256 avail0, uint256 avail1) {
        (BalanceDelta removed,) = POOL_MANAGER.modifyLiquidity(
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

        bool tokenIsCurrency0 = Currency.unwrap(d.key.currency0) == TOKEN;
        uint256 in0 = tokenIsCurrency0 ? d.tokenIn : d.quoteIn;
        uint256 in1 = tokenIsCurrency0 ? d.quoteIn : d.tokenIn;
        _settleCurrency(d.key.currency0, in0);
        _settleCurrency(d.key.currency1, in1);
        avail0 += in0;
        avail1 += in1;
    }

    function _fitFullRange(SettleData memory d, uint256 avail0, uint256 avail1)
        private
        view
        returns (uint128 fitted)
    {
        (uint160 sqrtPriceX96,,,) = POOL_MANAGER.getSlot0(d.key.toId());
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

    function _openPermanent(SettleData memory d, uint128 fitted, uint256 avail0, uint256 avail1)
        private
        returns (uint256 left0, uint256 left1)
    {
        if (POSITION_MANAGER != address(0)) {
            (uint256 tokenId, uint256 remaining0, uint256 remaining1) = PermanentLiquidity.mint(
                PermanentLiquidity.MintParams({
                    poolManager: POOL_MANAGER,
                    positionManager: ILaunchPositionManager(POSITION_MANAGER),
                    key: d.key,
                    tickLower: d.fullLower,
                    tickUpper: d.fullUpper,
                    liquidity: fitted,
                    available0: avail0,
                    available1: avail1
                })
            );
            positionTokenId = tokenId;
            emit PermanentPositionBurned(
                PoolId.unwrap(d.key.toId()), POSITION_MANAGER, tokenId, fitted
            );
            return (remaining0, remaining1);
        }
        (BalanceDelta added,) = POOL_MANAGER.modifyLiquidity(
            d.key,
            IPoolManager.ModifyLiquidityParams({
                tickLower: d.fullLower,
                tickUpper: d.fullUpper,
                liquidityDelta: int256(uint256(fitted)),
                salt: bytes32(0)
            }),
            ""
        );
        uint256 owed0 = _debt(added.amount0());
        uint256 owed1 = _debt(added.amount1());
        if (owed0 > avail0 || owed1 > avail1) revert SlippageExceeded();
        left0 = avail0 - owed0;
        left1 = avail1 - owed1;
        if (left0 > 0) POOL_MANAGER.take(d.key.currency0, address(this), left0);
        if (left1 > 0) POOL_MANAGER.take(d.key.currency1, address(this), left1);
    }

    /// An exact-input buy on the curve from this contract, with the price limit at the far end of
    /// the range so an oversized order fills to the top and leaves the rest unspent. The quote is
    /// settled from this contract's own balance (value just received, or quote just pulled) and
    /// the tokens are taken to `recipient`. Nothing is refunded in here: the caller returns the
    /// unspent part once the unlock is over, so no stranger's code runs inside it.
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
        BalanceDelta delta = POOL_MANAGER.swap(
            d.key,
            IPoolManager.SwapParams({
                zeroForOne: d.quoteIsCurrency0,
                amountSpecified: -int256(d.quoteIn),
                sqrtPriceLimitX96: TickMath.getSqrtPriceAtTick(
                    d.quoteIsCurrency0 ? tickLower : tickUpper
                )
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
        if (tokensOut > 0) POOL_MANAGER.take(tokenCurrency, d.recipient, tokensOut);
        return abi.encode(tokensOut, spent);
    }

    function poolKey() external view returns (PoolKey memory) {
        return _key;
    }

    function poolId() external view returns (bytes32) {
        return PoolId.unwrap(_key.toId());
    }

    /// @notice Forward an ERC-20 held directly by the locker to the treasury. Only `free`.
    function sweepToken(IERC20 token) external nonReentrant returns (uint256 amount) {
        if (address(token) == address(0)) revert NotAuthorized();
        amount = free(address(token));
        if (amount == 0) revert NothingToSweep();
        address to = treasury();
        _transferExact(token, to, amount);
        emit TokenSwept(address(token), to, amount);
    }

    /// @notice Forward native currency held directly by the locker to the treasury. Only `free`:
    ///         what a fee collection credited is owed and stays.
    function sweepNative() external nonReentrant returns (uint256 amount) {
        amount = free(address(0));
        if (amount == 0) revert NothingToSweep();
        address to = treasury();
        _sendNative(to, amount);
        emit TokenSwept(address(0), to, amount);
    }

    /// The only balance a whole-balance read here may touch: what is held, less what is owed and
    /// less what the launch has promised somewhere. On the token side the promises are the
    /// unsold reserve, the minters' slice and the tokens their contributions bought.
    function free(address token) public view returns (uint256) {
        uint256 bal =
            token == address(0) ? address(this).balance : IERC20(token).balanceOf(address(this));
        uint256 promised = totalOwed[token];
        if (token == TOKEN) promised += tokenReserve + allocationSlice + minterTokens;
        return bal > promised ? bal - promised : 0;
    }

    function claim(address token) external nonReentrant returns (uint256 amount) {
        return _claim(token, msg.sender);
    }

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
        if (token == address(0)) {
            _sendNative(account, amount);
        } else {
            _transferExact(IERC20(token), account, amount);
        }
        emit Claimed(token, account, amount);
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

    function _payOut(Currency currency, address treasuryTo, uint256 amount)
        private
        returns (uint256 creatorAmount, uint256 treasuryAmount)
    {
        if (amount == 0) return (0, 0);
        creatorAmount = (amount * CREATOR_FEE_BPS) / BPS_DENOMINATOR;
        treasuryAmount = amount - creatorAmount;
        address token = Currency.unwrap(currency);
        if (creatorAmount > 0) _creditOwed(token, CREATOR, creatorAmount);
        if (treasuryAmount > 0) _creditOwed(token, treasuryTo, treasuryAmount);
    }

    function _creditOwed(address token, address account, uint256 amount) private {
        owed[token][account] += amount;
        totalOwed[token] += amount;
        emit Credited(token, account, amount);
    }

    function _balanceOf(Currency currency, address account) private view returns (uint256) {
        if (currency.isAddressZero()) return account.balance;
        return IERC20(Currency.unwrap(currency)).balanceOf(account);
    }

    function _verifyReceived(Currency currency, address receiver, uint256 before, uint256 expected)
        private
        view
    {
        uint256 afterBalance = _balanceOf(currency, receiver);
        if (afterBalance < before || afterBalance - before != expected) revert TransferMismatch();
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
