// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

/// @title ERC-8426 Wallet Pass Issuer identity (optional)
/// @notice A JSON object matching the manifest's `issuer` member: Apple `teamIdentifier` and
///         `passTypeIdentifier`, Google `issuerId`. Lets a client show who issues the pass before
///         it fetches a manifest.
/// @dev    Vendored from `@erc8426/contracts` 0.2.0 (MIT, huntclubhero). ERC-165 id `0x470be7e9`,
///         pinned by `test/WalletPass.t.sol`.
interface IERC721WalletPassIssuer {
    /// @notice The issuer identity as a JSON object. `{}` when none is published.
    function passIssuer() external view returns (string memory);
}
