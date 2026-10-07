// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import { Clones } from "@openzeppelin/contracts/proxy/Clones.sol";
import { IERC721 } from "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import { Piece, WakeSplit } from "./WakeSplit.sol";

/// One `WakeSplit` per set of pieces and weights, at an address that is known before the split
/// exists. The address is a function of this factory and the pieces and nothing else, so a launch
/// can name a split as its creator recipient in the same batch that creates it, and anyone can
/// tell a recipient is a split by asking `splitOf` for the pieces the recipient reports.
///
/// A set is written one way only: ascending by NFT address, then by token id. Every set then has
/// one split, the order is the index each piece is released by, and a duplicate always sits next
/// to its twin, so one pass over the pieces checks them all.
///
/// Ownerless and without settings. The implementation is deployed by the constructor, and every
/// split is a clone of it that carries its pieces in its own bytecode.
contract WakeSplitFactory {
    /// The most pieces one split shares between. 256 of them take 14,344 bytes of the clone's
    /// code, well inside the 24,576 a contract may have.
    uint256 public constant MAX_PIECES = 256;

    address public immutable IMPLEMENTATION;

    /// `piecesHash` is `keccak256(abi.encode(pieces))`, the hash of what `WakeSplit.pieces`
    /// returns, so a set can be looked up from the log without reading every split.
    event SplitCreated(address indexed split, bytes32 indexed piecesHash, uint256 count);

    error NoPieces();
    error TooManyPieces(uint256 count);
    /// A piece owed no part, which the split would carry and never pay.
    error ZeroWeight(uint256 index);
    error DuplicatePiece(uint256 index);
    /// The pieces are not ascending by NFT and then by id.
    error PiecesOutOfOrder(uint256 index);
    /// Nothing on this chain that the split could pay holds the piece at `index`, so its part
    /// could never be paid.
    error NoHolder(uint256 index);

    constructor() {
        IMPLEMENTATION = address(new WakeSplit());
    }

    /// @notice Where the split for `pieces` is, or will be once it is created. Reverts for a set
    ///         `create` refuses however the chain stands: no pieces, too many, a zero weight, a
    ///         duplicate, or out of order. Whether each piece exists and has a holder only
    ///         `create` settles, so a launch is pointed at a split in the batch that creates it.
    function splitOf(Piece[] calldata pieces) external view returns (address) {
        return Clones.predictDeterministicAddressWithImmutableArgs(
            IMPLEMENTATION, _args(pieces), bytes32(0)
        );
    }

    /// @notice The split for `pieces`, created if it does not exist yet. Open to anyone, and a
    ///         second call returns the split the first one made.
    function create(Piece[] calldata pieces) external returns (address split) {
        bytes memory args = _args(pieces);
        split =
            Clones.predictDeterministicAddressWithImmutableArgs(IMPLEMENTATION, args, bytes32(0));
        if (split.code.length != 0) return split;
        // Refused rather than created, because a launch pointed at a split with a piece nobody
        // can collect for keeps that part out of reach for good: an NFT that lives on another
        // chain, a token id that was never minted, or a piece already sent to the address the
        // split is about to have, which it could never pay or send on.
        for (uint256 i; i < pieces.length; ++i) {
            address nft = pieces[i].nft;
            if (nft.code.length == 0) revert NoHolder(i);
            address holder = IERC721(nft).ownerOf(pieces[i].tokenId);
            if (holder == address(0) || holder == split) revert NoHolder(i);
        }
        // The pieces are in the clone's code, so the code alone keys the address and the salt has
        // nothing to add.
        Clones.cloneDeterministicWithImmutableArgs(IMPLEMENTATION, args, bytes32(0));
        emit SplitCreated(split, keccak256(abi.encode(pieces)), pieces.length);
    }

    /// The clone's arguments, once the set is known to be one `create` can make: the weights'
    /// total in 8 bytes, then each piece packed into 56, as `WakeSplit` reads them.
    function _args(Piece[] calldata pieces) private pure returns (bytes memory args) {
        uint256 count = pieces.length;
        if (count == 0) revert NoPieces();
        if (count > MAX_PIECES) revert TooManyPieces(count);
        args = new bytes(8 + count * 56);
        uint256 total;
        address previousNft;
        uint256 previousId;
        for (uint256 i; i < count; ++i) {
            address nft = pieces[i].nft;
            uint256 tokenId = pieces[i].tokenId;
            uint256 weight = pieces[i].weight;
            if (weight == 0) revert ZeroWeight(i);
            if (i != 0) {
                if (nft == previousNft && tokenId == previousId) revert DuplicatePiece(i);
                if (nft < previousNft || (nft == previousNft && tokenId < previousId)) {
                    revert PiecesOutOfOrder(i);
                }
            }
            (previousNft, previousId) = (nft, tokenId);
            total += weight;
            // Each store writes a whole word, and the zeros past a field are written over by the
            // next field. The last piece's spill lands past the array, in memory nothing owns.
            assembly ("memory-safe") {
                let ptr := add(add(args, 0x28), mul(i, 56))
                mstore(ptr, shl(96, nft))
                mstore(add(ptr, 20), tokenId)
                mstore(add(ptr, 52), shl(224, weight))
            }
        }
        // The total goes in front of the first piece without disturbing it. 256 weights of at
        // most 2^32 - 1 sum to under 2^40, so 8 bytes hold it.
        assembly ("memory-safe") {
            let ptr := add(args, 0x20)
            mstore(ptr, or(shl(192, total), shr(64, shl(64, mload(ptr)))))
        }
    }
}
