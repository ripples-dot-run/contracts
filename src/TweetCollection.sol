// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import { ERC721 } from "@openzeppelin/contracts/token/ERC721/ERC721.sol";
import { Ownable, Ownable2Step } from "@openzeppelin/contracts/access/Ownable2Step.sol";
import { ReentrancyGuard } from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import { Strings } from "@openzeppelin/contracts/utils/Strings.sol";

/// @notice A finished, immutable-art collection launched from an authenticated social request.
/// Native ETH pays for public mints. The creator's free allowance shares the global supply;
/// it is not a reservation and may be exhausted by public mints. Tokens are issued in order,
/// from 1, with no claim of random assignment. No tokens are minted during deployment.
contract TweetCollection is ERC721, Ownable2Step, ReentrancyGuard {
    using Strings for uint256;

    struct Terms {
        string name;
        string symbol;
        uint256 mintPrice;
        uint32 maxSupply;
        uint32 maxMintsPerWallet;
        uint32 maxCreatorMints;
        string baseURI;
        string contractURI;
        address creator;
    }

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

    event Minted(
        address indexed recipient, uint256 firstTokenId, uint256 quantity, bool creatorMint
    );
    event CreatorClaimed(address indexed creator);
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

    constructor(Terms memory terms) ERC721(terms.name, terms.symbol) Ownable(terms.creator) {
        if (
            bytes(terms.name).length == 0 || bytes(terms.symbol).length == 0 || terms.maxSupply == 0
                || terms.maxMintsPerWallet == 0 || terms.maxMintsPerWallet > terms.maxSupply
                || terms.maxCreatorMints > terms.maxSupply
                || terms.mintPrice > type(uint256).max / terms.maxSupply
        ) revert InvalidTerms();
        if (
            !_absoluteMetadataURI(terms.baseURI) || !_absoluteMetadataURI(terms.contractURI)
                || bytes(terms.baseURI)[bytes(terms.baseURI).length - 1] != bytes1("/")
        ) revert InvalidMetadataURI();
        mintPrice = terms.mintPrice;
        maxSupply = terms.maxSupply;
        maxMintsPerWallet = terms.maxMintsPerWallet;
        maxCreatorMints = terms.maxCreatorMints;
        baseURI = terms.baseURI;
        contractURI = terms.contractURI;
        launcher = msg.sender;
        launcherHandoverAvailable = terms.creator == msg.sender;
    }

    /// @notice The wallet limit counts all public mints ever made, even after transferring away.
    function mint(uint256 quantity) external payable nonReentrant {
        _checkSupply(quantity);
        if (publicMinted[msg.sender] + quantity > maxMintsPerWallet) revert WalletCapExceeded();
        if (msg.value != mintPrice * quantity) revert WrongPayment();
        publicMinted[msg.sender] += quantity;
        _issue(msg.sender, quantity, false);
    }

    /// @notice Free creator mints have one lifetime allowance, shared across all recipients and
    /// ownership changes. They do not consume a recipient's separate public mint allowance.
    function creatorMint(address recipient, uint256 quantity) external nonReentrant onlyOwner {
        _checkSupply(quantity);
        if (creatorMinted + quantity > maxCreatorMints) revert CreatorCapExceeded();
        creatorMinted += quantity;
        _issue(recipient, quantity, true);
    }

    /// @notice The deployer may deliver initial custody after the launcher's authenticated X
    /// claim. This authority exists only if the deployer was the initial owner, expires at the
    /// first ownership transfer, and can never be restored. Owner and ETH payout change together.
    /// Later transfers use the inherited transferOwnership / acceptOwnership handshake.
    function handoverCreator(address creator) external onlyOwner {
        if (
            msg.sender != launcher || !launcherHandoverAvailable || creator == address(0)
                || creator == launcher
        ) revert HandoverUnavailable();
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
        // All counters reserve the whole batch before any ERC721 receiver callback.
        for (uint256 i; i < quantity; ++i) {
            _safeMint(recipient, first + i);
        }
        emit Minted(recipient, first, quantity, creatorMint_);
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
