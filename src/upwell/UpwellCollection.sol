// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import { ERC721 } from "@openzeppelin/contracts/token/ERC721/ERC721.sol";
import { ERC2981 } from "@openzeppelin/contracts/token/common/ERC2981.sol";
import { Ownable, Ownable2Step } from "@openzeppelin/contracts/access/Ownable2Step.sol";
import { ReentrancyGuard } from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import { Strings } from "@openzeppelin/contracts/utils/Strings.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import { IPullEscrow } from "../interfaces/IPullEscrow.sol";
import { CollectionParams, ILaunchpad, Mode } from "../Collection721.sol";

/// The buyer an Upwell's mints go through (`UpwellPonsVenue`).
interface IUpwellVenue {
    function buy(address coin, address recipient, uint256 minOut)
        external
        payable
        returns (uint256 bought, uint256 spent);
}

/// @notice An Upwell: a drop for a coin launched somewhere else, where every mint buys the coin
///         (docs/plans/2026-10-24-upwell.md). It is the ether generation's drop, priced in ETH, with
///         the same pieces, reveal, metadata, withdrawals and events as `EtherCollection`, so the
///         reveal worker and every reader of a drop read it unchanged.
///
///         One thing differs. `BUY_BPS` of every mint's price buys `COIN` through `VENUE` in the
///         same call and the coins go straight to the minter, who names the fewest coins they
///         accept. A buy that fails or falls short fails the mint, so no piece is ever minted
///         without its buy. The rest of the price is the drop's revenue, split creator and
///         protocol on withdrawal as on any drop.
contract UpwellCollection is ERC721, ERC2981, Ownable2Step, ReentrancyGuard, IPullEscrow {
    using Strings for uint256;

    uint256 public constant MAX_MINT_PER_TX = 20;
    uint96 public constant BPS_DENOMINATOR = 10_000;
    /// An Upwell is priced and settled in the chain's own coin.
    address public constant QUOTE = address(0);
    uint8 public constant QUOTE_DECIMALS = 18;
    /// Not linked to a Ripples curve. Kept so a reader that asks a drop for its link gets the
    /// answer it gets from an unlinked drop.
    address public constant curveSink = address(0);
    address public constant allocationVesting = address(0);
    uint96 public constant mintToCurveBps = 0;

    address public immutable FACTORY;
    address public immutable CREATOR;
    address public immutable TREASURY;
    /// The coin every mint buys, and the buyer that buys it.
    address public immutable COIN;
    address public immutable VENUE;
    /// The share of each mint's price that buys the coin.
    uint96 public immutable BUY_BPS;
    uint256 public immutable PRICE_QUOTE;
    uint256 public immutable MAX_SUPPLY;
    uint256 public immutable PER_WALLET_CAP;
    uint64 public immutable START_TIME;
    uint64 public immutable END_TIME;
    /// The protocol's share of the revenue the buy leaves, fixed at creation.
    uint96 public immutable PROTOCOL_FEE_BPS;
    Mode public immutable MODE;

    address public platformSigner;
    string public baseURI;
    string public placeholderURI;
    string public contractURI;
    bool public metadataFrozen;

    uint256 public totalSupply;
    mapping(address minter => uint256) public mintedBy;
    mapping(uint256 tokenId => string) private _tokenURIs;

    uint256 public attributedReceipts;
    uint256 public creatorWithdrawn;
    uint256 public protocolWithdrawn;
    /// What every mint so far spent on the coin, and the coins it bought.
    uint256 public totalSpentOnCoin;
    uint256 public totalCoinBought;

    event Minted(address indexed to, uint256 indexed tokenId);
    event UpwellBuy(address indexed minter, uint256 quantity, uint256 spent, uint256 bought);
    event Revealed(uint256 indexed tokenId, string uri);
    event BaseURISet(string uri);
    event ContractURIUpdated();
    event PlaceholderURISet(string uri);
    event MetadataFrozen();
    event PlatformSignerSet(address indexed signer);
    event CreatorWithdrawal(address indexed to, uint256 amount);
    event ProtocolWithdrawal(address indexed to, uint256 amount);
    event UnattributedRecovered(address indexed to, uint256 amount);

    error ZeroAddress();
    error ZeroSupply();
    error InvalidWindow();
    error InvalidQuantity();
    error NotStarted();
    error Ended();
    error SupplyExceeded();
    error WalletCapExceeded();
    error WrongPayment();
    error FeeTooHigh();
    error NotPlatformSigner();
    error NotTokenOwner();
    error NotRevealable();
    error AlreadyRevealed();
    error MetadataLocked();
    error EmptyURI();
    error NothingToWithdraw();
    error NotAContract();
    error PriceOutOfRange();
    error NativeTransferFailed();
    /// A mint names no floor on the coins it buys. A client written for an ordinary drop sends
    /// zero there, and a buy with no floor is one a sandwich can take entirely.
    error MissingCoinFloor();

    constructor(
        CollectionParams memory p,
        address creator,
        address coin,
        address venue,
        uint96 buyBps,
        uint96 protocolFeeBps,
        address treasury_,
        address platformSigner_
    ) ERC721(p.name, p.symbol) Ownable(creator) {
        if (creator == address(0) || treasury_ == address(0) || platformSigner_ == address(0)) {
            revert ZeroAddress();
        }
        if (coin.code.length == 0 || venue.code.length == 0) revert NotAContract();
        if (p.quote != address(0)) revert WrongPayment();
        if (p.maxSupply == 0) revert ZeroSupply();
        if (buyBps == 0 || buyBps >= BPS_DENOMINATOR || protocolFeeBps > BPS_DENOMINATOR) {
            revert FeeTooHigh();
        }
        // A price whose buy share floors to nothing would mint pieces that buy nothing.
        if (Math.mulDiv(p.priceQuote, buyBps, BPS_DENOMINATOR) == 0) revert PriceOutOfRange();
        if (p.mode == Mode.LIVE && bytes(p.placeholderURI).length == 0) revert EmptyURI();

        uint64 start = p.startTime == 0 ? uint64(block.timestamp) : p.startTime;
        if (p.endTime != 0 && (p.endTime <= start || p.endTime <= block.timestamp)) {
            revert InvalidWindow();
        }

        FACTORY = msg.sender;
        CREATOR = creator;
        TREASURY = treasury_;
        COIN = coin;
        VENUE = venue;
        BUY_BPS = buyBps;
        PRICE_QUOTE = p.priceQuote;
        MAX_SUPPLY = p.maxSupply;
        PER_WALLET_CAP = p.perWalletCap;
        START_TIME = start;
        END_TIME = p.endTime;
        PROTOCOL_FEE_BPS = protocolFeeBps;
        MODE = p.mode;
        platformSigner = platformSigner_;
        baseURI = p.baseURI;
        placeholderURI = p.placeholderURI;
        contractURI = _initialContractURI();

        _setDefaultRoyalty(creator, p.royaltyBps);
    }

    /// Nothing is meant to pay this contract outside `mint`; whatever does is unattributed and
    /// recoverable by the creator.
    receive() external payable { }

    /// @notice Mint `qty` pieces for exactly `PRICE_QUOTE * qty` in value. `BUY_BPS` of it buys
    ///         the coin for the caller, who receives at least `minCoinOut` of it or nothing at all.
    function mint(uint256 qty, uint256 minCoinOut)
        external
        payable
        nonReentrant
        returns (uint256 bought)
    {
        if (minCoinOut == 0) revert MissingCoinFloor();
        _checkWindow(msg.sender, qty);
        uint256 due = PRICE_QUOTE * qty;
        if (msg.value != due) revert WrongPayment();
        uint256 spend = Math.mulDiv(due, BUY_BPS, BPS_DENOMINATOR);
        // A buy that completes the coin's curve spends less than it was sent, and the venue pays
        // the difference back to the minter, so the total records what the coins cost.
        uint256 spent;
        (bought, spent) = IUpwellVenue(VENUE).buy{ value: spend }(COIN, msg.sender, minCoinOut);
        attributedReceipts += due - spend;
        totalSpentOnCoin += spent;
        totalCoinBought += bought;
        _issue(msg.sender, qty);
        emit UpwellBuy(msg.sender, qty, spent, bought);
    }

    function creatorWithdraw() external nonReentrant {
        if (_creatorWithdraw() == 0) revert NothingToWithdraw();
    }

    function protocolWithdraw() external nonReentrant {
        if (_protocolWithdraw() == 0) revert NothingToWithdraw();
    }

    /// @inheritdoc IPullEscrow
    function owed(address token, address account) public view returns (uint256 amount) {
        if (token != QUOTE) return 0;
        if (account == CREATOR) amount = creatorClaimable();
        if (account == treasury()) amount += protocolClaimable();
    }

    /// @inheritdoc IPullEscrow
    function totalOwed(address token) public view returns (uint256) {
        if (token != QUOTE) return 0;
        return creatorClaimable() + protocolClaimable();
    }

    /// @inheritdoc IPullEscrow
    function claim(address token) external nonReentrant returns (uint256 amount) {
        return _claimTo(token, msg.sender);
    }

    /// @inheritdoc IPullEscrow
    function claimFor(address token, address account) external nonReentrant returns (uint256) {
        return _claimTo(token, account);
    }

    /// @notice Move ETH that arrived outside `mint` to the creator.
    function recoverUnattributed() external nonReentrant returns (uint256 amount) {
        amount = unattributedBalance();
        if (amount == 0) revert NothingToWithdraw();
        _send(CREATOR, amount);
        emit UnattributedRecovered(CREATOR, amount);
    }

    function receiptsSettled() public view returns (uint256) {
        return address(this).balance + creatorWithdrawn + protocolWithdrawn;
    }

    function lifetimeReceipts() public view returns (uint256) {
        uint256 settled = receiptsSettled();
        uint256 attributed = attributedReceipts;
        return settled < attributed ? settled : attributed;
    }

    function unattributedBalance() public view returns (uint256) {
        uint256 unmatched = receiptsSettled() - lifetimeReceipts();
        uint256 balance = address(this).balance;
        return unmatched < balance ? unmatched : balance;
    }

    function protocolShare() public view returns (uint256) {
        return Math.mulDiv(lifetimeReceipts(), PROTOCOL_FEE_BPS, BPS_DENOMINATOR);
    }

    function creatorShare() public view returns (uint256) {
        return lifetimeReceipts() - protocolShare();
    }

    function creatorClaimable() public view returns (uint256) {
        return _claimable(creatorShare(), creatorWithdrawn);
    }

    function protocolClaimable() public view returns (uint256) {
        return _claimable(protocolShare(), protocolWithdrawn);
    }

    function setTokenURI(uint256 tokenId, string calldata uri) external {
        if (MODE != Mode.LIVE) revert NotRevealable();
        address holder = _requireOwned(tokenId);
        if (msg.sender != platformSigner) {
            if (msg.sender != owner()) revert NotPlatformSigner();
            if (holder != msg.sender) revert NotTokenOwner();
        }
        if (bytes(uri).length == 0) revert EmptyURI();
        if (bytes(_tokenURIs[tokenId]).length != 0) revert AlreadyRevealed();
        _tokenURIs[tokenId] = uri;
        emit Revealed(tokenId, uri);
    }

    function setBaseURI(string calldata uri) external onlyOwner {
        if (MODE != Mode.PREGEN) revert NotRevealable();
        if (metadataFrozen) revert MetadataLocked();
        if (bytes(uri).length == 0) revert EmptyURI();
        baseURI = uri;
        emit BaseURISet(uri);
    }

    function setContractURI(string calldata uri) external onlyOwner {
        if (bytes(uri).length == 0) revert EmptyURI();
        contractURI = uri;
        emit ContractURIUpdated();
    }

    function setPlaceholderURI(string calldata uri) external onlyOwner {
        if (MODE != Mode.LIVE) revert NotRevealable();
        if (metadataFrozen) revert MetadataLocked();
        if (bytes(uri).length == 0) revert EmptyURI();
        placeholderURI = uri;
        emit PlaceholderURISet(uri);
    }

    function freezeMetadata() external onlyOwner {
        if (MODE == Mode.PREGEN && bytes(baseURI).length == 0) revert EmptyURI();
        metadataFrozen = true;
        emit MetadataFrozen();
    }

    function setPlatformSigner(address signer) external {
        if (msg.sender != platformSigner && msg.sender != factoryOwner()) {
            revert NotPlatformSigner();
        }
        if (signer == address(0)) revert ZeroAddress();
        platformSigner = signer;
        emit PlatformSignerSet(signer);
    }

    function treasury() public view returns (address) {
        if (FACTORY.code.length == 0) return TREASURY;
        try ILaunchpad(FACTORY).treasury() returns (address current) {
            if (current != address(0)) return current;
        } catch { }
        return TREASURY;
    }

    function factoryOwner() public view returns (address) {
        if (FACTORY.code.length == 0) return address(0);
        try ILaunchpad(FACTORY).owner() returns (address current) {
            return current;
        } catch {
            return address(0);
        }
    }

    function isRevealed(uint256 tokenId) external view returns (bool) {
        return bytes(_tokenURIs[tokenId]).length != 0;
    }

    function tokenURI(uint256 tokenId) public view override returns (string memory) {
        _requireOwned(tokenId);
        if (MODE == Mode.PREGEN) return string.concat(baseURI, tokenId.toString());
        string memory uri = _tokenURIs[tokenId];
        return bytes(uri).length == 0 ? placeholderURI : uri;
    }

    function supportsInterface(bytes4 interfaceId)
        public
        view
        override(ERC721, ERC2981)
        returns (bool)
    {
        return super.supportsInterface(interfaceId);
    }

    function _initialContractURI() private view returns (string memory) {
        if (msg.sender.code.length == 0) return "";
        try ILaunchpad(msg.sender).assetOrigin() returns (string memory origin) {
            if (bytes(origin).length == 0) return "";
            return string.concat(
                origin,
                "/v1/collection-assets/",
                Strings.toHexString(address(this)),
                "/contract.json?chainId=",
                Strings.toString(block.chainid)
            );
        } catch {
            return "";
        }
    }

    function _send(address to, uint256 amount) private {
        (bool ok,) = to.call{ value: amount }("");
        if (!ok) revert NativeTransferFailed();
    }

    function _claimTo(address token, address account) private returns (uint256 amount) {
        if (token != QUOTE) revert NothingOwed();
        if (account == CREATOR) amount = _creatorWithdraw();
        if (account == treasury()) amount += _protocolWithdraw();
        if (amount == 0) revert NothingOwed();
    }

    function _creatorWithdraw() private returns (uint256 amount) {
        amount = creatorClaimable();
        if (amount == 0) return 0;
        creatorWithdrawn += amount;
        _send(CREATOR, amount);
        emit CreatorWithdrawal(CREATOR, amount);
        emit Claimed(QUOTE, CREATOR, amount);
    }

    function _protocolWithdraw() private returns (uint256 amount) {
        amount = protocolClaimable();
        if (amount == 0) return 0;
        address to = treasury();
        protocolWithdrawn += amount;
        _send(to, amount);
        emit ProtocolWithdrawal(to, amount);
        emit Claimed(QUOTE, to, amount);
    }

    function _claimable(uint256 share, uint256 taken) private view returns (uint256) {
        if (share <= taken) return 0;
        uint256 due = share - taken;
        uint256 balance = address(this).balance;
        return due < balance ? due : balance;
    }

    function _checkWindow(address to, uint256 qty) private view {
        if (qty == 0 || qty > MAX_MINT_PER_TX) revert InvalidQuantity();
        if (block.timestamp < START_TIME) revert NotStarted();
        if (END_TIME != 0 && block.timestamp > END_TIME) revert Ended();
        if (totalSupply + qty > MAX_SUPPLY) revert SupplyExceeded();
        if (PER_WALLET_CAP != 0 && mintedBy[to] + qty > PER_WALLET_CAP) revert WalletCapExceeded();
    }

    function _issue(address to, uint256 qty) private {
        uint256 startId = totalSupply;
        totalSupply = startId + qty;
        mintedBy[to] += qty;
        for (uint256 i = 1; i <= qty; i++) {
            uint256 tokenId = startId + i;
            _safeMint(to, tokenId);
            emit Minted(to, tokenId);
        }
    }
}
