// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import { Clones } from "@openzeppelin/contracts/proxy/Clones.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { IERC721 } from "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import {
    ReentrancyGuardTransient
} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import { IPullEscrow } from "../interfaces/IPullEscrow.sol";

/// A launch's creator income, paid to whoever holds one NFT at the moment it is paid out. A
/// creator who launched from an agent points the launch's creator recipient here
/// (`QuoteFeeHook.setCreatorFeeRecipient`), and from then on the income belongs to the agent's
/// NFT: sell the NFT and the next release pays the buyer.
///
/// Pointing a launch here is for good. The hook lets only the current recipient move its income
/// and this contract never asks, so no holder can detach the income from the NFT before selling
/// it. That is the promise a buyer is paying for.
///
/// Nothing here can be configured. The NFT and its id are the clone's immutable arguments,
/// written into its bytecode by `AgentPayeeFactory` when it is created, so there is no
/// initializer, no owner and no storage. The reentrancy guard is transient to keep it that way: a
/// storage guard's slot starts at zero in a clone, and every payee's first release would pay to
/// write it. `release` is open to anyone because the only address it can pay is `holder()`.
///
/// A holder that cannot take the payment (a contract that refuses ETH, an address an issuer has
/// blocked) reverts its own release, and the amount stays owed on the hook, or held here, until
/// the NFT is with an address that can. A burned NFT has no holder, and its income stays where it
/// is.
contract AgentPayee is ReentrancyGuardTransient {
    using SafeERC20 for IERC20;

    event Released(address indexed currency, address indexed to, uint256 amount);

    /// The NFT has no holder this contract can pay: it was burned, or it is held by this payee.
    error NoHolder();
    error NativeTransferFailed();

    /// The hook pays a launch on the ether generation in the chain's own coin.
    receive() external payable { }

    function nft() external view returns (address) {
        (address collection,) = _args();
        return collection;
    }

    function tokenId() external view returns (uint256) {
        (, uint256 id) = _args();
        return id;
    }

    /// Whoever holds the NFT now. Never cached: a sale moves the next release with it.
    function holder() public view returns (address) {
        (address collection, uint256 id) = _args();
        return IERC721(collection).ownerOf(id);
    }

    /// @notice Take what `hook` owes this payee in `currency`, when `hook` is set, then pay this
    ///         contract's whole balance of `currency` to the NFT's holder. `address(0)` is the
    ///         chain's own coin. Returns what was paid, zero when there was nothing to pay.
    function release(address hook, address currency) external nonReentrant returns (uint256 paid) {
        // The hook's claim reverts at zero, and a release that finds nothing new on the ledger
        // still pays out what was sent here directly.
        if (hook != address(0) && IPullEscrow(hook).owed(currency, address(this)) != 0) {
            IPullEscrow(hook).claimFor(currency, address(this));
        }
        paid = currency == address(0)
            ? address(this).balance
            : IERC20(currency).balanceOf(address(this));
        if (paid == 0) return 0;
        // Read after the claim, so the address paid is the one holding the NFT when the money
        // moves.
        address to = holder();
        if (to == address(0) || to == address(this)) revert NoHolder();
        if (currency == address(0)) {
            (bool ok,) = to.call{ value: paid }("");
            if (!ok) revert NativeTransferFailed();
        } else {
            IERC20(currency).safeTransfer(to, paid);
        }
        emit Released(currency, to, paid);
    }

    function _args() private view returns (address collection, uint256 id) {
        return abi.decode(Clones.fetchCloneArgs(address(this)), (address, uint256));
    }
}
