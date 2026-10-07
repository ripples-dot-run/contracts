// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import { Ownable } from "@openzeppelin/contracts/access/Ownable.sol";
import { OFT } from "@layerzerolabs/oft-evm/contracts/OFT.sol";
import {
    OFTCore,
    Origin,
    SendParam,
    MessagingFee,
    MessagingReceipt,
    OFTReceipt
} from "@layerzerolabs/oft-evm/contracts/OFTCore.sol";
import { SealedOFTConfig } from "./SealedOFTConfig.sol";

/// Starts empty. Only verified messages from the two sealed peers can credit tokens.
contract CrosscurrentOFT is OFT, SealedOFTConfig {
    error GlobalSupplyExceeded();

    constructor(
        string memory name_,
        string memory symbol_,
        address endpoint_,
        bytes32 configHash,
        bytes32 assetId,
        uint256 globalSupply
    )
        OFT(name_, symbol_, endpoint_, address(this))
        SealedOFTConfig(configHash, assetId, globalSupply)
        Ownable(msg.sender)
    {
        // The whole supply exists on this chain from the start, held by the bridge itself.
        // Arrivals are paid out of this escrow and departures return to it, so `totalSupply()`
        // reads the same figure on every chain and a tracker values the token once, at the whole
        // supply, wherever it reads it. Before this, a remote chain minted on arrival and reported
        // only the part that had crossed, and one token at one price read as three market caps.
        _mint(address(this), globalSupply);
    }

    /// What has crossed to this chain and not left: the whole supply less what the escrow holds.
    function circulating() external view returns (uint256) {
        return GLOBAL_SUPPLY - balanceOf(address(this));
    }

    function _debit(address from, uint256 amountLD, uint256 minAmountLD, uint32 dstEid)
        internal
        override(OFT, OFTCore)
        returns (uint256 amountSentLD, uint256 amountReceivedLD)
    {
        (amountSentLD, amountReceivedLD) = _debitView(amountLD, minAmountLD, dstEid);
        _transfer(from, address(this), amountSentLD);
    }

    function _checkOwner() internal view override(Ownable, SealedOFTConfig) {
        SealedOFTConfig._checkOwner();
    }

    function _send(SendParam calldata params, MessagingFee calldata fee, address refundAddress)
        internal
        override(OFTCore, SealedOFTConfig)
        returns (MessagingReceipt memory, OFTReceipt memory)
    {
        return SealedOFTConfig._send(params, fee, refundAddress);
    }

    function _lzReceive(
        Origin calldata origin,
        bytes32 guid,
        bytes calldata message,
        address executor,
        bytes calldata extraData
    ) internal override(OFTCore, SealedOFTConfig) {
        SealedOFTConfig._lzReceive(origin, guid, message, executor, extraData);
    }

    function _credit(
        address recipient,
        uint256 amount,
        uint32 /* srcEid */
    )
        internal
        override(OFT, OFTCore)
        returns (uint256)
    {
        // The escrow bounds arrivals the way the supply cap used to: more than it holds cannot
        // have left the other chains.
        if (balanceOf(address(this)) < amount) revert GlobalSupplyExceeded();
        if (recipient == address(0)) recipient = address(0xdead);
        _transfer(address(this), recipient, amount);
        return amount;
    }
}
