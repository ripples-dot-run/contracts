// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { MerkleProof } from "@openzeppelin/contracts/utils/cryptography/MerkleProof.sol";
import { ReentrancyGuard } from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import { PoolId } from "v4-core/src/types/PoolId.sol";
import { ILaunchHook } from "./hook/interfaces/ILaunchHook.sol";

/// A launch's creator income, routed here for good and divided at a share fixed when the
/// distributor was made: `HOLDER_BPS` of everything this contract ever receives goes to funded
/// holder claims, the rest is owed to the creator's payee. `HolderDistributor` could only take all
/// of it; this is the same contract with the one addition a creator who wants to keep part of their
/// fee needs.
///
/// The division is over the lifetime total, not per sync. The hook's `claimFor` is permissionless
/// and pays this contract directly, and anyone can transfer to it, so money arrives three ways;
/// `creatorOwed` is the creator's share of all of it less what has been pushed, and the holders'
/// side can publish only against the remainder. A loss (an issuer's clawback) is shared the same
/// way over the lifetime, and periods already published stay whole: they are paid first.
///
/// The share is immutable. A buyer is being asked to hold partly because of what the creator
/// promised to share, and a promise that can be lowered afterwards is not one worth pricing in. The
/// payee is movable, by itself alone, the way the hook moves its own recipient: a creator can hand
/// their part to a wallet or to a contract of their own, and the holders' share is not reachable
/// that way. A payee that cannot take what it is owed (a contract that refuses ETH, an issuer's
/// hold) leaves its part on the ledger to be pushed later, and the holders' claims go on being
/// published and paid meanwhile.
///
/// Everything else is `HolderDistributor`, unchanged: the publisher computes allocations from
/// finalized logs, the contract enforces budgets and never their fairness, published claims never
/// expire, and there is no sweep, root replacement or recipient rotation. `SUBJECT` is who the
/// holders hold, the coin (zero) or the launch's linked collection. The leaf domain is the same
/// type hash with this contract's own address in it, so a claim against one distributor is a claim
/// against no other.
contract SharedHolderDistributor is ReentrancyGuard {
    using SafeERC20 for IERC20;

    struct Epoch {
        bytes32 root;
        uint64 startTime;
        uint64 endTime;
        uint256 quoteTotal;
        uint256 coinTotal;
        uint256 quoteClaimed;
        uint256 coinClaimed;
    }

    struct Claim {
        uint256 epochId;
        address account;
        uint256 quoteAmount;
        uint256 coinAmount;
        bytes32[] proof;
    }

    bytes32 public constant LEAF_TYPEHASH = keccak256(
        "HolderReward(uint256 chainId,address distributor,uint256 epochId,address account,uint256 quoteAmount,uint256 coinAmount)"
    );
    uint16 public constant BPS = 10_000;

    ILaunchHook public immutable HOOK;
    address public immutable TOKEN;
    /// The collection whose holders these claims are for, or zero for the token's own holders.
    address public immutable SUBJECT;
    address public immutable QUOTE;
    PoolId public immutable POOL_ID;
    address public immutable PUBLISHER;
    uint64 public immutable FINALITY_DELAY;
    uint64 public immutable CREATED_AT;
    /// The holders' share of everything received, in hundredths of a percent. 10,000 is the whole
    /// fee, which is what `HolderDistributor` always took.
    uint16 public immutable HOLDER_BPS;

    /// Where the creator's part goes. Movable only by itself, never by the publisher or anyone
    /// else, and never able to reach the holders' share.
    address public creatorPayee;
    /// Per asset, what has left this contract for the creator's payee and for holders. With the
    /// balance they add up to everything ever received, however it arrived.
    mapping(address asset => uint256 amount) public creatorPaid;
    mapping(address asset => uint256 amount) public holdersPaid;

    uint256 public reservedQuote;
    uint256 public reservedCoin;
    mapping(uint256 epochId => mapping(address account => bool)) public claimed;
    Epoch[] private _epochs;

    event Funded(address indexed asset, uint256 amount);
    event CreatorPaid(address indexed asset, address indexed payee, uint256 amount);
    event CreatorHandedOver(address indexed from, address indexed to);
    event EpochPublished(
        uint256 indexed epochId,
        bytes32 indexed root,
        uint64 startTime,
        uint64 endTime,
        uint256 quoteTotal,
        uint256 coinTotal
    );
    event Claimed(
        uint256 indexed epochId, address indexed account, uint256 quoteAmount, uint256 coinAmount
    );

    error InvalidConfiguration();
    error NotPublisher();
    error NotRouted();
    error NotCreator();
    error NothingOwed();
    error InvalidPayee();
    error InvalidEpoch();
    error NotFinalized();
    error InsufficientFunding();
    error InvalidAccount();
    error InvalidProof();
    error AlreadyClaimed();
    error EpochBudgetExceeded();
    error UnsupportedAsset();
    error TransferMismatch();
    error NativeTransferFailed();

    constructor(
        ILaunchHook hook,
        address token,
        address subject,
        address quote,
        PoolId poolId,
        address publisher,
        uint64 finalityDelay,
        uint16 holderBps,
        address creatorPayee_
    ) {
        if (
            address(hook).code.length == 0 || token.code.length == 0 || quote == token
                || (quote != address(0) && quote.code.length == 0) || publisher == address(0)
                || finalityDelay == 0
                || (subject != address(0) && (subject.code.length == 0 || subject == token))
                || holderBps == 0 || holderBps > BPS || creatorPayee_ == address(0)
        ) revert InvalidConfiguration();
        HOOK = hook;
        TOKEN = token;
        SUBJECT = subject;
        QUOTE = quote;
        POOL_ID = poolId;
        PUBLISHER = publisher;
        FINALITY_DELAY = finalityDelay;
        CREATED_AT = uint64(block.timestamp);
        HOLDER_BPS = holderBps;
        creatorPayee = creatorPayee_;
    }

    /// ETH is an asset here only on a market that settles in it; anywhere else it would be stranded.
    receive() external payable {
        if (QUOTE != address(0)) revert UnsupportedAsset();
    }

    function routed() public view returns (bool) {
        return HOOK.configOf(POOL_ID).creatorFeeRecipient == address(this);
    }

    function epochCount() external view returns (uint256) {
        return _epochs.length;
    }

    function getEpoch(uint256 epochId) external view returns (Epoch memory) {
        if (epochId >= _epochs.length) revert InvalidEpoch();
        return _epochs[epochId];
    }

    /// What the holders' side may still publish against: the balance less what published periods
    /// reserve and less what the creator is owed.
    function unallocatedQuote() public view returns (uint256) {
        return _unallocated(QUOTE, reservedQuote);
    }

    function unallocatedCoin() public view returns (uint256) {
        return _unallocated(TOKEN, reservedCoin);
    }

    /// Collect either asset independently when the issuer holds the other one.
    function syncAsset(address asset) external nonReentrant returns (uint256 amount) {
        if (asset != QUOTE && asset != TOKEN) revert UnsupportedAsset();
        return _sync(asset);
    }

    function sync() external nonReentrant returns (uint256 quoteAmount, uint256 coinAmount) {
        quoteAmount = _sync(QUOTE);
        coinAmount = _sync(TOKEN);
    }

    /// Pay the creator's payee what it is owed in `asset`, as far as the balance not reserved for
    /// published periods allows. Permissionless, and it pays nobody else; a payee that refuses
    /// leaves the amount owed and the holders' side alone.
    function pushCreator(address asset) external nonReentrant returns (uint256 amount) {
        if (asset != QUOTE && asset != TOKEN) revert UnsupportedAsset();
        uint256 reserved = asset == QUOTE ? reservedQuote : reservedCoin;
        uint256 balance = _balance(asset);
        uint256 available = balance > reserved ? balance - reserved : 0;
        amount = creatorOwed(asset);
        if (amount > available) amount = available;
        if (amount == 0) revert NothingOwed();
        creatorPaid[asset] += amount;
        address payee = creatorPayee;
        _pay(asset, payee, amount, reserved);
        emit CreatorPaid(asset, payee, amount);
    }

    /// Point the creator's part at another address: a wallet, or a contract of the creator's own.
    /// The same rule the hook uses for its recipient: only the address being paid may redirect it.
    function handOverCreator(address to) external {
        if (msg.sender != creatorPayee) revert NotCreator();
        if (to == address(0) || to == address(this)) revert InvalidPayee();
        address from = creatorPayee;
        creatorPayee = to;
        emit CreatorHandedOver(from, to);
    }

    /// Epochs cover [startTime, endTime). The age check does not prove consensus finality:
    /// the publisher must use finalized RPC blocks, whose heights differ from RH block.number.
    /// Totals must equal the sums of the leaves; rounding dust remains unallocated.
    function publishEpoch(
        bytes32 root,
        uint64 startTime,
        uint64 endTime,
        uint256 quoteTotal,
        uint256 coinTotal
    ) external nonReentrant {
        if (msg.sender != PUBLISHER) revert NotPublisher();
        if (!routed()) revert NotRouted();
        uint256 id = _epochs.length;
        if (
            startTime < CREATED_AT || endTime <= startTime
                || (id != 0 && startTime != _epochs[id - 1].endTime)
                || ((root == bytes32(0)) != (quoteTotal == 0 && coinTotal == 0))
        ) revert InvalidEpoch();
        if (endTime > block.timestamp || block.timestamp - endTime < FINALITY_DELAY) {
            revert NotFinalized();
        }
        if (quoteTotal > unallocatedQuote() || coinTotal > unallocatedCoin()) {
            revert InsufficientFunding();
        }
        reservedQuote += quoteTotal;
        reservedCoin += coinTotal;
        _epochs.push(Epoch(root, startTime, endTime, quoteTotal, coinTotal, 0, 0));
        emit EpochPublished(id, root, startTime, endTime, quoteTotal, coinTotal);
    }

    /// Double-hashed abi.encode leaf, followed by sorted-pair keccak256 Merkle nodes.
    /// Amounts are the two tokens' raw units, with no decimals or price conversion.
    function leafHash(uint256 epochId, address account, uint256 quoteAmount, uint256 coinAmount)
        public
        view
        returns (bytes32)
    {
        return keccak256(
            bytes.concat(
                keccak256(
                    abi.encode(
                        LEAF_TYPEHASH,
                        block.chainid,
                        address(this),
                        epochId,
                        account,
                        quoteAmount,
                        coinAmount
                    )
                )
            )
        );
    }

    function claim(
        uint256 epochId,
        address account,
        uint256 quoteAmount,
        uint256 coinAmount,
        bytes32[] calldata proof
    ) external nonReentrant {
        _claim(epochId, account, quoteAmount, coinAmount, proof);
    }

    /// Atomic across both assets and all requested epochs. A held transfer preserves every claim.
    function claimMany(Claim[] calldata claims) external nonReentrant {
        for (uint256 i; i < claims.length; ++i) {
            Claim calldata c = claims[i];
            _claim(c.epochId, c.account, c.quoteAmount, c.coinAmount, c.proof);
        }
    }

    function _claim(
        uint256 epochId,
        address account,
        uint256 quoteAmount,
        uint256 coinAmount,
        bytes32[] calldata proof
    ) private {
        if (account == address(0) || account == address(this)) {
            revert InvalidAccount();
        }
        if (epochId >= _epochs.length || (quoteAmount == 0 && coinAmount == 0)) {
            revert InvalidEpoch();
        }
        if (claimed[epochId][account]) revert AlreadyClaimed();
        Epoch storage epoch = _epochs[epochId];
        if (!MerkleProof.verifyCalldata(
                proof, epoch.root, leafHash(epochId, account, quoteAmount, coinAmount)
            )) revert InvalidProof();
        if (
            quoteAmount > epoch.quoteTotal - epoch.quoteClaimed
                || coinAmount > epoch.coinTotal - epoch.coinClaimed
        ) revert EpochBudgetExceeded();
        claimed[epochId][account] = true;
        epoch.quoteClaimed += quoteAmount;
        epoch.coinClaimed += coinAmount;
        reservedQuote -= quoteAmount;
        reservedCoin -= coinAmount;
        holdersPaid[QUOTE] += quoteAmount;
        holdersPaid[TOKEN] += coinAmount;
        _pay(QUOTE, account, quoteAmount, reservedQuote);
        _pay(TOKEN, account, coinAmount, reservedCoin);
        emit Claimed(epochId, account, quoteAmount, coinAmount);
    }

    /// Take what the hook owes this distributor in `asset`. The division is `creatorOwed`'s.
    function _sync(address asset) private returns (uint256 amount) {
        amount = HOOK.owed(asset, address(this));
        if (amount == 0) return 0;
        uint256 beforeBalance = _balance(asset);
        uint256 paid = HOOK.claimFor(asset, address(this));
        uint256 afterBalance = _balance(asset);
        if (
            paid != amount || afterBalance < beforeBalance || afterBalance - beforeBalance != amount
        ) {
            revert TransferMismatch();
        }
        emit Funded(asset, amount);
    }

    /// The creator's share of everything received in `asset`, less what has been pushed. Counted
    /// over the lifetime, so a payment the hook made on a stranger's `claimFor`, or a plain
    /// transfer, is divided like any other, and rounding goes to holders once rather than per sync.
    function creatorOwed(address asset) public view returns (uint256) {
        if (asset != QUOTE && asset != TOKEN) return 0;
        uint256 received = _balance(asset) + creatorPaid[asset] + holdersPaid[asset];
        uint256 entitled = (received * (BPS - HOLDER_BPS)) / BPS;
        uint256 paid = creatorPaid[asset];
        return entitled > paid ? entitled - paid : 0;
    }

    function _unallocated(address asset, uint256 reserved) private view returns (uint256) {
        uint256 balance = _balance(asset);
        uint256 held = reserved + creatorOwed(asset);
        return balance > held ? balance - held : 0;
    }

    function _balance(address asset) private view returns (uint256) {
        return asset == address(0) ? address(this).balance : IERC20(asset).balanceOf(address(this));
    }

    /// Pay `amount` of `asset` to `account`, and refuse to leave the contract holding less than
    /// published periods still reserve. Published periods come first; the creator's part is
    /// recomputed from what remains.
    function _pay(address asset, address account, uint256 amount, uint256 reserved) private {
        if (amount == 0) return;
        uint256 beforeBalance = _balance(asset);
        if (asset == address(0)) {
            (bool ok,) = account.call{ value: amount }("");
            if (!ok) revert NativeTransferFailed();
        } else {
            IERC20 token = IERC20(asset);
            uint256 beforeRecipient = token.balanceOf(account);
            token.safeTransfer(account, amount);
            uint256 afterRecipient = token.balanceOf(account);
            if (afterRecipient < beforeRecipient || afterRecipient - beforeRecipient != amount) {
                revert TransferMismatch();
            }
        }
        uint256 afterBalance = _balance(asset);
        if (afterBalance > beforeBalance || beforeBalance - afterBalance != amount) {
            revert TransferMismatch();
        }
        if (afterBalance < reserved) revert InsufficientFunding();
    }
}
