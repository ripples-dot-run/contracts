// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import { Ownable, Ownable2Step } from "@openzeppelin/contracts/access/Ownable2Step.sol";
import { ReentrancyGuard } from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import { CollectionParams } from "../Collection721.sol";
import { UpwellCollectionDeployer } from "./UpwellCollectionDeployer.sol";

/// The venue's own answer to whether a coin can be bought.
interface IUpwellVenueView {
    function isBuyable(address coin) external view returns (bool);
}

/// @notice Upwells on the ether generation: a drop for a coin launched somewhere else, where every
///         mint buys the coin (docs/plans/2026-10-24-upwell.md). One call with the launch fee as
///         its value makes one, for any coin the venue can buy.
///
///         `CollectionCreated` and the paging views keep `EtherLaunchpadFactory`'s names and shapes,
///         so the reveal worker and every reader of a drop factory read this one by its address.
///         The terms (the buy share, the protocol's cut of what the buy leaves, the lowest price)
///         are copied into each Upwell at creation: a change here reaches new Upwells only.
///
///         The Safe owns it from the start, so nothing is left for a deployer key to configure.
contract UpwellFactory is Ownable2Step, ReentrancyGuard {
    address public constant NATIVE = address(0);
    /// The creator always keeps some of every price.
    uint96 public constant MAX_BUY_BPS = 9_500;
    uint96 public constant MAX_PROTOCOL_FEE_BPS = 5_000;
    uint96 public constant MAX_ROYALTY_BPS = 1_000;
    uint256 public constant MAX_LAUNCH_FEE = 1e17;
    uint256 public constant MAX_ASSET_ORIGIN_BYTES = 128;

    /// The buyer every Upwell made here buys through.
    address public immutable VENUE;

    address public treasury;
    address public platformSigner;
    /// Origin serving the collection-level documents (ERC-7572), with no trailing slash.
    string public assetOrigin;
    /// In wei, sent as the value of `createUpwell`.
    uint256 public launchFee;
    /// The share of each mint's price that buys the coin.
    uint96 public buyBps;
    /// The protocol's share of the revenue the buy leaves.
    uint96 public protocolFeeBps;
    /// The lowest price a new Upwell may take, so a mint's buy is never dust.
    uint256 public minPrice;
    /// New Upwells may be made. Existing ones mint whatever this says.
    bool public enabled;

    address[] public allCollections;
    mapping(address collection => bool) public isFromFactory;
    mapping(address collection => address coin) public coinOf;

    event CollectionCreated(
        address indexed creator, address indexed collection, CollectionParams p
    );
    event UpwellCreated(
        address indexed collection,
        address indexed coin,
        address indexed creator,
        uint96 buyBps,
        uint96 protocolFeeBps
    );
    event TreasurySet(address indexed treasury);
    event PlatformSignerSet(address indexed signer);
    event AssetOriginSet(string origin);
    event LaunchFeeSet(uint256 fee);
    event TermsSet(uint96 buyBps, uint96 protocolFeeBps, uint256 minPrice);
    event EnabledSet(bool enabled);
    event FeesWithdrawn(address indexed to, uint256 amount);

    error ZeroAddress();
    error NotAContract();
    error FeeTooHigh();
    error InvalidAssetOrigin();
    error WrongPayment();
    error Disabled();
    error NotBuyable();
    error PriceOutOfRange();
    error RoyaltyTooHigh();
    error NothingToWithdraw();
    error NativeTransferFailed();

    constructor(
        address owner_,
        address venue,
        address treasury_,
        address platformSigner_,
        string memory assetOrigin_,
        uint256 launchFee_,
        uint96 buyBps_,
        uint96 protocolFeeBps_,
        uint256 minPrice_
    ) Ownable(owner_) {
        if (venue == address(0) || treasury_ == address(0) || platformSigner_ == address(0)) {
            revert ZeroAddress();
        }
        if (venue.code.length == 0) revert NotAContract();
        VENUE = venue;
        treasury = treasury_;
        platformSigner = platformSigner_;
        _setAssetOrigin(assetOrigin_);
        _setLaunchFee(launchFee_);
        _setTerms(buyBps_, protocolFeeBps_, minPrice_);
        enabled = true;
        emit EnabledSet(true);
    }

    /// @notice The asset every Upwell is priced in: the chain's own coin.
    function QUOTE() external pure returns (address) {
        return NATIVE;
    }

    /// @notice The asset the launch fee is charged in: the chain's own coin, as value.
    function feeToken() external pure returns (address) {
        return NATIVE;
    }

    /// @notice Make an Upwell for `coin`. Value: the launch fee, exactly. `p.quote` must be ETH.
    function createUpwell(CollectionParams calldata p, address coin)
        external
        payable
        nonReentrant
        returns (address collection)
    {
        if (!enabled) revert Disabled();
        if (msg.value != launchFee) revert WrongPayment();
        if (p.quote != NATIVE) revert WrongPayment();
        if (p.royaltyBps > MAX_ROYALTY_BPS) revert RoyaltyTooHigh();
        if (p.priceQuote < minPrice) revert PriceOutOfRange();
        if (!IUpwellVenueView(VENUE).isBuyable(coin)) revert NotBuyable();

        collection = UpwellCollectionDeployer.deploy(
            p, msg.sender, coin, VENUE, buyBps, protocolFeeBps, treasury, platformSigner
        );
        allCollections.push(collection);
        isFromFactory[collection] = true;
        coinOf[collection] = coin;
        emit CollectionCreated(msg.sender, collection, p);
        emit UpwellCreated(collection, coin, msg.sender, buyBps, protocolFeeBps);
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

    function setAssetOrigin(string calldata origin) external onlyOwner {
        _setAssetOrigin(origin);
    }

    function setLaunchFee(uint256 fee) external onlyOwner {
        _setLaunchFee(fee);
    }

    function setTerms(uint96 buyBps_, uint96 protocolFeeBps_, uint256 minPrice_)
        external
        onlyOwner
    {
        _setTerms(buyBps_, protocolFeeBps_, minPrice_);
    }

    function setEnabled(bool enabled_) external onlyOwner {
        enabled = enabled_;
        emit EnabledSet(enabled_);
    }

    /// @notice Refused: every owner-only setting would be gone for good while Upwells kept being
    ///         made.
    function renounceOwnership() public pure override {
        revert();
    }

    /// An HTTPS origin with no trailing slash, because the collection appends its own path to it.
    function _setAssetOrigin(string memory origin) private {
        bytes memory raw = bytes(origin);
        if (raw.length != 0) {
            bytes memory scheme = "https://";
            if (raw.length > MAX_ASSET_ORIGIN_BYTES || raw.length <= scheme.length) {
                revert InvalidAssetOrigin();
            }
            for (uint256 i = 0; i < scheme.length; i++) {
                if (raw[i] != scheme[i]) revert InvalidAssetOrigin();
            }
            if (raw[raw.length - 1] == "/") revert InvalidAssetOrigin();
        }
        assetOrigin = origin;
        emit AssetOriginSet(origin);
    }

    function _setLaunchFee(uint256 fee) private {
        if (fee > MAX_LAUNCH_FEE) revert FeeTooHigh();
        launchFee = fee;
        emit LaunchFeeSet(fee);
    }

    function _setTerms(uint96 buyBps_, uint96 protocolFeeBps_, uint256 minPrice_) private {
        if (buyBps_ == 0 || buyBps_ > MAX_BUY_BPS || protocolFeeBps_ > MAX_PROTOCOL_FEE_BPS) {
            revert FeeTooHigh();
        }
        if (minPrice_ == 0) revert PriceOutOfRange();
        buyBps = buyBps_;
        protocolFeeBps = protocolFeeBps_;
        minPrice = minPrice_;
        emit TermsSet(buyBps_, protocolFeeBps_, minPrice_);
    }
}
