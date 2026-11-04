// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import { ERC20 } from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import { ERC20Permit } from "@openzeppelin/contracts/token/ERC20/extensions/ERC20Permit.sol";

/// The five links a launch publishes with its token. The order is the one the launcher rail
/// terminals already index publishes them in, X first, so a reader that unpacks `socials()`
/// there unpacks ours the same way.
struct TokenSocials {
    string twitter;
    string telegram;
    string discord;
    string website;
    string farcaster;
}

/// @notice The token a launch sells. Its entire supply is minted once, at construction, to the
///         nominated holder, with no mint, burn, or owner afterwards. The launch factory
///         transfers that fixed supply to the launch's locker while assembling the launch, and
///         the locker is what puts it in the pool. Nobody, including the factory, can inflate it
///         later.
///
///         It also carries its own identity: the image, the description and the links a market
///         terminal shows beside the ticker. Those are written once, in the constructor, and
///         there is no setter and no owner to change them afterwards. A token whose picture can
///         be swapped after it lists is one whose listing says nothing about what listed.
///
///         Holders can transfer normally or authorize a spender with standard EIP-2612
///         approvals. Swap execution and minimum output checks belong to the trading router.
contract AgentToken is ERC20, ERC20Permit {
    /// The launch's identity, readable by anything that can call a contract: no filing, no
    /// listing form, no allowlist. The getters below are byte-for-byte the ones
    /// `PonsV2LauncherToken` exposes (`contractsV2/src/v2/PonsV2LauncherToken.sol`, read
    /// 2026-09-07), because that is the rail the terminals on this chain already read:
    ///
    ///     logo()        -> (string)
    ///     description() -> (string)
    ///     socials()     -> (string twitter, string telegram, string discord, string website,
    ///                       string farcaster)
    ///
    /// Solidity has no immutable string, so these are plain storage with nothing that writes
    /// them after construction. What a launch freezes here it publishes for good.
    string public logo;
    string public description;

    /// Read through `socials()` rather than exposed directly, so the getter is the five-value
    /// tuple above. Five public strings would answer `twitter()` and friends instead, which is
    /// not what anything reads.
    TokenSocials private _socials;

    error ZeroSupply();
    error ZeroRecipient();

    /// @param logo_ URI of the token's image. Bounded and required by the caller that deploys
    ///        this, because an image is the whole point of carrying identity on chain.
    constructor(
        string memory name_,
        string memory symbol_,
        address holder,
        uint256 supply,
        string memory logo_,
        string memory description_,
        TokenSocials memory socials_
    ) ERC20(name_, symbol_) ERC20Permit(name_) {
        if (holder == address(0)) revert ZeroRecipient();
        if (supply == 0) revert ZeroSupply();
        logo = logo_;
        description = description_;
        _socials = socials_;
        _mint(holder, supply);
    }

    /// @notice The launch's five social links, X first, in the order the launcher rail publishes
    ///         them. Any slot may be empty; a reader shows the ones that are set.
    function socials()
        external
        view
        returns (
            string memory twitter,
            string memory telegram,
            string memory discord,
            string memory website,
            string memory farcaster
        )
    {
        TokenSocials memory s = _socials;
        return (s.twitter, s.telegram, s.discord, s.website, s.farcaster);
    }
}
