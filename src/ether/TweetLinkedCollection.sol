// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import { ERC721 } from "@openzeppelin/contracts/token/ERC721/ERC721.sol";
import { Ownable, Ownable2Step } from "@openzeppelin/contracts/access/Ownable2Step.sol";
import { ReentrancyGuard } from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import { Strings } from "@openzeppelin/contracts/utils/Strings.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import { CollectionParams, Mode, IAllocationRecorder, IObjectRecorder } from "../Collection721.sol";
import { IEtherCurveSink } from "./EtherCollection.sol";

/// @notice Immutable-art ETH collection wired atomically to an ether-generation market.
/// Public mints buy for minters through the linked curve; free creator mints never earn
/// contribution credit. The creator allowance shares supply and is not a reservation.
contract TweetLinkedCollection is ERC721, Ownable2Step, ReentrancyGuard {
    using Strings for uint256;

    address public immutable FACTORY;
    address public constant QUOTE = address(0);
    uint8 public constant QUOTE_DECIMALS = 18;
    uint8 public constant MODE = 0;
    uint96 public constant PROTOCOL_FEE_BPS = 0;
    bool public constant metadataFrozen = true;
    uint96 public immutable nftAllocationBps;
    address public curveSink;
    address public allocationVesting;
    uint96 public mintToCurveBps;
    bool public objectClaim;

    uint256 public immutable mintPrice;
    uint32 public immutable maxSupply;
    uint32 public immutable maxMintsPerWallet;
    uint32 public immutable maxCreatorMints;
    address public immutable launcher;

    // Written only in the constructor. No owner or launcher can replace the metadata.
    string public baseURI;
    string public contractURI;
    uint256 public totalSupply;
    uint256 public creatorMinted;
    mapping(address minter => uint256 quantity) public publicMinted;
    bool public launcherHandoverAvailable;

    event BatchMinted(
        address indexed recipient, uint256 firstTokenId, uint256 quantity, bool creatorMint
    );
    event Minted(address indexed to, uint256 indexed tokenId);
    event CreatorClaimed(address indexed creator);
    event LinkedToCurve(
        address indexed curve, address indexed vesting, uint96 mintToCurveBps, bool objectClaim
    );
    event Withdrawn(address indexed creator, uint256 amount);

    error InvalidTerms();
    error InvalidMetadataURI();
    error InvalidQuantity();
    error WrongPayment();
    error SupplyExceeded();
    error WalletCapExceeded();
    error CreatorCapExceeded();
    error HandoverUnavailable();
    error RenounceDisabled();
    error NothingToWithdraw();
    error WithdrawalFailed();

    error NotFactory();
    error AlreadyLinked();
    error NotLinked();
    error SlippageExceeded();
    error InvalidLink();

    constructor(
        CollectionParams memory np,
        address creator,
        uint32 creatorCap,
        string memory collectionURI,
        uint96 allocationBps
    ) ERC721(np.name, np.symbol) Ownable(creator) {
        if (
            bytes(np.name).length == 0 || bytes(np.symbol).length == 0 || np.maxSupply == 0
                || np.maxSupply > type(uint32).max || np.perWalletCap == 0
                || np.perWalletCap > np.maxSupply || creatorCap > np.maxSupply
                || np.priceQuote > type(uint256).max / np.maxSupply || np.priceQuote == 0
                || np.quote != address(0) || np.mode != Mode.PREGEN || np.royaltyBps != 0
                || np.startTime != 0 || np.endTime != 0 || allocationBps == 0
                || allocationBps >= 10_000
        ) revert InvalidTerms();
        if (
            !_absoluteMetadataURI(np.baseURI) || !_absoluteMetadataURI(collectionURI)
                || bytes(np.baseURI)[bytes(np.baseURI).length - 1] != bytes1("/")
        ) revert InvalidMetadataURI();
        FACTORY = msg.sender;
        launcher = creator;
        launcherHandoverAvailable = true;
        mintPrice = np.priceQuote;
        maxSupply = uint32(np.maxSupply);
        maxMintsPerWallet = uint32(np.perWalletCap);
        maxCreatorMints = creatorCap;
        baseURI = np.baseURI;
        contractURI = collectionURI;
        nftAllocationBps = allocationBps;
    }

    /// The locker returns unused routed ETH; unsolicited ETH is still owed to the creator.
    receive() external payable { }

    /// Only the deploying factory can bind the curve, in its atomic linked launch transaction.
    function linkToCurve(address curve, address vesting, uint96 routeBps, bool claimByObject)
        external
    {
        if (msg.sender != FACTORY) revert NotFactory();
        if (curveSink != address(0)) revert AlreadyLinked();
        if (
            curve.code.length == 0 || vesting.code.length == 0 || routeBps > 10_000
                || Math.mulDiv(mintPrice, routeBps, 10_000) == 0
                || IEtherCurveSink(curve).QUOTE() != QUOTE
        ) revert InvalidLink();
        curveSink = curve;
        allocationVesting = vesting;
        mintToCurveBps = routeBps;
        objectClaim = claimByObject;
        emit LinkedToCurve(curve, vesting, routeBps, claimByObject);
    }

    function mint(uint256 quantity) external payable nonReentrant {
        _publicMint(quantity, 0);
    }

    /// The floor protects a minter whose expected contribution changes before inclusion.
    function mint(uint256 quantity, uint256 minRoutedTotal) external payable nonReentrant {
        _publicMint(quantity, minRoutedTotal);
    }

    function _publicMint(uint256 quantity, uint256 minRoutedTotal) private {
        _checkSupply(quantity);
        if (publicMinted[msg.sender] + quantity > maxMintsPerWallet) revert WalletCapExceeded();
        if (msg.value != mintPrice * quantity) revert WrongPayment();
        publicMinted[msg.sender] += quantity;
        uint256 first = totalSupply + 1;
        // Reserve the full batch before both curve calls and ERC721 receiver callbacks.
        totalSupply += quantity;
        uint256 spent = _route(msg.sender, first, quantity, msg.value);
        if (spent < minRoutedTotal) revert SlippageExceeded();
        _safeIssue(msg.sender, first, quantity, false);
    }

    function _route(address minter, uint256 first, uint256 quantity, uint256 due)
        private
        returns (uint256 spent)
    {
        address sink = curveSink;
        if (sink == address(0)) revert NotLinked();
        if (IEtherCurveSink(sink).graduated()) return 0;
        uint256 routed = Math.mulDiv(due, mintToCurveBps, 10_000);
        uint256 target = IEtherCurveSink(sink).GRADUATION_QUOTE();
        uint256 raised = IEtherCurveSink(sink).realQuote();
        uint256 remaining = target > raised ? target - raised : 0;
        if (routed > remaining) routed = remaining;
        if (routed == 0) return 0;
        uint256 beforeBalance = address(this).balance;
        spent = IEtherCurveSink(sink).contribute{ value: routed }(routed);
        if (spent > routed || address(this).balance != beforeBalance - spent) {
            revert WrongPayment();
        }
        if (spent != 0) {
            if (objectClaim) {
                IObjectRecorder(allocationVesting).recordContribution(first, quantity, spent);
            } else {
                IAllocationRecorder(allocationVesting).recordContribution(minter, spent);
            }
        }
    }

    // Standard collection reads keep linked-market discovery and existing clients compatible.
    function PRICE_QUOTE() external view returns (uint256) {
        return mintPrice;
    }

    function MAX_SUPPLY() external view returns (uint256) {
        return maxSupply;
    }

    function PER_WALLET_CAP() external view returns (uint256) {
        return maxMintsPerWallet;
    }

    function CREATOR() external view returns (address) {
        return owner();
    }

    function mintedBy(address minter) external view returns (uint256) {
        return publicMinted[minter];
    }

    function creatorClaimable() external view returns (uint256) {
        return address(this).balance;
    }

    /// @notice Free creator mints have one lifetime allowance, shared across all recipients and
    /// ownership changes. They do not consume a recipient's separate public mint allowance.
    function creatorMint(address recipient, uint256 quantity) external nonReentrant onlyOwner {
        if (curveSink == address(0)) revert NotLinked();
        _checkSupply(quantity);
        if (creatorMinted + quantity > maxCreatorMints) revert CreatorCapExceeded();
        creatorMinted += quantity;
        _issue(recipient, quantity, true);
    }

    /// @notice The initial launcher may deliver custody after its authenticated X claim.
    /// This authority belongs to the initial creator, expires at the
    /// first ownership transfer, and can never be restored. Owner and ETH payout change together.
    /// Later transfers use the inherited transferOwnership / acceptOwnership handshake.
    function handoverCreator(address creator) external onlyOwner {
        if (
            msg.sender != launcher || !launcherHandoverAvailable || creator == address(0)
                || creator == launcher
        ) {
            revert HandoverUnavailable();
        }
        _transferOwnership(creator);
        emit CreatorClaimed(creator);
    }

    /// @notice Anyone may deliver the balance, but it can only go to the current creator.
    function withdraw() external nonReentrant {
        address recipient = owner();
        uint256 amount = address(this).balance;
        if (amount == 0) revert NothingToWithdraw();
        (bool success,) = recipient.call{ value: amount }("");
        if (!success) revert WithdrawalFailed();
        emit Withdrawn(recipient, amount);
    }

    function tokenURI(uint256 tokenId) public view override returns (string memory) {
        _requireOwned(tokenId);
        return string.concat(baseURI, tokenId.toString(), ".json");
    }

    /// @notice Prevents permanently stranding revenue and the remaining creator allowance.
    function renounceOwnership() public view override onlyOwner {
        revert RenounceDisabled();
    }

    function _transferOwnership(address newOwner) internal override {
        if (owner() != address(0)) launcherHandoverAvailable = false;
        super._transferOwnership(newOwner);
    }

    function _checkSupply(uint256 quantity) private view {
        if (quantity == 0) revert InvalidQuantity();
        if (quantity > maxSupply - totalSupply) revert SupplyExceeded();
    }

    function _issue(address recipient, uint256 quantity, bool creatorMint_) private {
        uint256 first = totalSupply + 1;
        totalSupply += quantity;
        _safeIssue(recipient, first, quantity, creatorMint_);
    }

    function _safeIssue(address recipient, uint256 first, uint256 quantity, bool creatorMint_)
        private
    {
        for (uint256 i; i < quantity; ++i) {
            _safeMint(recipient, first + i);
            emit Minted(recipient, first + i);
        }
        emit BatchMinted(recipient, first, quantity, creatorMint_);
    }

    function _absoluteMetadataURI(string memory uri) private pure returns (bool) {
        bytes memory value = bytes(uri);
        // The publisher validates content addressing (CID, Arweave ID, or the immutable
        // manifest digest embedded in the HTTPS route) before deployment. No URI is mutable.
        return (value.length > 7 && bytes7(value) == bytes7("ipfs://"))
            || (value.length > 5 && bytes5(value) == bytes5("ar://"))
            || (value.length > 8 && bytes8(value) == bytes8("https://"));
    }
}
