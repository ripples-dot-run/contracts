// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import { Clones } from "@openzeppelin/contracts/proxy/Clones.sol";
import { IERC721 } from "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import { AgentPayee } from "./AgentPayee.sol";

/// One `AgentPayee` per NFT, at an address that is known before the payee exists. The address is
/// a function of this factory, the NFT and its id and nothing else, so a launch can name a payee
/// as its creator recipient in the same batch that creates it, and anyone can tell a recipient is
/// a payee by asking `payeeOf` for the pair the recipient reports.
///
/// Ownerless and without settings. The implementation is deployed by the constructor, and every
/// payee is a clone of it that carries its pair in its own bytecode.
contract AgentPayeeFactory {
    address public immutable IMPLEMENTATION;

    event PayeeCreated(address indexed nft, uint256 indexed tokenId, address payee);

    /// Nothing on this chain holds that token, so a payee for it could never pay anyone.
    error NoHolder();

    constructor() {
        IMPLEMENTATION = address(new AgentPayee());
    }

    /// @notice Where the payee for `tokenId` of `nft` is, or will be once it is created.
    function payeeOf(address nft, uint256 tokenId) public view returns (address) {
        return Clones.predictDeterministicAddressWithImmutableArgs(
            IMPLEMENTATION, abi.encode(nft, tokenId), bytes32(0)
        );
    }

    /// @notice The payee for `tokenId` of `nft`, created if it does not exist yet. Open to
    ///         anyone, and a second call returns the payee the first one made.
    function create(address nft, uint256 tokenId) external returns (address payee) {
        payee = payeeOf(nft, tokenId);
        if (payee.code.length != 0) return payee;
        // Refused rather than created, because a launch pointed at a payee nobody can collect
        // from keeps its creator income out of reach for good: an agent whose NFT lives on
        // another chain, or a token id that was never minted.
        if (nft.code.length == 0 || IERC721(nft).ownerOf(tokenId) == address(0)) {
            revert NoHolder();
        }
        // The pair is in the clone's code, so the code alone keys the address and the salt has
        // nothing to add.
        Clones.cloneDeterministicWithImmutableArgs(
            IMPLEMENTATION, abi.encode(nft, tokenId), bytes32(0)
        );
        emit PayeeCreated(nft, tokenId, payee);
    }
}
