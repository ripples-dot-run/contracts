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

/// @notice The ether generation's launch factory: `QuoteFeeFactory` with the chain's own coin as
///         the default quote, the launch fee and the opening buy taken as the create call's value,
///         and the seed rule that let a token+collection launch graduate at Pons's multiple.
///
///         Four things are different from `QuoteFeeFactory`, and nothing else is:
///
///         1. **ETH through and through.** A launch that names no quote settles in ETH itself
///            (`address(0)`, which v4 sorts as `currency0`). The launch fee is ETH on every launch
///            whatever it settles in, sent as value with the create call, exact to the wei, so a
///            creator approves nothing to launch. An ERC-20 quote (a stock, $RIPPLES, PENGU) still
///            works as it did, pulled under an allowance for the opening buy alone.
///         2. **One seed rule for both shapes.** `QuoteFeeFactory` held a linked launch to a rule
///            sized for a raise that arrived entirely as mint contributions without moving the
///            price, which capped its target at about the reserve. On this generation a
///            collection's routed share buys through the curve for its minters
///            (`EtherLocker.contribute`), so the raise is always quote the position holds and the
///            rule that applies is the standalone one: the tokens the raise buys at the closing
///            price fit the minted supply, and the LP reserve sits within a band of them. A
///            token-only launch mints a larger LP reserve so both shapes mint the same supply and
///            open at the same figure, which is why the band's floor is 6,500 here.
///         3. **The hook is the live one.** `QuoteFeeHook` already accounts a native quote on
///            every swap shape, so this factory registers on it rather than on a new mined hook;
///            the hook's owner admits the factory with `setLaunchpad`.
///         4. **A token address the creator can mine.** Each create call has a twin that takes a
///            `salt`, and deploys the token with CREATE2 under a salt whose high 160 bits are the
///            caller's address and whose low 96 bits are the salt's, so an address mined for one
///            wallet cannot be taken by another. `tokenInitCodeHash` is what a salt is mined
///            against. A call without a salt, or with a zero one, deploys with CREATE as before.
contract EtherLaunchFactory is Ownable2Step, ReentrancyGuard {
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
    uint96 public nftProtocolFeeBps = 250;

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

    constructor(
        address poolManager,
        address treasury_,
        address platformSigner_,
        address owner_,
        uint96 creatorFeeShareBps_
    ) Ownable(owner_) {
        if (poolManager == address(0) || treasury_ == address(0) || platformSigner_ == address(0)) {
            revert ZeroAddress();
        }
        if (poolManager.code.length == 0) revert NotAContract();
        if (creatorFeeShareBps_ > MAX_LP_FEE_CREATOR_BPS) revert FeeTooHigh();
        LP_FEE_CREATOR_BPS = creatorFeeShareBps_;
        POOL_MANAGER = IPoolManager(poolManager);
        treasury = treasury_;
        platformSigner = platformSigner_;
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
    function createLaunch(LaunchParams calldata p)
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
    function createLaunch(LaunchParams calldata p, DevBuyParams calldata d)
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
    function createLaunch(LaunchParams calldata p, DevBuyParams calldata d, bytes32 salt)
        external
        payable
        nonReentrant
        returns (address token, address locker)
    {
        _requireValue(launchFee + _nativeBuy(p.quote, d.initialBuy));
        return _deploy(msg.sender, p, d, salt);
    }

    /// @notice Launch against a fee pass the caller holds. Value: none.
    function createLaunchWithPass(uint256 passTokenId, LaunchParams calldata p)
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
    function createLaunchWithPass(uint256 passTokenId, LaunchParams calldata p, bytes32 salt)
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
        EtherLocker l = EtherLocker(payable(locker));
        if (msg.sender != l.CREATOR()) revert NotCreator();
        if (!l.wavesOpen()) revert WavesClosed();
        address vesting = l.allocationVesting();
        if (vesting == address(0)) revert NotLinked();
        if (np.royaltyBps > MAX_ROYALTY_BPS) revert RoyaltyTooHigh();

        address quote = l.QUOTE();
        if (np.quote != address(0) && np.quote != quote) revert QuoteMismatch();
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
        LaunchParams calldata tp,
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
        LaunchParams calldata tp,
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
        LaunchParams calldata tp,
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

    function setPlatformSigner(address signer) external onlyOwner {
        if (signer == address(0)) revert ZeroAddress();
        platformSigner = signer;
        emit PlatformSignerSet(signer);
    }

    /// @notice Wire the launch hook, once. The live `QuoteFeeHook`, or any hook carrying its
    ///         permission bitmap and mined against this factory's PoolManager.
    function setLaunchHook(address hook) external onlyOwner {
        if (hook == address(0)) revert ZeroAddress();
        if (hook.code.length == 0) revert NotAContract();
        if (uint160(hook) & HOOK_FLAG_MASK != LAUNCH_HOOK_FLAGS) revert HookFlagsInvalid();
        if (IHookPoolManager(hook).POOL_MANAGER() != address(POOL_MANAGER)) {
            revert HookPoolManagerMismatch();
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
        EtherLocker l = EtherLocker(payable(locker));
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

    function _deploy(address creator, LaunchParams calldata p, DevBuyParams memory d, bytes32 salt)
        private
        returns (address token, address locker)
    {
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
        collection = _deployCollection(np, creator, EtherLocker(payable(locker)).QUOTE());
        EtherCollection(payable(collection))
            .linkToCurve(locker, vesting, lp.mintToCurveBps, lp.objectClaim);
        IVestingBinder(vesting).setCollection(collection);
        EtherLocker(payable(locker)).setAllocation(vesting, collection, slice, lp.wavesOpen);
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
        LaunchParams calldata tp,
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

    function _contributorOf(bytes32 poolId) private view returns (address) {
        return ILaunchHook(launchHook).configOf(PoolId.wrap(poolId)).contributor;
    }

    /// Admit the launch's quote and hold its reserves to the row. `address(0)` is the native row
    /// here, a real row like any other, so there is no resolution to a default and the registry
    /// is required for every launch.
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

    /// What a launch has to be true of before a token is minted for it. One rule for both
    /// shapes, the one `QuoteFeeFactory` applied to a token-only launch: the raise, bought at the
    /// price the curve closes at, fits the supply with the curve position beside it, and the LP
    /// reserve sits within a band of that figure so the permanent position opens where the market
    /// last traded.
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

    /// `AgentToken`'s constructor arguments, encoded once for the deploy and for the hash a salt
    /// is mined against. Read through a memory copy, which keeps the encoder off the stack.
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
        LaunchParams calldata p,
        uint256 seedable,
        address probe
    ) private view {
        SeedPlan memory plan = ILaunchHook(hook)
            .planFor(probe, quote, p.vQuoteInit, p.vTokenInit, p.graduationQuote);
        if (plan.tokenAmount > seedable) revert SeedSupplyTooThin();
    }
}
