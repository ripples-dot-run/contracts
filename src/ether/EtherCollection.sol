// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import { ERC721 } from "@openzeppelin/contracts/token/ERC721/ERC721.sol";
import { ERC2981 } from "@openzeppelin/contracts/token/common/ERC2981.sol";
import { Ownable, Ownable2Step } from "@openzeppelin/contracts/access/Ownable2Step.sol";
import { ReentrancyGuard } from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { IERC20Metadata } from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { Strings } from "@openzeppelin/contracts/utils/Strings.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import { IPullEscrow } from "../interfaces/IPullEscrow.sol";
import { ERC721WalletPass } from "../pass/ERC721WalletPass.sol";
import { IERC721WalletPassIssuer } from "../pass/IERC721WalletPassIssuer.sol";
import {
    CollectionParams,
    ILaunchpad,
    IAllocationRecorder,
    IObjectRecorder,
    Mode
} from "../Collection721.sol";

/// The ether generation's curve: a contribution is spent on the curve for the minters and the
/// call says how much the curve took. The collection counts the rest as revenue.
interface IEtherCurveSink {
    function contribute(uint256 quoteIn) external payable returns (uint256 spent);
    function QUOTE() external view returns (address);
    function graduated() external view returns (bool);
    function GRADUATION_QUOTE() external view returns (uint256);
    function realQuote() external view returns (uint256);
}

/// @notice A drop on the ether generation. `Collection721` with the quote made a currency that
///         may be the chain's own coin: a collector mints with value when the drop is priced in
///         ETH (one call, no approval) and with an allowance when it is priced in an ERC-20, as
///         before. Revenue is split creator/protocol on withdrawal and only quote a mint paid is
///         splittable; both are read off the live balance, so a native drop reads
///         `address(this).balance` where an ERC-20 one reads `balanceOf`.
///
///         A linked drop's routed share is spent on the curve for its minters the moment the
///         mint lands (see `EtherLocker.contribute`), and what the curve did not take comes back
///         and counts as ordinary revenue, so `attributedReceipts` never counts money that left.
///
///         Every piece is also an ERC-8426 wallet pass, exactly as on `Collection721`: `passURI`
///         resolves under the factory's `passOrigin()`, `PassUpdate` fires on mint, transfer and
///         reveal, and `passIssuer()` is the identity the factory publishes.
contract EtherCollection is
    ERC721WalletPass,
    ERC2981,
    Ownable2Step,
    ReentrancyGuard,
    IPullEscrow,
    IERC721WalletPassIssuer
{
    using SafeERC20 for IERC20;
    using Strings for uint256;

    uint256 public constant MAX_MINT_PER_TX = 20;
    uint96 public constant BPS_DENOMINATOR = 10_000;

    /// The asset this drop is priced and settled in. `address(0)` is the chain's own coin.
    address public immutable QUOTE;
    uint8 public immutable QUOTE_DECIMALS;
    address public immutable FACTORY;
    address public immutable CREATOR;
    address public immutable TREASURY;
    uint256 public immutable PRICE_QUOTE;
    uint256 public immutable MAX_SUPPLY;
    uint256 public immutable PER_WALLET_CAP;
    uint64 public immutable START_TIME;
    uint64 public immutable END_TIME;
    uint96 public immutable PROTOCOL_FEE_BPS;
    Mode public immutable MODE;

    address public platformSigner;
    string public baseURI;
    string public placeholderURI;
    string public contractURI;
    bool public metadataFrozen;

    address public curveSink;
    address public allocationVesting;
    uint96 public mintToCurveBps;
    bool public objectClaim;

    uint256 public totalSupply;
    mapping(address minter => uint256) public mintedBy;
    mapping(uint256 tokenId => string) private _tokenURIs;

    uint256 public attributedReceipts;
    uint256 public creatorWithdrawn;
    uint256 public protocolWithdrawn;

    event Minted(address indexed to, uint256 indexed tokenId);
    event LinkedToCurve(
        address indexed curve, address indexed vesting, uint96 mintToCurveBps, bool objectClaim
    );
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
    error NotFactory();
    error NotAContract();
    error AlreadyLinked();
    error SlippageExceeded();
    error QuoteMismatch();
    error PriceOutOfRange();
    error NativeTransferFailed();

    constructor(
        CollectionParams memory p,
        address creator,
        uint96 protocolFeeBps,
        address quote,
        address treasury_,
        address platformSigner_
    ) ERC721(p.name, p.symbol) ERC721WalletPass(_initialPassBaseURI()) Ownable(creator) {
        if (creator == address(0) || treasury_ == address(0)) {
            revert ZeroAddress();
        }
        if (quote != address(0) && quote.code.length == 0) revert NotAContract();
        if (platformSigner_ == address(0)) revert ZeroAddress();
        if (p.maxSupply == 0) revert ZeroSupply();
        if (protocolFeeBps > BPS_DENOMINATOR) revert FeeTooHigh();
        if (p.mode == Mode.LIVE && bytes(p.placeholderURI).length == 0) revert EmptyURI();

        uint64 start = p.startTime == 0 ? uint64(block.timestamp) : p.startTime;
        if (p.endTime != 0 && (p.endTime <= start || p.endTime <= block.timestamp)) {
            revert InvalidWindow();
        }

        QUOTE = quote;
        QUOTE_DECIMALS = quote == address(0) ? 18 : _quoteDecimals(quote);
        FACTORY = msg.sender;
        CREATOR = creator;
        TREASURY = treasury_;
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

    /// The curve returns the part of a contribution it did not spend, and nothing else is meant
    /// to pay this contract outside `mint`; whatever does is unattributed and recoverable.
    receive() external payable { }

    /// @notice Wire this collection to its launch's curve, once, at deploy time. See
    ///         `Collection721.linkToCurve`.
    function linkToCurve(
        address curveSink_,
        address vesting_,
        uint96 mintToCurveBps_,
        bool objectClaim_
    ) external {
        if (msg.sender != FACTORY) revert NotFactory();
        if (curveSink != address(0)) revert AlreadyLinked();
        if (curveSink_ == address(0) || vesting_ == address(0)) revert ZeroAddress();
        if (curveSink_.code.length == 0 || vesting_.code.length == 0) revert NotAContract();
        if (mintToCurveBps_ > BPS_DENOMINATOR) revert FeeTooHigh();
        if (Math.mulDiv(PRICE_QUOTE, mintToCurveBps_, BPS_DENOMINATOR) == 0) {
            revert PriceOutOfRange();
        }
        if (IEtherCurveSink(curveSink_).QUOTE() != QUOTE) revert QuoteMismatch();
        curveSink = curveSink_;
        allocationVesting = vesting_;
        mintToCurveBps = mintToCurveBps_;
        objectClaim = objectClaim_;
        emit LinkedToCurve(curveSink_, vesting_, mintToCurveBps_, objectClaim_);
    }

    /// @notice Mint. A drop priced in ETH takes exactly `PRICE_QUOTE * qty` as the call's value;
    ///         one priced in an ERC-20 pulls it under an allowance and takes no value.
    ///         `minRoutedTotal` is the floor on quote the linked curve actually took for the
    ///         minter; see `Collection721.mint` for why there is a floor.
    function mint(uint256 qty, uint256 minRoutedTotal) external payable nonReentrant {
        _checkWindow(msg.sender, qty);
        uint256 due = PRICE_QUOTE * qty;
        if (QUOTE == address(0)) {
            if (msg.value != due) revert WrongPayment();
        } else {
            if (msg.value != 0) revert WrongPayment();
            if (due != 0) _pullExact(msg.sender, due);
        }
        uint256 routed;
        if (due != 0) routed = _attribute(msg.sender, due, qty);
        if (routed < minRoutedTotal) revert SlippageExceeded();
        _issue(msg.sender, qty);
    }

    function creatorWithdraw() external nonReentrant {
        if (_creatorWithdraw() == 0) revert NothingToWithdraw();
    }

    function protocolWithdraw() external nonReentrant {
        if (_protocolWithdraw() == 0) revert NothingToWithdraw();
    }

    // IPullEscrow, as adapters over the share accounting, exactly as `Collection721` does it and
    // for the same reasons. Only `QUOTE` is ever owed, and on a native drop that is `address(0)`.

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

    /// @notice Move quote that arrived outside `mint` to the immutable creator.
    function recoverUnattributed() external nonReentrant returns (uint256 amount) {
        amount = unattributedBalance();
        if (amount == 0) revert NothingToWithdraw();
        _transferExact(CREATOR, amount);
        emit UnattributedRecovered(CREATOR, amount);
    }

    function receiptsSettled() public view returns (uint256) {
        return _balance() + creatorWithdrawn + protocolWithdrawn;
    }

    function lifetimeReceipts() public view returns (uint256) {
        uint256 settled = receiptsSettled();
        uint256 attributed = attributedReceipts;
        return settled < attributed ? settled : attributed;
    }

    function unattributedBalance() public view returns (uint256) {
        uint256 unmatched = receiptsSettled() - lifetimeReceipts();
        uint256 balance = _balance();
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
        // The pass shows the artwork, so a reveal is a pass that went stale.
        _passUpdate(tokenId);
    }

    function setBaseURI(string calldata uri) external onlyOwner {
        if (MODE != Mode.PREGEN) revert NotRevealable();
        if (metadataFrozen) revert MetadataLocked();
        if (bytes(uri).length == 0) revert EmptyURI();
        baseURI = uri;
        emit BaseURISet(uri);
        // Ids run from 1 to `totalSupply` (`_issue`), so that is the range of passes that moved.
        if (totalSupply != 0) _batchPassUpdate(1, totalSupply);
    }

    /// @notice Repoint where this collection's passes resolve (ERC-8426). Movable once the
    ///         artwork is frozen, as `setContractURI` is: it is the endpoint that serves the
    ///         pass, not the artwork the pass shows. See `Collection721.setPassBaseURI`.
    function setPassBaseURI(string calldata uri) external onlyOwner {
        if (bytes(uri).length == 0) revert EmptyURI();
        _setPassBaseURI(uri);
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

    /// @notice The issuer identity for this collection's passes, as the deploying factory
    ///         publishes it; `{}` when it publishes none. See `Collection721.passIssuer`.
    function passIssuer() external view returns (string memory) {
        if (FACTORY.code.length != 0) {
            try ILaunchpad(FACTORY).passIssuer() returns (string memory issuer) {
                if (bytes(issuer).length != 0) return issuer;
            } catch { }
        }
        return "{}";
    }

    function supportsInterface(bytes4 interfaceId)
        public
        view
        override(ERC721WalletPass, ERC2981)
        returns (bool)
    {
        return interfaceId == type(IERC721WalletPassIssuer).interfaceId
            || super.supportsInterface(interfaceId);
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

    /// The pass counterpart of `_initialContractURI`; see `Collection721._initialPassBaseURI`.
    function _initialPassBaseURI() private view returns (string memory) {
        if (msg.sender.code.length == 0) return "";
        try ILaunchpad(msg.sender).passOrigin() returns (string memory origin) {
            if (bytes(origin).length == 0) return "";
            return string.concat(
                origin,
                "/pass/eip155/",
                Strings.toString(block.chainid),
                "/",
                Strings.toHexString(address(this)),
                "/"
            );
        } catch {
            return "";
        }
    }

    /// Credit `due`. Standalone: all revenue. Linked: route `mintToCurveBps` into the curve,
    /// where it buys the minters their tokens, record what the curve took for the allocation,
    /// and count the rest as revenue. The routed amount is capped at what the curve still needs
    /// to graduate; a graduated curve takes nothing.
    function _attribute(address minter, uint256 due, uint256 qty) private returns (uint256 spent) {
        address sink = curveSink;
        if (sink == address(0)) {
            attributedReceipts += due;
            return 0;
        }
        uint256 routed = Math.mulDiv(due, mintToCurveBps, BPS_DENOMINATOR);
        if (routed != 0 && !IEtherCurveSink(sink).graduated()) {
            uint256 raised = IEtherCurveSink(sink).realQuote();
            uint256 target = IEtherCurveSink(sink).GRADUATION_QUOTE();
            uint256 remaining = target > raised ? target - raised : 0;
            if (routed > remaining) routed = remaining;
        } else {
            routed = 0;
        }
        if (routed == 0) {
            attributedReceipts += due;
            return 0;
        }
        uint256 before = _balance();
        if (before < routed) revert WrongPayment();
        // One call site for both kinds of drop: a native drop sends the routed amount as value,
        // an ERC-20 drop approves it and sends none. Same calls in the same order as before;
        // the single site is worth about 90 bytes toward the deployer library's EIP-170 room.
        bool native = QUOTE == address(0);
        if (!native) IERC20(QUOTE).forceApprove(sink, routed);
        spent = IEtherCurveSink(sink).contribute{ value: native ? routed : 0 }(routed);
        if (!native) IERC20(QUOTE).forceApprove(sink, 0);
        if (spent > routed || _balance() != before - spent) revert WrongPayment();
        if (spent != 0) {
            if (objectClaim) {
                IObjectRecorder(allocationVesting).recordContribution(totalSupply + 1, qty, spent);
            } else {
                IAllocationRecorder(allocationVesting).recordContribution(minter, spent);
            }
        }
        attributedReceipts += due - spent;
    }

    function _balance() private view returns (uint256) {
        return QUOTE == address(0) ? address(this).balance : _tokenBalance(address(this));
    }

    /// Every ERC-20 balance read goes through here. One external call site instead of nine
    /// inline ones is worth about half a kilobyte of runtime, and the deployer library that
    /// carries this contract's creation code is held under EIP-170 by exactly that margin.
    function _tokenBalance(address account) private view returns (uint256) {
        return IERC20(QUOTE).balanceOf(account);
    }

    function _pullExact(address from, uint256 amount) private {
        IERC20 token = IERC20(QUOTE);
        uint256 fromBefore = _tokenBalance(from);
        uint256 balanceBefore = _tokenBalance(address(this));
        token.safeTransferFrom(from, address(this), amount);
        uint256 fromAfter = _tokenBalance(from);
        uint256 balanceAfter = _tokenBalance(address(this));
        if (
            fromAfter > fromBefore || fromBefore - fromAfter != amount
                || balanceAfter < balanceBefore || balanceAfter - balanceBefore != amount
        ) revert WrongPayment();
    }

    function _transferExact(address to, uint256 amount) private {
        if (QUOTE == address(0)) {
            (bool ok,) = to.call{ value: amount }("");
            if (!ok) revert NativeTransferFailed();
            return;
        }
        IERC20 token = IERC20(QUOTE);
        uint256 balanceBefore = _tokenBalance(address(this));
        uint256 toBefore = _tokenBalance(to);
        token.safeTransfer(to, amount);
        uint256 balanceAfter = _tokenBalance(address(this));
        uint256 toAfter = _tokenBalance(to);
        if (
            balanceAfter > balanceBefore || balanceBefore - balanceAfter != amount
                || toAfter < toBefore || toAfter - toBefore != amount
        ) revert WrongPayment();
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
        _transferExact(CREATOR, amount);
        emit CreatorWithdrawal(CREATOR, amount);
        emit Claimed(QUOTE, CREATOR, amount);
    }

    function _protocolWithdraw() private returns (uint256 amount) {
        amount = protocolClaimable();
        if (amount == 0) return 0;
        address to = treasury();
        protocolWithdrawn += amount;
        _transferExact(to, amount);
        emit ProtocolWithdrawal(to, amount);
        emit Claimed(QUOTE, to, amount);
    }

    function _quoteDecimals(address quote) private view returns (uint8) {
        try IERC20Metadata(quote).decimals() returns (uint8 d) {
            return d;
        } catch {
            return 18;
        }
    }

    function _claimable(uint256 share, uint256 taken) private view returns (uint256) {
        if (share <= taken) return 0;
        uint256 due = share - taken;
        uint256 balance = _balance();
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
