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
import { EtherLocker } from "./EtherLocker.sol";
import { EtherPoolDeployer } from "./EtherPoolDeployer.sol";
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
    LaunchParams,
    LinkedParams
} from "../TokenLaunchFactory.sol";

import { StockTweetLinkedCollectionDeployer } from "./StockTweetLinkedCollectionDeployer.sol";
import { NativeStockMintConverter } from "./NativeStockMintConverter.sol";
import { StockMintRouteDeployer } from "./StockMintRouteDeployer.sol";
import { PoolKey } from "v4-core/src/types/PoolKey.sol";

interface IMultiStockCreatorTaxShareHookVersion {
    function PLATFORM_FEE_BPS() external view returns (uint96);
    function CREATOR_TAX_SHARE_VERSION() external view returns (uint256);
}

interface IMultiStockCreatorTaxDistributorFactory {
    function HOOK() external view returns (address);
    function createForLaunch(address token, address quote, address creator)
        external
        returns (address);
}

/// @notice A separate factory generation for ETH-priced custom art and stock-quoted linked markets.
/// Existing native factories remain byte-for-byte unchanged. Markets reuse the admitted hook,
/// curve, vesting and token libraries. Each launch chooses a validated, immutable canonical route.
contract MultiStockTweetLinkedLaunchFactory is Ownable2Step, ReentrancyGuard {
    using SafeERC20 for IERC20;

    /// A tenth of one ETH, the ceiling `setLaunchFee` is held to.
    uint256 public constant MAX_LAUNCH_FEE = 0.1 ether;
    uint96 public constant BPS_DENOMINATOR = 10_000;
    uint96 public constant MAX_NFT_PROTOCOL_FEE_BPS = 1_000;
    uint96 public constant MAX_ROYALTY_BPS = 1_000;
    uint96 public constant TRADE_FEE_BPS = 100;
    uint96 public constant MAX_TRADE_FEE_BPS = 1_000;
    uint96 public constant MAX_CREATOR_TAX_BPS = 1_000;
    uint96 public immutable LP_FEE_CREATOR_BPS;
    uint96 public constant MAX_LP_FEE_CREATOR_BPS = 5_000;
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
    uint256 public constant MAX_LOGO_BYTES = 512;
    uint256 public constant MAX_DESCRIPTION_BYTES = 2_048;
    uint256 public constant MAX_SOCIAL_BYTES = 256;
    /// `QuoteFeeHook`'s permission bitmap. The same hook, so the same bits.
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
    uint96 public constant nftProtocolFeeBps = 0;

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
        LaunchParams p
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

    uint256 public constant STOCK_ROUTE_VERSION = 1;
    StockMintRouteDeployer public immutable routeDeployer;
    address private _pendingConverter;
    address public holderDistributorFactory;

    struct TaxSharing {
        address recipient;
        uint16 holderBps;
    }
    mapping(address token => TaxSharing) public creatorTaxSharing;
    uint16 private _pendingHolderBps;
    event HolderDistributorFactorySet(address indexed factory);
    event CreatorTaxSharingSet(address indexed token, address indexed recipient, uint16 holderBps);

    struct PendingTerms {
        uint32 creatorCap;
        uint96 allocationBps;
        string collectionURI;
    }
    PendingTerms private _pendingTerms;
    error UnsupportedTweetTerms();

    constructor(
        address poolManager,
        address treasury_,
        address platformSigner_,
        address owner_,
        uint96 creatorFeeShareBps_,
        address routeDeployer_
    ) Ownable(owner_) {
        if (poolManager == address(0) || treasury_ == address(0) || platformSigner_ == address(0)) {
            revert ZeroAddress();
        }
        if (poolManager.code.length == 0) revert NotAContract();
        if (creatorFeeShareBps_ > MAX_LP_FEE_CREATOR_BPS) revert FeeTooHigh();
        if (
            routeDeployer_.code.length == 0
                || StockMintRouteDeployer(routeDeployer_).STOCK_ROUTE_VERSION() != 1
                || address(StockMintRouteDeployer(routeDeployer_).POOL_MANAGER()) != poolManager
        ) {
            revert UnsupportedTweetTerms();
        }
        routeDeployer = StockMintRouteDeployer(routeDeployer_);
        LP_FEE_CREATOR_BPS = creatorFeeShareBps_;
        POOL_MANAGER = IPoolManager(poolManager);
        treasury = treasury_;
        platformSigner = platformSigner_;
    }

    function QUOTE() public pure returns (address) {
        return NATIVE;
    }

    function feeToken() external pure returns (address) {
        return NATIVE;
    }

    function tokenInitCodeHash(LaunchParams calldata p, uint256 nftAllocationBps)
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

    function withdrawFees() external nonReentrant {
        uint256 amount = address(this).balance;
        if (amount == 0) revert NothingToWithdraw();
        address to = treasury;
        (bool ok,) = to.call{ value: amount }("");
        if (!ok) revert NativeTransferFailed();
        emit FeesWithdrawn(to, amount);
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

    function setPlatformSigner(address signer) external onlyOwner {
        if (signer == address(0)) revert ZeroAddress();
        platformSigner = signer;
        emit PlatformSignerSet(signer);
    }

    function setLaunchHook(address hook) external onlyOwner {
        if (hook == address(0)) revert ZeroAddress();
        if (hook.code.length == 0) revert NotAContract();
        if (uint160(hook) & HOOK_FLAG_MASK != LAUNCH_HOOK_FLAGS) revert HookFlagsInvalid();
        if (IHookPoolManager(hook).POOL_MANAGER() != address(POOL_MANAGER)) {
            revert HookPoolManagerMismatch();
        }
        if (
            IMultiStockCreatorTaxShareHookVersion(hook).PLATFORM_FEE_BPS() != TRADE_FEE_BPS
                || IMultiStockCreatorTaxShareHookVersion(hook).CREATOR_TAX_SHARE_VERSION() != 1
        ) {
            revert UnsupportedTweetTerms();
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

    function setQuoteRegistry(address registry) external onlyOwner {
        if (registry == address(0)) revert ZeroAddress();
        if (registry.code.length == 0) revert NotAContract();
        if (
            IQuoteRegistry(registry).defaultQuote() != NATIVE
                || registry != address(routeDeployer.QUOTE_REGISTRY())
        ) revert QuoteMismatch();
        quoteRegistry = registry;
        emit QuoteRegistrySet(registry);
    }

    function setLaunchFee(uint256 fee) external onlyOwner {
        if (fee > MAX_LAUNCH_FEE) revert FeeTooHigh();
        launchFee = fee;
        emit LaunchFeeSet(fee);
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

    function _deployLinked(
        address creator,
        LaunchParams calldata tp,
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
        _prepareSharing(token, tp.quote, creator);
        (locker,) = _openAndRecord(creator, token, tp, seedable, d.snipeExempt, true);
        (collection, vesting) = _wireLinked(creator, token, locker, np, lp, slice);
        emit LinkedLaunchCreated(creator, token, locker, collection, vesting);
    }

    function _openAndRecord(
        address creator,
        address token,
        LaunchParams calldata p,
        uint256 seedable,
        address[] memory snipeExempt,
        bool linked
    ) private returns (address locker, bytes32 poolId) {
        LaunchParams memory ep = p;
        EtherPoolDeployer.Opened memory opened =
            _open(creator, token, ep, seedable, snipeExempt, linked);
        _record(creator, token, opened, ep);
        return (opened.locker, opened.poolId);
    }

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
        collection = _deployCollection(np, creator, EtherLocker(payable(locker)).QUOTE());
        EtherCollection(payable(collection))
            .linkToCurve(locker, vesting, lp.mintToCurveBps, lp.objectClaim);
        IVestingBinder(vesting).setCollection(collection);
        EtherLocker(payable(locker)).setAllocation(vesting, collection, slice, lp.wavesOpen);
        _transferExact(IERC20(token), locker, slice);
    }

    function _open(
        address creator,
        address token,
        LaunchParams memory p,
        uint256 seedable,
        address[] memory snipeExempt,
        bool linked
    ) private returns (EtherPoolDeployer.Opened memory) {
        if (p.lpUnlockAt != 0) revert InvalidLockWindow();
        return EtherPoolDeployer.open(
            EtherPoolDeployer.OpenParams({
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
                creatorFeeBps: LP_FEE_CREATOR_BPS,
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
        EtherPoolDeployer.Opened memory opened,
        LaunchParams memory p
    ) private {
        allLaunches.push(
            Launch({ token: token, locker: opened.locker, hook: launchHook, creator: creator })
        );
        isFromFactory[opened.locker] = true;
        lockerToken[opened.locker] = token;
        emit LaunchCreated(creator, token, opened.poolId, opened.locker, launchHook, p);
    }

    function _admitLaunchQuote(LaunchParams calldata p, bool linked)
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

    function _validate(LaunchParams calldata p, address quote) private view {
        address hook = launchHook;
        if (hook == address(0)) revert HookNotWired();
        if (p.curveSupply == 0 || p.lpTokenSupply == 0) revert InvalidSupply();
        if (p.vTokenInit <= p.curveSupply) revert InvalidReserves();
        if (p.vQuoteInit == 0) revert InvalidReserves();
        if (p.graduationQuote == 0) revert InvalidGraduation();
        if (p.creatorTaxBps > MAX_CREATOR_TAX_BPS) revert CreatorTaxTooHigh();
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

    function _validateIdentity(LaunchParams calldata p) private pure {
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

    function _mint(LaunchParams calldata p, uint256 supply, address creator, bytes32 salt)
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

    function _tokenArgs(LaunchParams calldata p, uint256 supply)
        private
        view
        returns (bytes memory)
    {
        LaunchParams memory m = p;
        TokenSocials memory s = TokenSocials({
            twitter: m.twitter,
            telegram: m.telegram,
            discord: m.discord,
            website: m.website,
            farcaster: m.farcaster
        });
        return abi.encode(m.name, m.symbol, address(this), supply, m.logo, m.description, s);
    }

    function _requirePlanFits(
        address hook,
        address quote,
        LaunchParams calldata p,
        uint256 seedable,
        address probe
    ) private view {
        SeedPlan memory plan = ILaunchHook(hook)
            .planFor(probe, quote, p.vQuoteInit, p.vTokenInit, p.graduationQuote);
        if (plan.tokenAmount > seedable) revert SeedSupplyTooThin();
    }

    function setHolderDistributorFactory(address distributorFactory) external onlyOwner {
        // Existing launch terms keep their recipient. Only subsequent preparations use this.
        if (
            distributorFactory.code.length == 0 || launchHook == address(0)
                || IMultiStockCreatorTaxDistributorFactory(distributorFactory).HOOK() != launchHook
        ) {
            revert UnsupportedTweetTerms();
        }
        holderDistributorFactory = distributorFactory;
        emit HolderDistributorFactorySet(distributorFactory);
    }

    /// Native mint price and stock market quote are separate, explicit denominations. The
    /// canonical route is pinned to this collection, never replaced by later liquidity changes.
    function createLinkedTweetLaunchWithRoute(
        LaunchParams calldata tp,
        CollectionParams calldata np,
        LinkedParams calldata lp,
        uint32 maxCreatorMints,
        string calldata contractURI,
        uint16 holderShareBps,
        bytes32 salt,
        PoolKey calldata stockPool
    )
        external
        payable
        nonReentrant
        returns (address token, address locker, address collection, address vesting)
    {
        if (quoteRegistry != address(routeDeployer.QUOTE_REGISTRY())) {
            revert QuoteMismatch();
        }
        _pendingConverter = routeDeployer.getOrCreate(tp.quote, stockPool);
        (token, locker, collection, vesting) =
            _createTweet(tp, np, lp, maxCreatorMints, contractURI, holderShareBps, salt);
        delete _pendingConverter;
    }

    function _createTweet(
        LaunchParams calldata tp,
        CollectionParams calldata np,
        LinkedParams calldata lp,
        uint32 maxCreatorMints,
        string calldata contractURI,
        uint16 holderShareBps,
        bytes32 salt
    ) private returns (address token, address locker, address collection, address vesting) {
        if (msg.value != launchFee) revert WrongPayment();
        if (
            tp.quote != NativeStockMintConverter(_pendingConverter).QUOTE()
                || np.quote != address(0) || lp.wavesOpen || tp.lpUnlockAt != 0
                || holderShareBps > 10_000
                || (holderShareBps != 0
                    && (holderDistributorFactory == address(0) || tp.creatorTaxBps == 0))
        ) {
            revert UnsupportedTweetTerms();
        }
        _pendingTerms = PendingTerms(maxCreatorMints, lp.nftAllocationBps, contractURI);
        _pendingHolderBps = holderShareBps;
        DevBuyParams memory none;
        (token, locker, collection, vesting) = _deployLinked(msg.sender, tp, np, lp, none, salt);
        delete _pendingTerms;
        delete _pendingHolderBps;
    }

    function _prepareSharing(address token, address quote, address creator) private {
        if (_pendingHolderBps != 0) {
            address recipient = IMultiStockCreatorTaxDistributorFactory(holderDistributorFactory)
                .createForLaunch(token, quote, creator);
            if (recipient.code.length == 0) revert UnsupportedTweetTerms();
            creatorTaxSharing[token] = TaxSharing(recipient, _pendingHolderBps);
            emit CreatorTaxSharingSet(token, recipient, _pendingHolderBps);
        }
    }

    function _deployCollection(CollectionParams calldata np, address creator, address quote)
        private
        returns (address)
    {
        if (quote != NativeStockMintConverter(_pendingConverter).QUOTE()) {
            revert QuoteMismatch();
        }
        return StockTweetLinkedCollectionDeployer.deploy(
            np,
            creator,
            _pendingTerms.creatorCap,
            _pendingTerms.collectionURI,
            _pendingTerms.allocationBps,
            _pendingConverter
        );
    }

    function _admitLinkedQuote(
        LaunchParams calldata tp,
        CollectionParams calldata np,
        LinkedParams calldata lp
    ) private view {
        _admitLaunchQuote(tp, true);
        IQuoteRegistry registry = IQuoteRegistry(quoteRegistry);
        if (!registry.approvedQuote(address(0))) revert QuoteNotApproved();
        IQuoteRegistry.QuoteEconomics memory nativeTerms = registry.quoteEconomics(address(0));
        if (nativeTerms.decimals != 18) revert QuoteDecimalsMismatch();
        if (np.quote != address(0)) revert QuoteMismatch();
        if (
            np.priceQuote < nativeTerms.minPriceQuote
                || Math.mulDiv(np.priceQuote, lp.mintToCurveBps, BPS_DENOMINATOR) == 0
        ) {
            revert PriceOutOfRange();
        }
    }
}
