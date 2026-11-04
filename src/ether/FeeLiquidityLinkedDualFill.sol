// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import { ReentrancyGuard } from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import { PoolId } from "v4-core/src/types/PoolId.sol";
import { CollectionParams } from "../Collection721.sol";
import { DevBuyParams, LinkedParams } from "../TokenLaunchFactory.sol";
import { ILaunchHook } from "../hook/interfaces/ILaunchHook.sol";
import { IFeeLiquidityLinkedDualFill } from "../interfaces/IFeeLiquidityLinkedDualFill.sol";
import { IPullEscrow } from "../interfaces/IPullEscrow.sol";
import { EtherCollection } from "./EtherCollection.sol";
import { FeeLaunchParams, FeeLiquidityLaunchFactory } from "./FeeLiquidityLaunchFactory.sol";
import { FeeLiquidityLocker } from "./FeeLiquidityLocker.sol";

/// @title FeeLiquidityLinkedDualFill
/// @notice Mirrors `EtherLinkedDualFill` for `FeeLiquidityLaunchFactory`, with `FeeLaunchParams` in
///         place of `LaunchParams`, so `PARAMS_HASH` also commits to the launch's `creatorFeeBps`.
///
///         The Robinhood Chain side of a combined Dual Fill on the ether generation: a pooled
///         opening buy in the chain's own ETH, spent whole as the first trade of a linked launch
///         that settles in ETH and whose collection, priced in ETH, is created and frozen in the
///         same transaction.
///
/// **The escrow is `EtherDualFill`'s, rule for rule.** Deposits, withdrawals, the public window
/// with its share ceiling and withdrawal freeze, pro rata claims, cancel, abort, refunds and the
/// bond behave exactly as they do on a token side, so one decoder and one set of words read
/// both. What differs is what `open` creates and the income that follows from it.
///
/// **The collection is fixed before anyone pays in.** Its artwork, price, size, royalty and
/// coupling are part of `PARAMS_HASH`, and `open` freezes the metadata in the transaction that
/// creates it. Minting starts at open and has no end, and nothing about the collection moves
/// afterwards.
///
/// **This contract is the creator of record of the launch and of its collection.** The hook
/// credits it the creator's share of every trade until `handOverFees`, the locker credits it for
/// good, and the collection pays it the creator's share of every mint and names it the royalty
/// receiver for good. All of that is ETH and `claimFees` forwards it to `CREATOR`; `forward`
/// sends on a royalty a marketplace paid in some ERC-20.
contract FeeLiquidityLinkedDualFill is IFeeLiquidityLinkedDualFill, ReentrancyGuard {
    using SafeERC20 for IERC20;

    uint64 public constant OPEN_GRACE = 15 minutes;
    uint256 public constant MAX_WALLET_SHARE_BPS = 2_500;
    uint64 public constant WITHDRAW_FREEZE = 5 minutes;
    uint256 internal constant MAX_PAGE = 500;
    /// Enough for a wallet contract's `receive`, little enough that a creator cannot spend the
    /// open's gas.
    uint256 internal constant RETURN_GAS = 100_000;
    /// The chain's own coin: what this side escrows, what its market settles in and what its
    /// collection mints in.
    address public constant QUOTE = address(0);
    /// The launch fee is paid in ETH too, out of the bond.
    address public constant FEE_TOKEN = address(0);
    /// Deposits arrive as ETH and nothing is wrapped; see `EtherDualFill`.
    bool public constant NATIVE_WRAP = true;

    address public immutable FACTORY;
    address public immutable LAUNCH_FACTORY;
    address public immutable KEEPER;
    address public immutable CREATOR;
    bytes32 public immutable DUAL_FILL_KEY;
    uint256 public immutable TARGET;
    uint64 public immutable DEADLINE;
    uint64 public immutable PUBLIC_UNTIL;
    bool public immutable OPEN_ALONE;
    uint256 public immutable FEE_BUDGET;
    bytes32 public immutable PARAMS_HASH;

    /// Only `Filling`, `Opened` and `Cancelled` are ever written, as in `DualFill`.
    Status private _stored;
    /// Set for the length of the opening call, while the launch factory may send back the part
    /// of the buy the market could not take.
    bool private _opening;
    uint64 public openedAt;
    address public token;
    bool public feesHandedOver;
    bool public feeBudgetSettled;
    address public locker;
    bytes32 public poolId;
    address private _hook;
    address public collection;
    address public vesting;

    uint256 public totalDeposited;
    uint256 public contributorCount;
    uint256 public tokensForFill;
    uint256 public quoteBack;
    uint256 public claimedDeposits;
    uint256 public claimedTokens;
    uint256 public claimedQuote;

    mapping(address account => uint256) public depositOf;
    mapping(address account => bool) private _hasDeposited;
    address[] private _depositors;

    /// This side takes ETH and nothing else.
    error NativeOnly();

    /// The bond is the deployment's value, so the fill holds it from its first block.
    constructor(Init memory init) payable {
        if (init.quote != address(0) || init.feeToken != address(0) || msg.value != init.feeBudget)
        {
            revert WrongPayment();
        }
        FACTORY = msg.sender;
        LAUNCH_FACTORY = init.launchFactory;
        KEEPER = init.keeper;
        CREATOR = init.creator;
        DUAL_FILL_KEY = init.dualFillKey;
        TARGET = init.target;
        DEADLINE = init.deadline;
        PUBLIC_UNTIL = init.publicUntil;
        OPEN_ALONE = init.openAlone;
        FEE_BUDGET = init.feeBudget;
        PARAMS_HASH = init.paramsHash;
    }

    /// ETH arrives here as the bond, through `depositEth`, and once the side is opening or has
    /// opened: the buy's unspent part back from the launch factory, the creator's credits from
    /// the hook, the locker and the collection, and a marketplace's royalty. A plain send before
    /// that would be a deposit nobody booked, and is refused.
    receive() external payable {
        if (!_opening && _stored != Status.Opened) revert NativeUnsupported();
    }

    /// `DualFill`'s ERC-20 deposit, kept so the two fills answer the same interface; here it is
    /// always refused, because there is no asset to pull.
    function deposit(uint256) external pure returns (uint256) {
        revert NativeOnly();
    }

    /// Booked before the change goes back, so the only external call happens once the deposit is
    /// already on the ledger. A contract that re-enters from the change refund meets the guard.
    function depositEth() external payable nonReentrant returns (uint256 accepted) {
        accepted = _accepted(msg.sender, msg.value);
        _book(msg.sender, accepted, true);
        uint256 change = msg.value - accepted;
        if (change != 0) _pay(msg.sender, change);
    }

    function withdraw(uint256 amount) external nonReentrant {
        if (status() != Status.Filling) revert NotFilling();
        if (block.timestamp >= DEADLINE) revert DeadlinePassed();
        if (block.timestamp >= PUBLIC_UNTIL - WITHDRAW_FREEZE && block.timestamp < PUBLIC_UNTIL) {
            revert WithdrawalsFrozen();
        }
        if (amount == 0) revert ZeroAmount();
        uint256 held = depositOf[msg.sender];
        if (amount > held) revert NothingDeposited();

        depositOf[msg.sender] = held - amount;
        uint256 total = totalDeposited - amount;
        totalDeposited = total;
        if (held == amount) contributorCount--;
        emit Withdrawn(msg.sender, amount, total);
        _pay(msg.sender, amount);
    }

    function cancel() external nonReentrant {
        if (msg.sender != CREATOR) revert NotCreator();
        if (status() != Status.Filling) revert NotFilling();
        if (block.timestamp >= DEADLINE) revert DeadlinePassed();
        _stored = Status.Cancelled;
        emit Cancelled();
    }

    /// The keeper's way to hand a side that can no longer open back to the people in it. The
    /// factory refuses open-alone for a combined Dual Fill, so every fill it makes can be
    /// aborted; the check stays so this contract says the same thing on its own.
    function abort() external nonReentrant {
        if (msg.sender != KEEPER) revert NotKeeper();
        if (OPEN_ALONE) revert OpenAloneFill();
        Status current = status();
        if (current != Status.Filling && current != Status.Full) revert NotFilling();
        _stored = Status.Cancelled;
        emit Aborted(msg.sender);
    }

    /// Create the linked launch with the whole target as its opening buy, the fee and the buy
    /// carried as the call's value, then freeze the collection it created. The opening buy runs
    /// through the launch's own locker, which the hook exempts from the opening tax, so the fill
    /// pays the trade fee and nothing else.
    function open(
        FeeLaunchParams calldata tp,
        CollectionParams calldata np,
        LinkedParams calldata lp
    )
        external
        nonReentrant
        returns (address token_, address locker_, address collection_, address vesting_)
    {
        return _open(tp, np, lp, bytes32(0));
    }

    /// `open(tp, np, lp)` with the token at the address `salt` was mined for, against the supply
    /// the collection's slice adds. The launch factory binds a salt to its caller, which is this
    /// fill. Only a factory that takes a salt answers it; a zero salt is the call without one.
    function open(
        FeeLaunchParams calldata tp,
        CollectionParams calldata np,
        LinkedParams calldata lp,
        bytes32 salt
    )
        external
        nonReentrant
        returns (address token_, address locker_, address collection_, address vesting_)
    {
        return _open(tp, np, lp, salt);
    }

    function _open(
        FeeLaunchParams calldata tp,
        CollectionParams calldata np,
        LinkedParams calldata lp,
        bytes32 salt
    ) private returns (address token_, address locker_, address collection_, address vesting_) {
        if (status() != Status.Full) revert NotFull();
        if (block.timestamp >= uint256(DEADLINE) + OPEN_GRACE) revert OpenWindowClosed();
        if (msg.sender != KEEPER && !(OPEN_ALONE && block.timestamp >= DEADLINE)) {
            revert NotKeeper();
        }
        if (keccak256(abi.encode(tp, np, lp)) != PARAMS_HASH) revert ParamsMismatch();
        uint256 fee = FeeLiquidityLaunchFactory(payable(LAUNCH_FACTORY)).launchFee();
        if (fee > FEE_BUDGET) revert FeeAboveBudget();

        uint256 before = address(this).balance;
        (token_, locker_, collection_, vesting_) = _launch(tp, np, lp, fee, salt);
        _settleOpening(token_, locker_, fee, before);
        collection = collection_;
        vesting = vesting_;
        EtherCollection(payable(collection_)).freezeMetadata();
        emit CollectionOpened(collection_, vesting_);
        _returnUnspent(FEE_BUDGET - fee);
    }

    function claim() external nonReentrant returns (uint256 tokens, uint256 quote) {
        return _claim(msg.sender);
    }

    function claimFor(address account)
        external
        nonReentrant
        returns (uint256 tokens, uint256 quote)
    {
        return _claim(account);
    }

    function refundFor(address account) external nonReentrant returns (uint256 amount) {
        if (!refundable()) revert NotRefundable();
        amount = depositOf[account];
        if (amount == 0) revert NothingDeposited();
        depositOf[account] = 0;
        totalDeposited -= amount;
        contributorCount--;
        emit Refunded(account, amount);
        _pay(account, amount);
    }

    /// The bond comes back the moment the side is refundable, not after the last contributor has
    /// taken theirs: it was only ever there to pay a launch that is no longer going to happen.
    function returnFeeBudget() external nonReentrant returns (uint256 amount) {
        if (!refundable()) revert NotRefundable();
        if (feeBudgetSettled) revert AlreadySettled();
        feeBudgetSettled = true;
        amount = FEE_BUDGET;
        emit FeeBudgetReturned(amount);
        _pay(CREATOR, amount);
    }

    /// Everything this fill holds beyond what contributors can still claim is the creator's.
    /// Three escrows credit it: the hook and the locker as `EtherDualFill`'s do, and the
    /// collection with the creator's share of every mint; a marketplace's ETH royalty lands here
    /// too. Measured off the balance rather than off what this call claimed, because `claimFor`
    /// on each of them is permissionless.
    function claimFees() external nonReentrant returns (uint256 quote, uint256 tokenAmount) {
        if (_stored != Status.Opened) revert NotOpened();
        address launched = token;
        address lpLocker = locker;
        _claimOwed(_hook, QUOTE);
        _claimOwed(_hook, launched);
        _claimOwed(lpLocker, QUOTE);
        _claimOwed(lpLocker, launched);
        _claimOwed(collection, QUOTE);

        quote = _surplus(QUOTE, quoteBack - claimedQuote);
        tokenAmount = _surplus(launched, tokensForFill - claimedTokens);
        if (tokenAmount != 0) IERC20(launched).safeTransfer(CREATOR, tokenAmount);
        if (quote != 0) _pay(CREATOR, quote);
        emit CreatorFeesForwarded(quote, tokenAmount);
    }

    /// A marketplace can pay the collection's royalty in any ERC-20, and nothing else here would
    /// ever move it. The launched token is refused because contributors' claims are paid in it,
    /// and `claimFees` already forwards what sits above those claims; ETH has no address to name.
    function forward(address asset) external nonReentrant returns (uint256 amount) {
        if (_stored != Status.Opened) revert NotOpened();
        if (asset == address(0) || asset == token) revert NotForwardable();
        amount = IERC20(asset).balanceOf(address(this));
        if (amount != 0) IERC20(asset).safeTransfer(CREATOR, amount);
        emit AssetForwarded(asset, amount);
    }

    /// Points the hook's creator share at the creator. Not inside `open`: the hook exempts a new
    /// recipient from the opening tax, and the creator is not owed that exemption.
    function handOverFees() external nonReentrant {
        if (_stored != Status.Opened) revert NotOpened();
        if (feesHandedOver) revert AlreadyHandedOver();
        uint256 window = FeeLiquidityLaunchFactory(payable(LAUNCH_FACTORY)).SNIPE_WINDOW();
        if (block.timestamp < openedAt + window) revert SnipeWindowOpen();
        feesHandedOver = true;
        ILaunchHook(_hook).setCreatorFeeRecipient(PoolId.wrap(poolId), CREATOR);
        emit FeesHandedOver(CREATOR);
    }

    function status() public view returns (Status) {
        Status stored = _stored;
        if (stored != Status.Filling) return stored;
        if (totalDeposited >= TARGET && block.timestamp >= PUBLIC_UNTIL) return Status.Full;
        return Status.Filling;
    }

    function refundable() public view returns (bool) {
        Status current = status();
        if (current == Status.Cancelled) return true;
        if (current == Status.Filling) return block.timestamp >= DEADLINE;
        if (current == Status.Full) return block.timestamp >= uint256(DEADLINE) + OPEN_GRACE;
        return false;
    }

    function remaining() external view returns (uint256) {
        uint256 total = totalDeposited;
        return status() == Status.Filling && total < TARGET ? TARGET - total : 0;
    }

    function claimable(address account) external view returns (uint256 tokens, uint256 quote) {
        uint256 amount = depositOf[account];
        if (_stored != Status.Opened || amount == 0) return (0, 0);
        return _shares(amount);
    }

    function depositorCount() external view returns (uint256) {
        return _depositors.length;
    }

    /// Every account that ever deposited, in first-deposit order, including those now at zero.
    function depositors(uint256 offset, uint256 limit)
        external
        view
        returns (address[] memory page)
    {
        uint256 total = _depositors.length;
        if (offset >= total) return new address[](0);
        if (limit > MAX_PAGE) limit = MAX_PAGE;
        uint256 end = limit > total - offset ? total : offset + limit;
        page = new address[](end - offset);
        for (uint256 i = offset; i < end; i++) {
            page[i - offset] = _depositors[i];
        }
    }

    function terms() external view returns (Terms memory) {
        return Terms({
            creator: CREATOR,
            dualFillKey: DUAL_FILL_KEY,
            target: TARGET,
            deadline: DEADLINE,
            publicUntil: PUBLIC_UNTIL,
            openAlone: OPEN_ALONE,
            feeBudget: FEE_BUDGET,
            paramsHash: PARAMS_HASH,
            keeper: KEEPER,
            quote: QUOTE,
            feeToken: FEE_TOKEN,
            nativeWrap: NATIVE_WRAP,
            launchFactory: LAUNCH_FACTORY
        });
    }

    function snapshot() external view returns (Snapshot memory s) {
        s.status = status();
        s.totalDeposited = totalDeposited;
        s.contributorCount = contributorCount;
        s.depositorCount = _depositors.length;
        s.openedAt = openedAt;
        s.token = token;
        s.locker = locker;
        s.poolId = poolId;
        s.tokensForFill = tokensForFill;
        s.quoteBack = quoteBack;
        s.claimedDeposits = claimedDeposits;
        s.refundable = refundable();
        s.feesHandedOver = feesHandedOver;
        s.feeBudgetSettled = feeBudgetSettled;
    }

    /// What a deposit of `amount` from `account` would be credited with. In the window it is capped
    /// at the account's remaining share of the target; past `PUBLIC_UNTIL` at what the side still
    /// needs, so the window is the only time a side can go above its target.
    function _accepted(address account, uint256 amount) private view returns (uint256 accepted) {
        if (status() != Status.Filling) revert NotFilling();
        if (block.timestamp >= DEADLINE) revert DeadlinePassed();
        if (amount == 0) revert ZeroAmount();
        uint256 room;
        if (block.timestamp < PUBLIC_UNTIL) {
            uint256 ceiling = TARGET * MAX_WALLET_SHARE_BPS / 10_000;
            uint256 held = depositOf[account];
            if (held >= ceiling) revert WalletLimitReached();
            room = ceiling - held;
        } else {
            room = TARGET - totalDeposited;
        }
        accepted = amount > room ? room : amount;
        if (accepted == 0) revert ZeroAmount();
    }

    function _book(address account, uint256 amount, bool native) private {
        if (!_hasDeposited[account]) {
            _hasDeposited[account] = true;
            _depositors.push(account);
        }
        uint256 held = depositOf[account];
        if (held == 0) contributorCount++;
        depositOf[account] = held + amount;

        uint256 before = totalDeposited;
        uint256 total = before + amount;
        totalDeposited = total;
        emit Deposited(account, amount, total, native);
        if (before < TARGET && total >= TARGET) emit Filled(total);
    }

    /// The fee and the opening buy go as the call's value; the factory forwards the buy to the
    /// launch's locker and returns whatever the market could not take.
    function _launch(
        FeeLaunchParams calldata tp,
        CollectionParams calldata np,
        LinkedParams calldata lp,
        uint256 fee,
        bytes32 salt
    ) private returns (address token_, address locker_, address collection_, address vesting_) {
        _opening = true;
        DevBuyParams memory buy =
            DevBuyParams({ initialBuy: TARGET, minTokensOut: 1, snipeExempt: new address[](0) });
        FeeLiquidityLaunchFactory factory = FeeLiquidityLaunchFactory(payable(LAUNCH_FACTORY));
        (token_, locker_, collection_, vesting_) = salt == bytes32(0)
            ? factory.createLinkedLaunch{ value: fee + TARGET }(tp, np, lp, buy)
            : factory.createLinkedLaunch{ value: fee + TARGET }(tp, np, lp, buy, salt);
        _opening = false;
        if (FeeLiquidityLocker(payable(locker_)).QUOTE() != QUOTE) revert QuoteMismatch();
    }

    /// `EtherDualFill._settleOpening`: only the token side of the opening credit is claimed, so
    /// an ETH credit another launch's creator pointed here reaches the creator through
    /// `claimFees` instead of passing for ETH the buy did not spend.
    function _settleOpening(address token_, address locker_, uint256 fee, uint256 before) private {
        bytes32 id = FeeLiquidityLocker(payable(locker_)).poolId();
        address hook = FeeLiquidityLocker(payable(locker_)).HOOK();
        poolId = id;
        _hook = hook;
        _claimOwed(hook, token_);

        uint256 tokens = IERC20(token_).balanceOf(address(this));
        uint256 spent = before - address(this).balance;
        uint256 back = totalDeposited + fee - spent;
        tokensForFill = tokens;
        quoteBack = back;

        _stored = Status.Opened;
        openedAt = uint64(block.timestamp);
        token = token_;
        locker = locker_;
        feeBudgetSettled = true;

        emit Opened(token_, locker_, id, msg.sender, fee, tokens, back);
    }

    function _claim(address account) private returns (uint256 tokens, uint256 quote) {
        if (_stored != Status.Opened) revert NotOpened();
        uint256 amount = depositOf[account];
        if (amount == 0) revert NothingDeposited();
        depositOf[account] = 0;
        (tokens, quote) = _shares(amount);
        claimedDeposits += amount;
        claimedTokens += tokens;
        claimedQuote += quote;
        emit Claimed(account, tokens, quote);
        if (tokens != 0) IERC20(token).safeTransfer(account, tokens);
        if (quote != 0) _pay(account, quote);
    }

    /// Pro rata, with the last claim taking whatever the floors left behind, so the pool always
    /// ends at exactly zero.
    function _shares(uint256 amount) private view returns (uint256 tokens, uint256 quote) {
        uint256 total = totalDeposited;
        if (claimedDeposits + amount == total) {
            return (tokensForFill - claimedTokens, quoteBack - claimedQuote);
        }
        return (Math.mulDiv(tokensForFill, amount, total), Math.mulDiv(quoteBack, amount, total));
    }

    function _claimOwed(address escrow, address asset) private {
        if (IPullEscrow(escrow).owed(asset, address(this)) != 0) IPullEscrow(escrow).claim(asset);
    }

    /// Clamped at zero, so a balance somebody has taken from cannot panic the call that forwards
    /// fees; contributors' outstanding claims still come first.
    function _surplus(address asset, uint256 outstanding) private view returns (uint256) {
        uint256 balance =
            asset == address(0) ? address(this).balance : IERC20(asset).balanceOf(address(this));
        return balance > outstanding ? balance - outstanding : 0;
    }

    /// What the fee left of the bond goes back to the creator as the open's last step. A creator
    /// that cannot take ETH must not be able to stop its contributors' launch, so the send has a
    /// bounded budget and a refusal leaves the amount here, part of the surplus `claimFees`
    /// forwards. The event says what was actually sent.
    function _returnUnspent(uint256 amount) private {
        uint256 sent;
        if (amount != 0) {
            (bool ok,) = CREATOR.call{ value: amount, gas: RETURN_GAS }("");
            if (ok) sent = amount;
        }
        emit FeeBudgetReturned(sent);
    }

    function _pay(address to, uint256 amount) private {
        (bool ok,) = to.call{ value: amount }("");
        if (!ok) revert TransferFailed();
    }
}
