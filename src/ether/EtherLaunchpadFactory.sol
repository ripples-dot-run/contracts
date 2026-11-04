// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { IERC721 } from "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import { Ownable, Ownable2Step } from "@openzeppelin/contracts/access/Ownable2Step.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { ReentrancyGuard } from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import { CollectionParams } from "../Collection721.sol";
import { IQuoteRegistry } from "../interfaces/IQuoteRegistry.sol";
import { EtherCollectionDeployer } from "./EtherCollectionDeployer.sol";

/// @notice Standalone drops on the ether generation. `LaunchpadFactory` with the chain's own coin
///         as the default quote: a creator launches with one call that carries the launch fee as
///         its value, and a collector mints a drop priced in ETH with one call and no approval.
///         A drop may still name an ERC-20 the ether registry admits, and is then minted under an
///         allowance as before.
///
///         Events, views and admin calls keep `LaunchpadFactory`'s names and shapes, so a reader
///         built for that factory reads this one. `QUOTE()` and `feeToken()` answer `address(0)`,
///         and `CollectionCreated` carries the resolved quote, which is `address(0)` for ETH.
///
///         The constructor takes the registry, the asset origin and both fees as well, so the
///         factory is complete in the block it is deployed in, with the Safe as its owner from
///         the start: nothing is left for a hot deployer key to configure.
contract EtherLaunchpadFactory is Ownable2Step, ReentrancyGuard {
    using SafeERC20 for IERC20;

    /// The chain's own coin, which is `address(0)` to the ether registry and to every drop.
    address public constant NATIVE = address(0);
    uint96 public constant MAX_PROTOCOL_FEE_BPS = 1_000;
    /// Ceiling on what a drop listed here can charge on secondary sales.
    uint96 public constant MAX_ROYALTY_BPS = 1_000;
    /// A tenth of one ETH, the ceiling `LaunchpadFactory` holds its WETH fee to. The fee is the
    /// exact value of the create call, so unlike an allowance it can never take more than the
    /// creator sent; the ceiling bounds what the owner can ask.
    uint256 public constant MAX_LAUNCH_FEE = 1e17;
    uint256 public constant MAX_ASSET_ORIGIN_BYTES = 128;

    address public treasury;
    address public platformSigner;
    /// Each token of this ERC-721 waives one launch fee. Unset disables the waiver.
    address public feePassCollection;
    /// Origin serving the collection-level documents (ERC-7572), with no trailing slash. A drop
    /// reads it once at creation and keeps what it was born with.
    string public assetOrigin;
    /// Origin serving the ERC-8426 pass manifests, with no trailing slash. A drop reads it once at
    /// creation and resolves every pass under `<passOrigin>/pass/eip155/<chainId>/<drop>/<id>`;
    /// changing it moves later drops only, and a live drop's owner moves its own with
    /// `setPassBaseURI`. Empty publishes no pass, and `passURI` on a drop born then reverts.
    string public passOrigin;
    /// The ERC-8426 issuer identity every drop of this generation answers from `passIssuer()`:
    /// a JSON object with Apple's `teamIdentifier` and `passTypeIdentifier` and Google's
    /// `issuerId`. Read live, so one owner call restates it for every drop at once. Empty reads
    /// as `{}` on the drop.
    string public passIssuer;
    /// In wei, sent as the value of `createCollection`.
    uint256 public launchFee;
    /// The protocol's share of a drop's mint revenue, fixed into each drop at creation.
    uint96 public defaultProtocolFeeBps;
    /// The ether generation's registry. Its native row floors the price of a drop in ETH and its
    /// ERC-20 rows are the other assets a drop may name. Read at create only, so revoking an
    /// asset closes it to new drops and never reaches one already minting.
    address public quoteRegistry;

    address[] public allCollections;
    mapping(address collection => bool) public isFromFactory;
    /// Scoped to the pass contract, so repointing `feePassCollection` cannot carry a spent flag
    /// onto a token of the same id in a different pass.
    mapping(address passCollection => mapping(uint256 passTokenId => bool)) public passConsumed;

    event CollectionCreated(
        address indexed creator, address indexed collection, CollectionParams p
    );
    event TreasurySet(address indexed treasury);
    event PlatformSignerSet(address indexed signer);
    event FeePassCollectionSet(address indexed collection);
    event AssetOriginSet(string origin);
    event PassOriginSet(string origin);
    event PassIssuerSet(string issuer);
    event FeePassConsumed(uint256 indexed passTokenId, address indexed creator);
    event LaunchFeeSet(uint256 fee);
    event QuoteRegistrySet(address indexed registry);
    event TokenFeesWithdrawn(address indexed token, address indexed to, uint256 amount);
    event DefaultProtocolFeeSet(uint96 bps);
    event FeesWithdrawn(address indexed to, uint256 amount);

    error ZeroAddress();
    /// A registry whose default quote is not the chain's own coin.
    error QuoteMismatch();
    error NotAContract();
    error FeeTooHigh();
    error RoyaltyTooHigh();
    error NoFeePass();
    error InvalidAssetOrigin();
    error InvalidPassOrigin();
    error FeePassConsumedAlready();
    error NothingToWithdraw();
    /// The value sent is not the launch fee, to the wei.
    error WrongPayment();
    error QuoteNotApproved();
    /// `priceQuote` is below the registry's floor for the drop's quote.
    error PriceOutOfRange();
    error NativeTransferFailed();

    constructor(
        address treasury_,
        address platformSigner_,
        address owner_,
        address quoteRegistry_,
        string memory assetOrigin_,
        uint256 launchFee_,
        uint96 defaultProtocolFeeBps_
    ) Ownable(owner_) {
        if (treasury_ == address(0) || platformSigner_ == address(0)) {
            revert ZeroAddress();
        }
        treasury = treasury_;
        platformSigner = platformSigner_;
        _setQuoteRegistry(quoteRegistry_);
        _setAssetOrigin(assetOrigin_);
        _setLaunchFee(launchFee_);
        _setDefaultProtocolFeeBps(defaultProtocolFeeBps_);
    }

    /// @notice The asset a drop settles in when it names none: the chain's own coin.
    function QUOTE() external pure returns (address) {
        return NATIVE;
    }

    /// @notice The asset the launch fee is charged in: the chain's own coin, as value.
    function feeToken() external pure returns (address) {
        return NATIVE;
    }

    /// @notice Launch a drop. Value: the launch fee, exactly.
    function createCollection(CollectionParams calldata p)
        external
        payable
        nonReentrant
        returns (address)
    {
        if (msg.value != launchFee) revert WrongPayment();
        return _deploy(msg.sender, p);
    }

    /// @notice Launch against a fee pass the caller holds. Each pass token waives one launch fee,
    ///         so passing it on hands over a benefit that has been used. Takes no value.
    function createCollectionWithPass(uint256 passTokenId, CollectionParams calldata p)
        external
        nonReentrant
        returns (address)
    {
        if (!ownsPass(msg.sender, passTokenId)) revert NoFeePass();
        address pass = feePassCollection;
        if (passConsumed[pass][passTokenId]) revert FeePassConsumedAlready();
        passConsumed[pass][passTokenId] = true;
        emit FeePassConsumed(passTokenId, msg.sender);
        return _deploy(msg.sender, p);
    }

    /// @notice Sweep the launch fees, which this factory holds in ETH, to the treasury.
    function withdrawFees() external nonReentrant {
        uint256 amount = address(this).balance;
        if (amount == 0) revert NothingToWithdraw();
        address to = treasury;
        (bool ok,) = to.call{ value: amount }("");
        if (!ok) revert NativeTransferFailed();
        emit FeesWithdrawn(to, amount);
    }

    /// @notice Sweep an ERC-20 sent here by mistake to the treasury. Fees are never in one; the
    ///         ETH sweep is `withdrawFees()`.
    function withdrawFees(address token) external nonReentrant {
        if (token == address(0)) revert ZeroAddress();
        IERC20 asset = IERC20(token);
        uint256 amount = asset.balanceOf(address(this));
        if (amount == 0) revert NothingToWithdraw();
        address to = treasury;
        asset.safeTransfer(to, amount);
        emit TokenFeesWithdrawn(token, to, amount);
    }

    /// @notice Refused, for the reason `LaunchpadFactory.renounceOwnership` gives: every
    ///         owner-only setting would be gone for good while creating drops kept working.
    function renounceOwnership() public pure override {
        revert();
    }

    /// A pass contract that reverts or returns nothing reads as "no pass" rather than taking the
    /// launch flow down with it.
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

    function collectionCount() external view returns (uint256) {
        return allCollections.length;
    }

    function collections(uint256 offset, uint256 limit)
        external
        view
        returns (address[] memory page)
    {
        uint256 total = allCollections.length;
        if (offset >= total) return new address[](0);
        uint256 end = limit > total - offset ? total : offset + limit;
        page = new address[](end - offset);
        for (uint256 i = offset; i < end; i++) {
            page[i - offset] = allCollections[i];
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

    /// @notice Point later drops' ERC-7572 document at an origin. Empty publishes none.
    function setAssetOrigin(string calldata origin) external onlyOwner {
        _setAssetOrigin(origin);
    }

    /// @notice Point later drops' ERC-8426 passes at an origin. Empty publishes none. Held to the
    ///         shape `assetOrigin` is, for the same reason: the drop appends its own path, so this
    ///         is an HTTPS origin (a path prefix is fine) with no trailing slash.
    function setPassOrigin(string calldata origin) external onlyOwner {
        if (!_validOrigin(origin)) revert InvalidPassOrigin();
        passOrigin = origin;
        emit PassOriginSet(origin);
    }

    /// @notice Publish, or with an empty string withdraw, the ERC-8426 issuer identity every drop
    ///         of this generation answers. Read live by `EtherCollection.passIssuer`.
    function setPassIssuer(string calldata issuer) external onlyOwner {
        passIssuer = issuer;
        emit PassIssuerSet(issuer);
    }

    /// @notice Point the factory at another ether registry. Read at create only, so this never
    ///         reaches a drop that already exists.
    function setQuoteRegistry(address registry) external onlyOwner {
        _setQuoteRegistry(registry);
    }

    function setFeePassCollection(address collection) external onlyOwner {
        if (collection != address(0) && collection.code.length == 0) revert NotAContract();
        feePassCollection = collection;
        emit FeePassCollectionSet(collection);
    }

    function setLaunchFee(uint256 fee) external onlyOwner {
        _setLaunchFee(fee);
    }

    function setDefaultProtocolFeeBps(uint96 bps) external onlyOwner {
        _setDefaultProtocolFeeBps(bps);
    }

    function _setQuoteRegistry(address registry) private {
        if (registry == address(0)) revert ZeroAddress();
        if (registry.code.length == 0) revert NotAContract();
        // `address(0)` in a drop means ETH here, so the registry has to mean the same by it.
        if (IQuoteRegistry(registry).defaultQuote() != NATIVE) revert QuoteMismatch();
        quoteRegistry = registry;
        emit QuoteRegistrySet(registry);
    }

    /// An HTTPS origin with no trailing slash, because the drop appends its own path to it.
    function _setAssetOrigin(string memory origin) private {
        if (!_validOrigin(origin)) revert InvalidAssetOrigin();
        assetOrigin = origin;
        emit AssetOriginSet(origin);
    }

    /// Empty, or `https://` plus at least one byte, at most `MAX_ASSET_ORIGIN_BYTES`, and not
    /// ending in a slash. One rule for both origins a drop appends its paths to.
    function _validOrigin(string memory origin) private pure returns (bool) {
        bytes memory raw = bytes(origin);
        if (raw.length == 0) return true;
        bytes memory scheme = "https://";
        if (raw.length > MAX_ASSET_ORIGIN_BYTES || raw.length <= scheme.length) return false;
        for (uint256 i = 0; i < scheme.length; i++) {
            if (raw[i] != scheme[i]) return false;
        }
        return raw[raw.length - 1] != "/";
    }

    function _setLaunchFee(uint256 fee) private {
        if (fee > MAX_LAUNCH_FEE) revert FeeTooHigh();
        launchFee = fee;
        emit LaunchFeeSet(fee);
    }

    function _setDefaultProtocolFeeBps(uint96 bps) private {
        if (bps > MAX_PROTOCOL_FEE_BPS) revert FeeTooHigh();
        defaultProtocolFeeBps = bps;
        emit DefaultProtocolFeeSet(bps);
    }

    /// Both create entrypoints land here, so the pass path is checked exactly as the paying one.
    function _deploy(address creator, CollectionParams calldata p) private returns (address) {
        if (p.royaltyBps > MAX_ROYALTY_BPS) revert RoyaltyTooHigh();
        _admitQuote(p.quote, p.priceQuote);
        // The deployer library is delegatecalled, so the drop is deployed from this factory and
        // reads it as its factory (treasury, owner, asset origin), as an inline `new` would.
        address collection = EtherCollectionDeployer.deploy(
            p, creator, defaultProtocolFeeBps, p.quote, treasury, platformSigner
        );
        allCollections.push(collection);
        isFromFactory[collection] = true;
        emit CollectionCreated(creator, collection, p);
        return collection;
    }

    /// ETH is the registry's native row, so one rule covers both kinds of drop: the asset has to
    /// be on the list and the price at or above its row's floor. Unlike `LaunchpadFactory`, the
    /// default quote has a row of its own and is held to its floor too.
    function _admitQuote(address quote, uint256 priceQuote) private view {
        IQuoteRegistry registry = IQuoteRegistry(quoteRegistry);
        if (!registry.approvedQuote(quote)) revert QuoteNotApproved();
        if (priceQuote < registry.quoteEconomics(quote).minPriceQuote) revert PriceOutOfRange();
    }
}
