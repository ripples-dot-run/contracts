// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

/// @title ERC-8426 Wallet Pass Extension for ERC-721
/// @notice The one view a pass client needs: `passURI(tokenId)` resolves to a manifest of Apple
///         Wallet and Google Wallet acquisition links for the piece. The two events say a pass
///         went stale and should be re-fetched.
/// @dev    Vendored from `@erc8426/contracts` 0.2.0 (MIT, huntclubhero). ERC-165 id `0xef5f1e71`,
///         pinned by `test/WalletPass.t.sol`.
interface IERC721WalletPass {
    /// @notice The pass for `tokenId` changed and should be re-fetched.
    event PassUpdate(uint256 indexed tokenId);

    /// @notice The passes for every id in `[fromTokenId, toTokenId]` (inclusive) changed.
    event BatchPassUpdate(uint256 fromTokenId, uint256 toTokenId);

    /// @notice The location of the pass manifest for `tokenId`. Reverts for an id that does not
    ///         exist.
    function passURI(uint256 tokenId) external view returns (string memory);
}
