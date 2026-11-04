// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { IERC20Metadata } from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import { IERC721 } from "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import { Ownable, Ownable2Step } from "@openzeppelin/contracts/access/Ownable2Step.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import { ReentrancyGuard } from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import { IPoolManager } from "v4-core/src/interfaces/IPoolManager.sol";
import { PoolId } from "v4-core/src/types/PoolId.sol";
import { CollectionParams } from "../Collection721.sol";
import { EtherCollection } from "./EtherCollection.sol";
import { EtherCollectionDeployer } from "./EtherCollectionDeployer.sol";
import { FeeLiquidityLocker } from "./FeeLiquidityLocker.sol";
import { FeeLiquidityPoolDeployer } from "./FeeLiquidityPoolDeployer.sol";
import { VestingDeployer } from "../libraries/VestingDeployer.sol";
import { ObjectVestingDeployer } from "../libraries/ObjectVestingDeployer.sol";
import { SaltedTokenDeployer } from "../libraries/SaltedTokenDeployer.sol";
import { TokenSocials } from "../AgentToken.sol";
import { IQuoteRegistry } from "../interfaces/IQuoteRegistry.sol";
import { ILaunchHook, SeedPlan } from "../hook/interfaces/ILaunchHook.sol";
import {
    DevBuyParams,
    IHookPoolManager,
    IVestingBinder,
    Launch,
    LinkedParams
} from "../TokenLaunchFactory.sol";

/// `LaunchParams` with one field more: the creator's share of the trade fee, chosen at launch.
/// Every other field means what it means on `LaunchParams`. The new field is last, but the tuple
/// is a new type all the same, so `LaunchCreated` here hashes to a topic no earlier filter decodes.
struct FeeLaunchParams {
    string name;
    string symbol;
    uint256 curveSupply;
    uint256 lpTokenSupply;
    uint256 vQuoteInit;
    uint256 vTokenInit;
    uint256 graduationQuote;
    uint64 lpUnlockAt;
    uint96 creatorTaxBps;
    address quote;
    string logo;
    string description;
    string twitter;
    string telegram;
    string discord;
    string website;
    string farcaster;
    /// The creator's share of every trade fee, in basis points of the fee, from zero (the
    /// default) to `MAX_CREATOR_FEE_BPS`. The treasury always takes `TREASURY_SHARE_BPS` and the
    /// rest deepens the launch's own market. Fixed for the launch's whole life.
    uint96 creatorFeeBps;
}

/// The hook getter that tells this generation's hook from every earlier one with the same
/// permission bits.
interface IFeeLiquidityHook {
    // solhint-disable-next-line func-name-mixedcase
    function TREASURY_SHARE_BPS() external view returns (uint96);
}

/// @notice The fee-liquidity generation's launch factory: `EtherLaunchFactory`, registering on
///         `FeeLiquidityHook`, with the trade fee's split chosen per launch rather than per
///         factory.
///
///         Read `EtherLaunchFactory` first: native ETH as the default quote and the fee, the one
///         seed rule for both shapes, salted token addresses and every create path are unchanged.
///         What is different:
///
///         1. **The creator's share is the launch's choice.** `FeeLaunchParams.creatorFeeBps`,
///            zero to `MAX_CREATOR_FEE_BPS`, replaces the factory-wide `LP_FEE_CREATOR_BPS`. The
///            treasury takes `TREASURY_SHARE_BPS` of every fee and the rest goes into the
///            launch's own locked liquidity.
///         2. **Deposits are configured here.** The owner names the one `compounder` allowed to
///            deposit a locked launch's fee liquidity, and the least one deposit may carry per
///            quote. Every locker reads both live, so a change reaches every launch at once.
///         3. **Only this generation's hook is accepted.** `setLaunchHook` also requires the
///            hook's treasury share to match this factory's, which no earlier hook with the same
///            permission bits answers.
contract FeeLiquidityLaunchFactory is Ownable2Step, ReentrancyGuard {
    using SafeERC20 for IERC20;

    /// A tenth of one ETH, the ceiling `setLaunchFee` is held to.
    uint256 public constant MAX_LAUNCH_FEE = 0.1 ether;
    uint96 public constant BPS_DENOMINATOR = 10_000;
    uint96 public constant MAX_NFT_PROTOCOL_FEE_BPS = 1_000;
    uint96 public constant MAX_ROYALTY_BPS = 1_000;
    uint96 public constant TRADE_FEE_BPS = 100;
    uint96 public constant MAX_TRADE_FEE_BPS = 1_000;
    uint96 public constant MAX_CREATOR_TAX_BPS = 1_000;
    /// The treasury's share of every trade fee. Must equal the hook's, which `setLaunchHook`
    /// checks, so this factory and its hook can never disagree about the split.
    uint96 public constant TREASURY_SHARE_BPS = 3_000;
    /// The most of the trade fee a launch may give its creator: what the treasury does not take.
    uint96 public constant MAX_CREATOR_FEE_BPS = 7_000;
    /// The least native quote one deposit may carry until the owner says otherwise.
    uint256 public constant DEFAULT_MIN_COMPOUND = 0.01 ether;
    uint96 public constant SNIPE_MAX_BPS = 9_900;
    uint64 public constant SNIPE_WINDOW = 3 seconds;
    /// The graduation seed price (raise / LP tokens) must sit within this band of the curve's
    /// marginal price at the threshold. The floor is lower than `QuoteFeeFactory`'s 8,000 so the
    /// token-only shape, whose LP reserve is sized for the same minted supply as a combined
    /// launch, fits: a reserve above the seed only means more unsold tokens burn at settlement.
    uint256 public constant MIN_SEED_RATIO_BPS = 6_500;
    uint256 public constant MAX_SEED_RATIO_BPS = 12_500;
    uint64 public constant MAX_VEST_CLIFF = 365 days;
    uint64 public constant MAX_VEST_DURATION = 1_460 days;
    uint256 public constant MAX_ASSET_ORIGIN_BYTES = 128;
    uint256 public constant MAX_NAME_BYTES = 32;
    uint256 public constant MAX_SYMBOL_BYTES = 10;
    uint256 public constant MAX_LOGO_BYTES = 512;
    uint256 public constant MAX_DESCRIPTION_BYTES = 2_048;
    uint256 public constant MAX_SOCIAL_BYTES = 256;
    /// `FeeLiquidityHook`'s permission bitmap, which is `QuoteFeeHook`'s.
    uint160 public constant LAUNCH_HOOK_FLAGS = 0x2ACC;
    uint160 private constant HOOK_FLAG_MASK = uint160((1 << 14) - 1);
    address private constant PROBE_BELOW = address(1);
    address private constant PROBE_ABOVE = address(type(uint160).max);
    /// The chain's own coin, as the quote and as the fee.
    address public constant NATIVE = address(0);

    IPoolManager public immutable POOL_MANAGER;

    address public treasury;
    /// The `EtherQuoteRegistry` every launch's quote is admitted against, the native row
    /// included. Required: this factory creates nothing until it is wired.
    address public quoteRegistry;
    address public platformSigner;
    address public launchHook;
    address public feePassCollection;
    string public assetOrigin;
    uint256 public launchFee = 5e14; // 0.0005 ETH
    uint96 public nftProtocolFeeBps = 250;
    /// The one address allowed to deposit a locked launch's fee liquidity. Zero until set, and
    /// zero closes deposits for every launch.
    address public compounder;
    /// The least quote one deposit may carry, in each quote's own units. Zero closes deposits in
    /// that quote, which is where every quote but the native one starts.
    mapping(address quote => uint256 amount) public minCompound;

    Launch[] public allLaunches;
    mapping(address locker => bool) public isFromFactory;
    mapping(address locker => address token) public lockerToken;
    mapping(address locker => bool) public objectClaimLaunch;
    mapping(address passCollection => mapping(uint256 passTokenId => bool)) public passConsumed;

    event LaunchCreated(
        address indexed creator,
        address indexed token,
        bytes32 indexed poolId,
        address locker,
        address hook,
        FeeLaunchParams p
    );
    event LinkedLaunchCreated(
        address indexed creator,
        address indexed token,
        address locker,
        address collection,
        address vesting
    );
    event WaveCreated(
        address indexed creator,
        address indexed locker,
        address collection,
        uint256 wave,
        uint96 mintToCurveBps
    );
    event QuoteRegistrySet(address indexed registry);
    event NftProtocolFeeSet(uint96 bps);
    event TreasurySet(address indexed treasury);
    event PlatformSignerSet(address indexed signer);
    event LaunchHookSet(address indexed hook);
    event FeePassCollectionSet(address indexed collection);
    event AssetOriginSet(string origin);
    event FeePassConsumed(uint256 indexed passTokenId, address indexed creator);
    event LaunchFeeSet(uint256 fee);
    event FeesWithdrawn(address indexed to, uint256 amount);
    event TokenWithdrawn(address indexed token, address indexed to, uint256 amount);
    event CompounderSet(address indexed compounder);
    event MinCompoundSet(address indexed quote, uint256 amount);

    error ZeroAddress();
    error NotAContract();
    error HookAlreadySet();
    error HookNotWired();
    error HookPoolManagerMismatch();
    error SeedSupplyTooThin();
    error NotStandalone();
    error InvalidLockWindow();
    error HookFlagsInvalid();
    error FeeTooHigh();
    error RoyaltyTooHigh();
    error NoFeePass();
    error InvalidAssetOrigin();
    error FeePassConsumedAlready();
    error NothingToWithdraw();
    error InvalidSupply();
    error InvalidReserves();
    error InvalidGraduation();
    error CreatorTaxTooHigh();
    error InvalidTokenIdentity();
    error SeedPriceOutOfBand();
    error InvalidAllocation();
    error InvalidVesting();
    /// The value sent is not the launch fee plus the opening buy (a native launch) or the launch
    /// fee alone (an ERC-20 one), to the wei.
    error WrongPayment();
    error QuoteNotApproved();
    error QuoteEconomicsMismatch();
    error QuoteDecimalsMismatch();
    error QuoteMismatch();
    error NotFromFactory();
    error NotCreator();
    error WavesClosed();
    error NotLinked();
    error PriceOutOfRange();
    error NativeTransferFailed();
    error CreatorFeeTooHigh();
    error HookSplitMismatch();

    constructor(address poolManager, address treasury_, address platformSigner_, address owner_)
        Ownable(owner_)
    {
        if (poolManager == address(0) || treasury_ == address(0) || platformSigner_ == address(0)) {
            revert ZeroAddress();
        }
        if (poolManager.code.length == 0) revert NotAContract();
        POOL_MANAGER = IPoolManager(poolManager);
        treasury = treasury_;
        platformSigner = platformSigner_;
        minCompound[NATIVE] = DEFAULT_MIN_COMPOUND;
        emit MinCompoundSet(NATIVE, DEFAULT_MIN_COMPOUND);
    }

    /// @notice The asset a launch settles in when it names none: the chain's own coin.
    function QUOTE() public pure returns (address) {
        return NATIVE;
    }

    /// @notice The asset the launch fee is charged in: the chain's own coin, as value.
    function feeToken() external pure returns (address) {
        return NATIVE;
    }

    /// @notice Launch. Value: the launch fee.
    function createLaunch(FeeLaunchParams calldata p)
        external
        payable
        nonReentrant
        returns (address token, address locker)
    {
        _requireValue(launchFee);
        DevBuyParams memory none;
        return _deploy(msg.sender, p, none, bytes32(0));
    }

    /// @notice Launch and run the creator's opening buy in the same transaction. Value: the launch
    ///         fee plus `d.initialBuy` on a native launch; the fee alone on an ERC-20 one, whose
    ///         opening buy is pulled under an allowance.
    function createLaunch(FeeLaunchParams calldata p, DevBuyParams calldata d)
        external
        payable
        nonReentrant
        returns (address token, address locker)
    {
        _requireValue(launchFee + _nativeBuy(p.quote, d.initialBuy));
        return _deploy(msg.sender, p, d, bytes32(0));
    }

    /// @notice `createLaunch(p, d)` with the token at the address `salt` was mined for. A zero
    ///         `d.initialBuy` is a launch without an opening buy.
    function createLaunch(FeeLaunchParams calldata p, DevBuyParams calldata d, bytes32 salt)
        external
        payable
        nonReentrant
        returns (address token, address locker)
    {
        _requireValue(launchFee + _nativeBuy(p.quote, d.initialBuy));
        return _deploy(msg.sender, p, d, salt);
    }

    /// @notice Launch against a fee pass the caller holds. Value: none.
    function createLaunchWithPass(uint256 passTokenId, FeeLaunchParams calldata p)
        external
        payable
        nonReentrant
        returns (address token, address locker)
    {
        _consumePass(passTokenId);
        DevBuyParams memory none;
        return _deploy(msg.sender, p, none, bytes32(0));
    }

    /// @notice `createLaunchWithPass` with the token at the address `salt` was mined for.
    function createLaunchWithPass(uint256 passTokenId, FeeLaunchParams calldata p, bytes32 salt)
        external
        payable
        nonReentrant
        returns (address token, address locker)
    {
        _consumePass(passTokenId);
        DevBuyParams memory none;
        return _deploy(msg.sender, p, none, salt);
    }

    /// @notice Attach a later collection to a launch that already exists. Value: the launch fee.
    function launchWave(address locker, CollectionParams calldata np, uint96 mintToCurveBps)
        external
        payable
        nonReentrant
        returns (address collection)
    {
        if (!isFromFactory[locker]) revert NotFromFactory();
        FeeLiquidityLocker l = FeeLiquidityLocker(payable(locker));
        if (msg.sender != l.CREATOR()) revert NotCreator();
        if (!l.wavesOpen()) revert WavesClosed();
        address vesting = l.allocationVesting();
        if (vesting == address(0)) revert NotLinked();
        if (np.royaltyBps > MAX_ROYALTY_BPS) revert RoyaltyTooHigh();

        address quote = l.QUOTE();
        if (np.quote != address(0) && np.quote != quote) revert QuoteMismatch();
        // The same floor the first collection was held to; the registry's row is read live.
        if (np.priceQuote < IQuoteRegistry(quoteRegistry).quoteEconomics(quote).minPriceQuote) {
            revert PriceOutOfRange();
        }
        _requireValue(launchFee);

        collection = EtherCollectionDeployer.deploy(
            np, msg.sender, nftProtocolFeeBps, quote, treasury, platformSigner
        );
        EtherCollection(payable(collection))
            .linkToCurve(locker, vesting, mintToCurveBps, objectClaimLaunch[locker]);
        IVestingBinder(vesting).addCollection(collection);
        l.addWaveCollection(collection);

        emit WaveCreated(msg.sender, locker, collection, l.linkedCollectionCount(), mintToCurveBps);
    }

    /// @notice Launch a linked agent: token, market, collection and vesting. Value: the fee.
    function createLinkedLaunch(
        FeeLaunchParams calldata tp,
        CollectionParams calldata np,
        LinkedParams calldata lp
    )
        external
        payable
        nonReentrant
        returns (address token, address locker, address collection, address vesting)
    {
        _requireValue(launchFee);
        DevBuyParams memory none;
        return _deployLinked(msg.sender, tp, np, lp, none, bytes32(0));
    }

    /// @notice Linked launch with the creator's opening buy. Value: the fee plus the buy on a
    ///         native launch, the fee alone on an ERC-20 one.
    function createLinkedLaunch(
        FeeLaunchParams calldata tp,
        CollectionParams calldata np,
        LinkedParams calldata lp,
        DevBuyParams calldata d
    )
        external
        payable
        nonReentrant
        returns (address token, address locker, address collection, address vesting)
    {
        _requireValue(launchFee + _nativeBuy(tp.quote, d.initialBuy));
        return _deployLinked(msg.sender, tp, np, lp, d, bytes32(0));
    }

    /// @notice `createLinkedLaunch(tp, np, lp, d)` with the token at the address `salt` was
    ///         mined for.
    function createLinkedLaunch(
        FeeLaunchParams calldata tp,
        CollectionParams calldata np,
        LinkedParams calldata lp,
        DevBuyParams calldata d,
        bytes32 salt
    )
        external
        payable
        nonReentrant
        returns (address token, address locker, address collection, address vesting)
    {
        _requireValue(launchFee + _nativeBuy(tp.quote, d.initialBuy));
        return _deployLinked(msg.sender, tp, np, lp, d, salt);
    }

    /// @notice The hash a salt is mined against for a launch of `p`: the token's creation code
    ///         with its constructor arguments. `nftAllocationBps` is the linked launch's
    ///         allocation, which adds the collection's slice to the minted supply; zero for a
    ///         token-only launch. The token lands at `keccak256(0xff, this, s, hash)` where `s`
    ///         is the caller's address shifted 96 bits left, joined to the salt's low 96 bits.
    function tokenInitCodeHash(FeeLaunchParams calldata p, uint256 nftAllocationBps)
        external
        view
        returns (bytes32)
    {
        uint256 supply = p.curveSupply + p.lpTokenSupply;
        if (nftAllocationBps != 0) {
            supply += Math.mulDiv(supply, nftAllocationBps, BPS_DENOMINATOR - nftAllocationBps);
        }
        return SaltedTokenDeployer.initCodeHash(_tokenArgs(p, supply));
    }

    /// @notice Send the launch fees this factory holds to the treasury. Fees are ETH; nothing
    ///         else is ever left here on purpose.
    function withdrawFees() external nonReentrant {
        uint256 amount = address(this).balance;
        if (amount == 0) revert NothingToWithdraw();
        address to = treasury;
        (bool ok,) = to.call{ value: amount }("");
        if (!ok) revert NativeTransferFailed();
        emit FeesWithdrawn(to, amount);
    }

    /// @notice Sweep one ERC-20 to the treasury: an opening buy that unwound, a stray transfer.
    function withdrawFees(address token) external nonReentrant {
        if (token == address(0)) revert ZeroAddress();
        IERC20 asset = IERC20(token);
        uint256 amount = asset.balanceOf(address(this));
        if (amount == 0) revert NothingToWithdraw();
        address to = treasury;
        _transferExact(asset, to, amount);
        emit TokenWithdrawn(token, to, amount);
    }

    function hasFeePass(address account) public view returns (bool) {
        address pass = feePassCollection;
        if (pass == address(0)) return false;
        try IERC721(pass).balanceOf(account) returns (uint256 balance) {
            return balance != 0;
        } catch {
            return false;
        }
    }

    function ownsPass(address account, uint256 passTokenId) public view returns (bool) {
        address pass = feePassCollection;
        if (pass == address(0)) return false;
        try IERC721(pass).ownerOf(passTokenId) returns (address holder) {
            return holder == account;
        } catch {
            return false;
        }
    }

    function launchCount() external view returns (uint256) {
        return allLaunches.length;
    }

    function launches(uint256 offset, uint256 limit) external view returns (Launch[] memory page) {
        uint256 total = allLaunches.length;
        if (offset >= total) return new Launch[](0);
        uint256 end = limit > total - offset ? total : offset + limit;
        page = new Launch[](end - offset);
        for (uint256 i = offset; i < end; i++) {
            page[i - offset] = allLaunches[i];
        }
    }

    function setTreasury(address treasury_) external onlyOwner {
        if (treasury_ == address(0)) revert ZeroAddress();
        treasury = treasury_;
        emit TreasurySet(treasury_);
    }

    /// @notice Name the one address that may deposit a locked launch's fee liquidity, or zero to
    ///         close deposits everywhere. It decides when a deposit happens; where the quote goes,
    ///         and at what price, is fixed by the locker, the hook and the pool.
    function setCompounder(address compounder_) external onlyOwner {
        compounder = compounder_;
        emit CompounderSet(compounder_);
    }

    /// @notice The least `quote` one deposit may carry, in its own units. Zero closes deposits in
    ///         that quote; the fee liquidity keeps accruing and waits.
    function setMinCompound(address quote, uint256 amount) external onlyOwner {
        minCompound[quote] = amount;
        emit MinCompoundSet(quote, amount);
    }

    function setPlatformSigner(address signer) external onlyOwner {
        if (signer == address(0)) revert ZeroAddress();
        platformSigner = signer;
        emit PlatformSignerSet(signer);
    }

    /// @notice Wire the launch hook, once: a `FeeLiquidityHook` mined against this factory's
    ///         PoolManager. A `QuoteFeeHook` carries the same bits and is refused on its split:
    ///         it has no treasury share to answer with, and its launches would pay the locker
    ///         nothing.
    function setLaunchHook(address hook) external onlyOwner {
        if (hook == address(0)) revert ZeroAddress();
        if (hook.code.length == 0) revert NotAContract();
        if (uint160(hook) & HOOK_FLAG_MASK != LAUNCH_HOOK_FLAGS) revert HookFlagsInvalid();
        if (IHookPoolManager(hook).POOL_MANAGER() != address(POOL_MANAGER)) {
            revert HookPoolManagerMismatch();
        }
        if (IFeeLiquidityHook(hook).TREASURY_SHARE_BPS() != TREASURY_SHARE_BPS) {
            revert HookSplitMismatch();
        }
        if (launchHook != address(0)) revert HookAlreadySet();
        launchHook = hook;
        emit LaunchHookSet(hook);
    }

    function graduationHook() external view returns (address) {
        return launchHook;
    }

    function renounceOwnership() public pure override {
        revert();
    }

    /// @notice Wire the quote registry. It has to be one whose default is the chain's own coin,
    ///         which is what every launch here that names no quote settles in.
    function setQuoteRegistry(address registry) external onlyOwner {
        if (registry == address(0)) revert ZeroAddress();
        if (registry.code.length == 0) revert NotAContract();
        if (IQuoteRegistry(registry).defaultQuote() != NATIVE) revert QuoteMismatch();
        quoteRegistry = registry;
        emit QuoteRegistrySet(registry);
    }

    function setAssetOrigin(string calldata origin) external onlyOwner {
        if (!_validAssetOrigin(origin)) revert InvalidAssetOrigin();
        assetOrigin = origin;
        emit AssetOriginSet(origin);
    }

    function _validAssetOrigin(string calldata origin) private pure returns (bool) {
        bytes calldata raw = bytes(origin);
        if (raw.length == 0) return true;
        if (raw.length > MAX_ASSET_ORIGIN_BYTES) return false;
        bytes memory scheme = "https://";
        if (raw.length <= scheme.length) return false;
        for (uint256 i = 0; i < scheme.length; i++) {
            if (raw[i] != scheme[i]) return false;
        }
        return raw[raw.length - 1] != "/";
    }

    function setFeePassCollection(address collection) external onlyOwner {
        if (collection != address(0) && collection.code.length == 0) revert NotAContract();
        feePassCollection = collection;
        emit FeePassCollectionSet(collection);
    }

    function setLaunchFee(uint256 fee) external onlyOwner {
        if (fee > MAX_LAUNCH_FEE) revert FeeTooHigh();
        launchFee = fee;
        emit LaunchFeeSet(fee);
    }

    function setNftProtocolFeeBps(uint96 bps) external onlyOwner {
        if (bps > MAX_NFT_PROTOCOL_FEE_BPS) revert FeeTooHigh();
        nftProtocolFeeBps = bps;
        emit NftProtocolFeeSet(bps);
    }

    /// The value a create call has to carry, to the wei. There is no refund leg: the web and the
    /// launcher compute the figure, and a wrong one is refused rather than corrected.
    function _requireValue(uint256 expected) private view {
        if (msg.value != expected) revert WrongPayment();
    }

    /// The part of an opening buy that travels as value: all of it on a native launch, none on
    /// an ERC-20 one.
    function _nativeBuy(address quote, uint256 initialBuy) private pure returns (uint256) {
        return quote == NATIVE ? initialBuy : 0;
    }

    /// The creator's opening buy, through the locker (the one address the hook exempts from the
    /// opening tax). Native: the value this call carried is forwarded. ERC-20: pulled from the
    /// creator and sent to the locker first.
    function _devBuy(address creator, address locker, DevBuyParams memory d) private {
        if (d.initialBuy == 0) return;
        FeeLiquidityLocker l = FeeLiquidityLocker(payable(locker));
        address quote = l.QUOTE();
        if (quote == NATIVE) {
            l.openingBuy{ value: d.initialBuy }(d.initialBuy, d.minTokensOut, creator);
            return;
        }
        _pullExact(IERC20(quote), creator, d.initialBuy);
        _transferExact(IERC20(quote), locker, d.initialBuy);
        l.openingBuy(d.initialBuy, d.minTokensOut, creator);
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
        ) revert WrongPayment();
    }

    function _transferExact(IERC20 token, address to, uint256 amount) private {
        uint256 balanceBefore = token.balanceOf(address(this));
        uint256 toBefore = token.balanceOf(to);
        token.safeTransfer(to, amount);
        uint256 balanceAfter = token.balanceOf(address(this));
        uint256 toAfter = token.balanceOf(to);
        if (
            balanceAfter > balanceBefore || balanceBefore - balanceAfter != amount
                || toAfter < toBefore || toAfter - toBefore != amount
        ) revert WrongPayment();
    }

    function _deploy(
        address creator,
        FeeLaunchParams calldata p,
        DevBuyParams memory d,
        bytes32 salt
    ) private returns (address token, address locker) {
        _admitLaunchQuote(p, false);
        _validate(p, p.quote);
        token = _mint(p, p.curveSupply + p.lpTokenSupply, creator, salt);
        bytes32 poolId;
        (locker, poolId) = _openAndRecord(
            creator, token, p, p.curveSupply + p.lpTokenSupply, d.snipeExempt, false
        );
        // What the hook actually registered: a standalone launch has no contributor, and the
        // seed rule above is sound only because nothing can route it quote.
        if (_contributorOf(poolId) != address(0)) revert NotStandalone();
        _devBuy(creator, locker, d);
    }

    function _deployLinked(
        address creator,
        FeeLaunchParams calldata tp,
        CollectionParams calldata np,
        LinkedParams calldata lp,
        DevBuyParams memory d,
        bytes32 salt
    ) internal returns (address token, address locker, address collection, address vesting) {
        _admitLinkedQuote(tp, np, lp);
        _validate(tp, tp.quote);
        _validateLinked(lp);
        if (np.royaltyBps > MAX_ROYALTY_BPS) revert RoyaltyTooHigh();

        // The slice is `nftAllocationBps` of the full minted supply: with the curve+LP tokens
        // fixed, slice = base * bps / (denominator - bps). Withheld before the seed.
        uint256 seedable = tp.curveSupply + tp.lpTokenSupply;
        uint256 slice =
            Math.mulDiv(seedable, lp.nftAllocationBps, BPS_DENOMINATOR - lp.nftAllocationBps);
        if (slice == 0) revert InvalidAllocation();

        token = _mint(tp, seedable + slice, creator, salt);
        (locker,) = _openAndRecord(creator, token, tp, seedable, d.snipeExempt, true);
        (collection, vesting) = _wireLinked(creator, token, locker, np, lp, slice);
        emit LinkedLaunchCreated(creator, token, locker, collection, vesting);
        _devBuy(creator, locker, d);
    }

    /// Open the pool and record the launch. Split out of the two create paths so neither carries
    /// the opened struct beside its own locals.
    function _openAndRecord(
        address creator,
        address token,
        FeeLaunchParams calldata p,
        uint256 seedable,
        address[] memory snipeExempt,
        bool linked
    ) private returns (address locker, bytes32 poolId) {
        FeeLaunchParams memory ep = p;
        FeeLiquidityPoolDeployer.Opened memory opened =
            _open(creator, token, ep, seedable, snipeExempt, linked);
        _record(creator, token, opened, ep);
        return (opened.locker, opened.poolId);
    }

    /// The linked launch's other half: the vesting, the collection, and the wiring between them
    /// and the locker. The locker is the linked launch's curve in every sense the collection and
    /// the vesting care about.
    function _wireLinked(
        address creator,
        address token,
        address locker,
        CollectionParams calldata np,
        LinkedParams calldata lp,
        uint256 slice
    ) private returns (address collection, address vesting) {
        vesting = lp.objectClaim
            ? ObjectVestingDeployer.deploy(token, locker, lp.vestDuration, lp.vestCliff)
            : VestingDeployer.deploy(token, locker, lp.vestDuration, lp.vestCliff);
        objectClaimLaunch[locker] = lp.objectClaim;
        collection = _deployCollection(np, creator, FeeLiquidityLocker(payable(locker)).QUOTE());
        EtherCollection(payable(collection))
            .linkToCurve(locker, vesting, lp.mintToCurveBps, lp.objectClaim);
        IVestingBinder(vesting).setCollection(collection);
        FeeLiquidityLocker(payable(locker)).setAllocation(vesting, collection, slice, lp.wavesOpen);
        _transferExact(IERC20(token), locker, slice);
    }

    /// Derived factory generations may deploy a collection with additional immutable terms.
    /// Binding to the locker and vesting remains atomic in the shared linked-launch path.
    function _deployCollection(CollectionParams calldata np, address creator, address quote)
        internal
        virtual
        returns (address)
    {
        return EtherCollectionDeployer.deploy(
            np, creator, nftProtocolFeeBps, quote, treasury, platformSigner
        );
    }

    /// A linked launch's quote: admitted and its reserves held to the row, and the collection
    /// priced in the same asset at or above the row's floor, with a routed share that does not
    /// round away to nothing.
    function _admitLinkedQuote(
        FeeLaunchParams calldata tp,
        CollectionParams calldata np,
        LinkedParams calldata lp
    ) private view {
        IQuoteRegistry.QuoteEconomics memory e = _admitLaunchQuote(tp, true);
        if (np.quote != address(0) && np.quote != tp.quote) revert QuoteMismatch();
        if (np.priceQuote < e.minPriceQuote) revert PriceOutOfRange();
        if (Math.mulDiv(np.priceQuote, lp.mintToCurveBps, BPS_DENOMINATOR) == 0) {
            revert PriceOutOfRange();
        }
    }

    function _open(
        address creator,
        address token,
        FeeLaunchParams memory p,
        uint256 seedable,
        address[] memory snipeExempt,
        bool linked
    ) private returns (FeeLiquidityPoolDeployer.Opened memory) {
        if (p.lpUnlockAt != 0) revert InvalidLockWindow();
        return FeeLiquidityPoolDeployer.open(
            FeeLiquidityPoolDeployer.OpenParams({
                hook: launchHook,
                token: token,
                quote: p.quote,
                creator: creator,
                treasury: treasury,
                seedable: seedable,
                vQuoteInit: p.vQuoteInit,
                vTokenInit: p.vTokenInit,
                graduationQuote: p.graduationQuote,
                tradeFeeBps: TRADE_FEE_BPS,
                creatorFeeBps: p.creatorFeeBps,
                creatorTaxBps: p.creatorTaxBps,
                snipeMaxBps: SNIPE_MAX_BPS,
                snipeWindow: SNIPE_WINDOW,
                unlockAt: type(uint64).max,
                linked: linked,
                snipeExempt: snipeExempt
            })
        );
    }

    function _record(
        address creator,
        address token,
        FeeLiquidityPoolDeployer.Opened memory opened,
        FeeLaunchParams memory p
    ) private {
        allLaunches.push(
            Launch({ token: token, locker: opened.locker, hook: launchHook, creator: creator })
        );
        isFromFactory[opened.locker] = true;
        lockerToken[opened.locker] = token;
        emit LaunchCreated(creator, token, opened.poolId, opened.locker, launchHook, p);
    }

    function _contributorOf(bytes32 poolId) private view returns (address) {
        return ILaunchHook(launchHook).configOf(PoolId.wrap(poolId)).contributor;
    }

    /// Admit the launch's quote and hold its reserves to the row. `address(0)` is the native row
    /// here, a real row like any other, so there is no resolution to a default and the registry
    /// is required for every launch.
    function _admitLaunchQuote(FeeLaunchParams calldata p, bool linked)
        private
        view
        returns (IQuoteRegistry.QuoteEconomics memory e)
    {
        address registry = quoteRegistry;
        if (registry == address(0) || !IQuoteRegistry(registry).approvedQuote(p.quote)) {
            revert QuoteNotApproved();
        }
        e = IQuoteRegistry(registry).quoteEconomics(p.quote);
        if (e.decimals != _quoteDecimals(p.quote)) revert QuoteDecimalsMismatch();
        uint256 phantom = linked ? e.phantomQuote : e.standalonePhantomQuote;
        if (p.vQuoteInit != phantom || p.graduationQuote != e.graduationThreshold) {
            revert QuoteEconomicsMismatch();
        }
    }

    function _quoteDecimals(address quote) private view returns (uint8) {
        if (quote == NATIVE) return 18;
        try IERC20Metadata(quote).decimals() returns (uint8 d) {
            return d;
        } catch {
            revert QuoteDecimalsMismatch();
        }
    }

    function _validateLinked(LinkedParams calldata lp) private pure {
        if (lp.nftAllocationBps == 0 || lp.nftAllocationBps >= BPS_DENOMINATOR) {
            revert InvalidAllocation();
        }
        if (lp.mintToCurveBps == 0 || lp.mintToCurveBps > BPS_DENOMINATOR) {
            revert InvalidAllocation();
        }
        if (lp.vestCliff > MAX_VEST_CLIFF || lp.vestDuration > MAX_VEST_DURATION) {
            revert InvalidVesting();
        }
    }

    /// What a launch has to be true of before a token is minted for it. One rule for both
    /// shapes, the one `QuoteFeeFactory` applied to a token-only launch: the raise, bought at the
    /// price the curve closes at, fits the supply with the curve position beside it, and the LP
    /// reserve sits within a band of that figure so the permanent position opens where the market
    /// last traded.
    function _validate(FeeLaunchParams calldata p, address quote) private view {
        address hook = launchHook;
        if (hook == address(0)) revert HookNotWired();
        if (p.curveSupply == 0 || p.lpTokenSupply == 0) revert InvalidSupply();
        if (p.vTokenInit <= p.curveSupply) revert InvalidReserves();
        if (p.vQuoteInit == 0) revert InvalidReserves();
        if (p.graduationQuote == 0) revert InvalidGraduation();
        if (p.creatorTaxBps > MAX_CREATOR_TAX_BPS) revert CreatorTaxTooHigh();
        if (p.creatorFeeBps > MAX_CREATOR_FEE_BPS) revert CreatorFeeTooHigh();
        _validateIdentity(p);

        uint256 total = p.curveSupply + p.lpTokenSupply;
        uint256 vQuoteRef = p.vQuoteInit + p.graduationQuote;
        uint256 seedAtClose = Math.mulDiv(
            p.graduationQuote, Math.mulDiv(p.vTokenInit, p.vQuoteInit, vQuoteRef), vQuoteRef
        );
        if (seedAtClose > total) revert SeedSupplyTooThin();
        uint256 seedable = total - seedAtClose;

        uint256 ratioBps = Math.mulDiv(seedAtClose, 10_000, p.lpTokenSupply);
        if (ratioBps < MIN_SEED_RATIO_BPS || ratioBps > MAX_SEED_RATIO_BPS) {
            revert SeedPriceOutOfBand();
        }

        _requirePlanFits(hook, quote, p, seedable, PROBE_BELOW);
        _requirePlanFits(hook, quote, p, seedable, PROBE_ABOVE);
    }

    function _validateIdentity(FeeLaunchParams calldata p) private pure {
        uint256 nameBytes = bytes(p.name).length;
        uint256 symbolBytes = bytes(p.symbol).length;
        if (nameBytes == 0 || nameBytes > MAX_NAME_BYTES || symbolBytes == 0 || symbolBytes > MAX_SYMBOL_BYTES)
        {
            revert InvalidTokenIdentity();
        }
        uint256 logoBytes = bytes(p.logo).length;
        if (logoBytes == 0 || logoBytes > MAX_LOGO_BYTES) revert InvalidTokenIdentity();
        if (bytes(p.description).length > MAX_DESCRIPTION_BYTES) revert InvalidTokenIdentity();
        if (
            bytes(p.twitter).length > MAX_SOCIAL_BYTES
                || bytes(p.telegram).length > MAX_SOCIAL_BYTES
                || bytes(p.discord).length > MAX_SOCIAL_BYTES
                || bytes(p.website).length > MAX_SOCIAL_BYTES
                || bytes(p.farcaster).length > MAX_SOCIAL_BYTES
        ) revert InvalidTokenIdentity();
    }

    function _mint(FeeLaunchParams calldata p, uint256 supply, address creator, bytes32 salt)
        private
        returns (address)
    {
        // The caller's address fills the salt's high bits, so a salt mined for one wallet gives
        // any other wallet a different address and cannot be used to take the mined one.
        bytes32 owned = salt == bytes32(0)
            ? bytes32(0)
            : bytes32((uint256(uint160(creator)) << 96) | uint256(uint96(uint256(salt))));
        return SaltedTokenDeployer.deployToken(owned, _tokenArgs(p, supply));
    }

    /// `AgentToken`'s constructor arguments, encoded once for the deploy and for the hash a salt
    /// is mined against. Read through a memory copy, which keeps the encoder off the stack.
    function _tokenArgs(FeeLaunchParams calldata p, uint256 supply)
        private
        view
        returns (bytes memory)
    {
        FeeLaunchParams memory m = p;
        TokenSocials memory s = TokenSocials({
            twitter: m.twitter,
            telegram: m.telegram,
            discord: m.discord,
            website: m.website,
            farcaster: m.farcaster
        });
        return abi.encode(m.name, m.symbol, address(this), supply, m.logo, m.description, s);
    }

    function _consumePass(uint256 passTokenId) private {
        if (!ownsPass(msg.sender, passTokenId)) revert NoFeePass();
        address pass = feePassCollection;
        if (passConsumed[pass][passTokenId]) revert FeePassConsumedAlready();
        passConsumed[pass][passTokenId] = true;
        emit FeePassConsumed(passTokenId, msg.sender);
        _requireValue(0);
    }

    function _requirePlanFits(
        address hook,
        address quote,
        FeeLaunchParams calldata p,
        uint256 seedable,
        address probe
    ) private view {
        SeedPlan memory plan = ILaunchHook(hook)
            .planFor(probe, quote, p.vQuoteInit, p.vTokenInit, p.graduationQuote);
        if (plan.tokenAmount > seedable) revert SeedSupplyTooThin();
    }
}
