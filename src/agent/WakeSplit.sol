// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { IERC721 } from "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import {
    ReentrancyGuardTransient
} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import { IPullEscrow } from "../interfaces/IPullEscrow.sol";

/// One piece of a split: an NFT, its id, and how many parts of the split's income it is owed.
struct Piece {
    address nft;
    uint256 tokenId;
    uint32 weight;
}

/// A launch's creator income, shared by a fixed set of pieces, each piece's part paid to whoever
/// holds that piece at the moment it is paid out. A creator points the launch's creator recipient
/// here (`QuoteFeeHook.setCreatorFeeRecipient`), and from then on every piece is owed its weight's
/// part of whatever the split receives: sell a piece and the next release of its part pays the
/// buyer, and no other piece's part moves.
///
/// Pointing a launch here is for good, as it is for `AgentPayee`. The hook lets only the current
/// recipient move its income and this contract never asks, so no holder can detach the income
/// from the pieces before selling one, and nobody can change which pieces share it or in what
/// parts. That is the promise a buyer of any one piece is paying for.
///
/// Nothing here can be configured. The pieces and their weights are the clone's immutable
/// arguments, written into its bytecode by `WakeSplitFactory` when it is created, so there is no
/// initializer and no owner, and the only storage is what has been paid out. Created this way,
/// a split of 256 pieces costs about a third of what writing them to storage would (4.4 million
/// gas against 13.3 million, measured 2026-10-06), and a release reads its piece from code rather
/// than from three cold storage slots. The reentrancy guard is transient for the same reason it
/// is in the payee: a storage guard's slot starts at zero in a clone, and every split's first
/// release would pay to write it.
///
/// The accounting is the payment splitter's, per currency, with each piece's payee read at the
/// moment it is paid. What the split has received in a currency is its balance plus all it has
/// released; a piece is due that total times its weight over the weights' total, less what has
/// been released for it. A release pays one piece and leaves every other piece's due as it was,
/// so pieces are paid in any order, at any time, by anyone, and only ever to their holders.
/// Rounding is down, so less than one unit per piece stays here, and later income pays it out
/// as soon as it makes a part whole.
///
/// The ledger is kept per currency key, and the caller names the key. Where one balance answers
/// to two keys (a chain whose own coin is also an ERC-20, as Arc's USDC is, or a token with two
/// addresses) a holder could be paid its part under each, so a split belongs on chains where the
/// coin and its wrapped token are apart: Robinhood Chain and Base, the chains its deploy script
/// takes. A token with two addresses that reaches a split anyway is paid out first come, first
/// served.
///
/// A holder that cannot take the payment (a contract that refuses ETH, an address an issuer has
/// blocked) reverts its own `release`, and the piece's due stays here until the piece is with an
/// address that can. `releaseMany` skips that piece instead, with `ReleaseFailed`, and pays the
/// rest. A burned piece has no holder, and its part stays here: the parts are fixed, so nobody
/// else's grows.
contract WakeSplit is ReentrancyGuardTransient {
    using SafeERC20 for IERC20;

    /// The gas a holder's ETH payment runs on inside `releaseMany`: enough for a wallet, a Safe
    /// or a payee to take it, and little enough that a holder burning all it is given still
    /// leaves the batch the gas to pay everyone after it. `release` gives a holder all there is.
    uint256 public constant BATCH_HOLDER_GAS = 100_000;

    /// The gas an NFT's `ownerOf` runs on inside `releaseMany`: room for a proxy, or for a
    /// collection that walks back through a batch mint to find a holder, and a ceiling on what a
    /// collection that burns everything it is given takes from the batch. `release` gives it all
    /// there is.
    uint256 public constant BATCH_OWNER_OF_GAS = 300_000;

    /// The clone's code is the 45-byte proxy, the weights' total in 8 bytes, then 56 bytes per
    /// piece: the NFT in 20, its id in 32, its weight in 4.
    uint256 private constant TOTAL_AT = 45;
    uint256 private constant FIRST_PIECE_AT = 53;
    uint256 private constant PIECE_BYTES = 56;

    /// What has been paid out in each currency, `address(0)` for the chain's own coin, in all and
    /// for each piece by its index.
    mapping(address currency => uint256 amount) public totalReleased;
    mapping(address currency => mapping(uint256 index => uint256 amount)) public releasedTo;

    event Released(
        address indexed currency, uint256 indexed index, address indexed to, uint256 amount
    );
    /// A piece `releaseMany` could not pay: nobody holds it, the split holds it, or its holder
    /// refused the payment. `to` is the holder it read, zero when there was none, and `amount`
    /// stays due to the piece.
    event ReleaseFailed(
        address indexed currency, uint256 indexed index, address indexed to, uint256 amount
    );

    error UnknownPiece(uint256 index);
    /// The piece has no holder this contract can pay: it was burned, or it is held by this split.
    error NoHolder();
    error NativeTransferFailed();

    /// The hook pays a launch on the ether generation in the chain's own coin.
    receive() external payable { }

    function pieceCount() public view returns (uint256) {
        return (address(this).code.length - FIRST_PIECE_AT) / PIECE_BYTES;
    }

    /// The sum of every piece's weight, which a piece's weight is a part of.
    function totalWeight() public view returns (uint256 total) {
        assembly ("memory-safe") {
            extcodecopy(address(), 0x00, TOTAL_AT, 8)
            total := shr(192, mload(0x00))
        }
    }

    function piece(uint256 index) external view returns (Piece memory) {
        (address nft, uint256 tokenId, uint256 weight) = _piece(index);
        return Piece(nft, tokenId, uint32(weight));
    }

    /// Every piece in index order, which is ascending by NFT and then by id. What this returns,
    /// ABI-encoded, hashes to the `piecesHash` the factory logged when it created the split.
    function pieces() external view returns (Piece[] memory list) {
        uint256 count = pieceCount();
        list = new Piece[](count);
        for (uint256 i; i < count; ++i) {
            (address nft, uint256 tokenId, uint256 weight) = _read(i);
            list[i] = Piece(nft, tokenId, uint32(weight));
        }
    }

    /// Whoever holds piece `index` now. Never cached: a sale moves the piece's next release with
    /// it.
    function holderOf(uint256 index) external view returns (address) {
        (address nft, uint256 tokenId,) = _piece(index);
        return IERC721(nft).ownerOf(tokenId);
    }

    /// @notice What a release of piece `index` would pay now in `currency`. What a hook still owes
    ///         the split is not in it until a release claims it.
    function due(address currency, uint256 index) external view returns (uint256) {
        (,, uint256 weight) = _piece(index);
        uint256 balance = _balance(currency);
        return _due(currency, index, weight, balance + totalReleased[currency], balance);
    }

    /// @notice Take what `hook` owes this split in `currency`, when `hook` is set, then pay piece
    ///         `index` its due to whoever holds the piece. `address(0)` is the chain's own coin.
    ///         Returns what was paid, zero when the piece was due nothing.
    function release(address hook, address currency, uint256 index)
        external
        nonReentrant
        returns (uint256 paid)
    {
        (address nft, uint256 tokenId, uint256 weight) = _piece(index);
        _claim(hook, currency);
        uint256 balance = _balance(currency);
        paid = _due(currency, index, weight, balance + totalReleased[currency], balance);
        if (paid == 0) return 0;
        // Read after the claim, so the address paid is the one holding the piece when the money
        // moves.
        address to = IERC721(nft).ownerOf(tokenId);
        if (to == address(0) || to == address(this)) revert NoHolder();
        _record(currency, index, paid);
        if (currency == address(0)) {
            if (!_sendNative(to, paid, gasleft())) revert NativeTransferFailed();
        } else {
            IERC20(currency).safeTransfer(to, paid);
        }
        emit Released(currency, index, to, paid);
    }

    /// @notice `release` for each of `indexes`, with one claim from `hook` first. A piece this
    ///         cannot pay is skipped with `ReleaseFailed` and keeps its due, so one holder that
    ///         cannot take a payment holds up nobody else. Returns the total paid.
    /// @dev Any subset in any order. A piece named twice is paid once, since the second finds
    ///      nothing due. A first payment to a new account costs about 64,000 gas, so the largest
    ///      splits are best released in parts. An ERC-20 that calls its recipient on transfer
    ///      hands that recipient the batch's gas; the coins these markets pay in do not.
    function releaseMany(address hook, address currency, uint256[] calldata indexes)
        external
        nonReentrant
        returns (uint256 paid)
    {
        uint256 count = pieceCount();
        _claim(hook, currency);
        uint256 balance = _balance(currency);
        // Each payment takes from the balance exactly what it adds to what has been released, so
        // what the split has received is the same for every piece in the batch.
        uint256 received = balance + totalReleased[currency];
        for (uint256 i; i < indexes.length; ++i) {
            uint256 index = indexes[i];
            if (index >= count) revert UnknownPiece(index);
            (address nft, uint256 tokenId, uint256 weight) = _read(index);
            uint256 amount = _due(currency, index, weight, received, balance);
            if (amount == 0) continue;
            address to = _holderOrNobody(nft, tokenId);
            if (to == address(0) || to == address(this) || !_tryPay(currency, index, to, amount)) {
                emit ReleaseFailed(currency, index, to, amount);
                continue;
            }
            balance -= amount;
            paid += amount;
            emit Released(currency, index, to, amount);
        }
    }

    /// The hook's claim reverts at zero, and a release that finds nothing new on the ledger still
    /// pays out what was sent here directly.
    function _claim(address hook, address currency) private {
        if (hook != address(0) && IPullEscrow(hook).owed(currency, address(this)) != 0) {
            IPullEscrow(hook).claimFor(currency, address(this));
        }
    }

    /// A piece's part of `received`, less what it has been paid, and never more than `balance`.
    /// The cap only binds for a token that can take from the split's balance on its own, where
    /// the parts would otherwise promise more than is here.
    function _due(
        address currency,
        uint256 index,
        uint256 weight,
        uint256 received,
        uint256 balance
    ) private view returns (uint256) {
        uint256 share = Math.mulDiv(received, weight, totalWeight());
        uint256 released = releasedTo[currency][index];
        if (share <= released) return 0;
        return Math.min(share - released, balance);
    }

    function _record(address currency, uint256 index, uint256 amount) private {
        releasedTo[currency][index] += amount;
        totalReleased[currency] += amount;
    }

    /// Record the payment, then make it, and take the record back if the holder refuses it.
    function _tryPay(address currency, uint256 index, address to, uint256 amount)
        private
        returns (bool ok)
    {
        _record(currency, index, amount);
        ok = currency == address(0)
            ? _sendNative(to, amount, BATCH_HOLDER_GAS)
            : IERC20(currency).trySafeTransfer(to, amount);
        if (!ok) {
            releasedTo[currency][index] -= amount;
            totalReleased[currency] -= amount;
        }
    }

    /// ETH with at most `gasLimit` to run on and nothing copied back, so a holder that answers
    /// with a flood of return data cannot charge the payer for reading it.
    function _sendNative(address to, uint256 amount, uint256 gasLimit) private returns (bool ok) {
        assembly ("memory-safe") {
            ok := call(gasLimit, to, amount, 0, 0, 0, 0)
        }
    }

    /// `ownerOf` as a batch reads it. An NFT that reverts, runs past `BATCH_OWNER_OF_GAS`, or
    /// answers with anything but one address reads as nobody, so its piece is skipped and the
    /// batch goes on.
    function _holderOrNobody(address nft, uint256 tokenId) private view returns (address holder) {
        assembly ("memory-safe") {
            mstore(0x00, 0x6352211e) // ownerOf(uint256)
            mstore(0x20, tokenId)
            // Its own statement: Yul evaluates arguments right to left, and `returndatasize` has
            // to be read after the call it measures.
            let ok := staticcall(BATCH_OWNER_OF_GAS, nft, 0x1c, 0x24, 0x00, 0x20)
            if and(ok, gt(returndatasize(), 0x1f)) {
                let word := mload(0x00)
                if iszero(shr(160, word)) { holder := word }
            }
        }
    }

    function _balance(address currency) private view returns (uint256) {
        return
            currency == address(0)
                ? address(this).balance
                : IERC20(currency).balanceOf(address(this));
    }

    function _piece(uint256 index)
        private
        view
        returns (address nft, uint256 tokenId, uint256 weight)
    {
        if (index >= pieceCount()) revert UnknownPiece(index);
        return _read(index);
    }

    /// One piece, copied out of the clone's code. The caller has checked `index`.
    function _read(uint256 index)
        private
        view
        returns (address nft, uint256 tokenId, uint256 weight)
    {
        assembly ("memory-safe") {
            let ptr := mload(0x40)
            extcodecopy(address(), ptr, add(FIRST_PIECE_AT, mul(index, PIECE_BYTES)), PIECE_BYTES)
            nft := shr(96, mload(ptr))
            tokenId := mload(add(ptr, 20))
            weight := shr(224, mload(add(ptr, 52)))
        }
    }
}
