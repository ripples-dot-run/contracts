// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import { ERC721 } from "@openzeppelin/contracts/token/ERC721/ERC721.sol";
import { IERC4906 } from "@openzeppelin/contracts/interfaces/IERC4906.sol";
import { IERC165 } from "@openzeppelin/contracts/utils/introspection/IERC165.sol";
import { Strings } from "@openzeppelin/contracts/utils/Strings.sol";
import { IERC721WalletPass } from "./IERC721WalletPass.sol";

/// @title ERC-8426 reference base
/// @notice `passURI(tokenId)` is a base URI plus the decimal id, the way `tokenURI` is built. The
///         pass events fire on every mint, transfer and burn through `_update`, and wherever the
///         inheriting contract calls `_passUpdate` / `_batchPassUpdate` itself.
/// @dev    Vendored from `@erc8426/contracts` 0.2.0 (MIT), author huntclubhero
///         (github.com/huntclubhero/erc8426-sdk). Semantics kept as published; only the pragma
///         is pinned to this repository's compiler and the imports resolved against its
///         OpenZeppelin v5 checkout. Attribution retained under the MIT licence.
abstract contract ERC721WalletPass is ERC721, IERC4906, IERC721WalletPass {
    using Strings for uint256;

    string private _passBaseURI;

    /// @notice The pass base URI moved. Pass clients re-resolve `passURI` for every id.
    event PassBaseURIUpdated(string passBaseURI);

    /// @notice `_batchPassUpdate` was given an inverted range.
    error ERC721WalletPassInvalidRange(uint256 fromTokenId, uint256 toTokenId);
    /// @notice `passURI` was read while no pass base URI is set.
    error ERC721WalletPassNoPassBaseURI();

    constructor(string memory passBaseURI_) {
        _passBaseURI = passBaseURI_;
    }

    /// @inheritdoc IERC721WalletPass
    function passURI(uint256 tokenId) public view virtual returns (string memory) {
        _requireOwned(tokenId);
        string memory base = _passBaseURI;
        if (bytes(base).length == 0) revert ERC721WalletPassNoPassBaseURI();
        return string.concat(base, tokenId.toString());
    }

    /// @notice The prefix every `passURI` is built on.
    function passBaseURI() public view virtual returns (string memory) {
        return _passBaseURI;
    }

    /// @dev Reports `IERC721WalletPass` always, and ERC-4906 (`0x49064906`) only when the
    ///      inheriting contract mirrors pass updates as metadata updates.
    function supportsInterface(bytes4 interfaceId)
        public
        view
        virtual
        override(ERC721, IERC165)
        returns (bool)
    {
        if (interfaceId == type(IERC721WalletPass).interfaceId) {
            return true;
        }
        if (interfaceId == bytes4(0x49064906)) return _mirrorsMetadataUpdates();
        return super.supportsInterface(interfaceId);
    }

    function _setPassBaseURI(string memory passBaseURI_) internal virtual {
        _passBaseURI = passBaseURI_;
        emit PassBaseURIUpdated(passBaseURI_);
    }

    /// @dev Says one pass went stale. Also emits ERC-4906 `MetadataUpdate` when mirroring.
    function _passUpdate(uint256 tokenId) internal virtual {
        emit PassUpdate(tokenId);
        if (_mirrorsMetadataUpdates()) emit MetadataUpdate(tokenId);
    }

    /// @dev Says every pass in `[fromTokenId, toTokenId]` went stale. Inclusive on both ends.
    function _batchPassUpdate(uint256 fromTokenId, uint256 toTokenId) internal virtual {
        if (fromTokenId > toTokenId) {
            revert ERC721WalletPassInvalidRange(fromTokenId, toTokenId);
        }
        emit BatchPassUpdate(fromTokenId, toTokenId);
        if (_mirrorsMetadataUpdates()) emit BatchMetadataUpdate(fromTokenId, toTokenId);
    }

    /// @dev Whether a change of holder (mint, transfer, burn) emits `PassUpdate`. Default true:
    ///      a pass carries its holder, so a new holder is a new pass.
    function _passUpdateOnTransfer() internal view virtual returns (bool) {
        return true;
    }

    /// @dev Whether pass updates are also announced as ERC-4906 metadata updates. Default
    ///      false: a pass moving is not the artwork moving.
    function _mirrorsMetadataUpdates() internal view virtual returns (bool) {
        return false;
    }

    /// @dev Every mint, transfer and burn passes through here in OpenZeppelin v5.
    function _update(address to, uint256 tokenId, address auth)
        internal
        virtual
        override
        returns (address from)
    {
        from = super._update(to, tokenId, auth);
        if (from != to && _passUpdateOnTransfer()) _passUpdate(tokenId);
    }
}
