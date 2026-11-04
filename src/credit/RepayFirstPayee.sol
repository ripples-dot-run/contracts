// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import { Clones } from "@openzeppelin/contracts/proxy/Clones.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { IERC721 } from "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import { IERC165 } from "@openzeppelin/contracts/utils/introspection/IERC165.sol";
import {
    ReentrancyGuardTransient
} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import { IPullEscrow } from "../interfaces/IPullEscrow.sol";
import { IRepayFirstCreditor, IRepayFirstPayee } from "./IRepayFirstPayee.sol";
import { IWETH9Like } from "./IUniswapV3PoolLike.sol";

/// A launch's creator income for an ERC-8004 agent that borrows: its lender is paid first, the
/// agent's owner after. A creator who launched from an agent with a credit line points the
/// launch's creator recipient here (`QuoteFeeHook.setCreatorFeeRecipient`), and from then on every
/// payout first goes toward what the agent owes its creditor, then to whoever owns the agent.
///
/// This is the Agent Repay-First Payees draft (ERC-8464) with its creditor fixed. The creditor is
/// one of this clone's immutable arguments, written into its bytecode by `RepayFirstPayeeFactory`,
/// so nobody can add, remove or reorder creditors: `addCreditor`, `removeCreditor` and
/// `setBeneficiary` exist for the interface and always revert. A creditor that is owed nothing
/// takes nothing, so a creditor that stays for good costs the owner nothing once the loans are
/// repaid. Pointing a launch here is also for good: the hook lets only the current recipient move
/// its income, and this contract never asks.
///
/// The beneficiary is the agent's owner on the identity registry at the moment of the sweep, so
/// income follows the agent when it changes hands; for an agent registered through the ERC-8217
/// adapter, the adapter's own answer for who controls it. For a burned identity the sweep pays the
/// creditor and keeps the rest.
///
/// The creditor's word is the only limit on what reaches the owner, so a creditor that cannot
/// answer is taken to be owed everything: the sweep holds the balance rather than forward money a
/// lender may be owed. And the owner's side never stops the creditor's: a forward that fails
/// (an owner that refuses ETH and WETH, an address a token has frozen) leaves the money here for
/// the next sweep, after the creditor has been paid.
///
/// Income in the chain's own coin is wrapped first, because the draft's creditors take tokens by
/// allowance. What is forwarded to the owner leaves as the chain's own coin again, with a bounded
/// amount of gas, and as WETH when that does not go through.
contract RepayFirstPayee is IRepayFirstPayee, IERC165, ReentrancyGuardTransient {
    using SafeERC20 for IERC20;

    uint16 public constant BPS = 10_000;

    /// What the creditor was offered and did not take, per token, kept for its next sweep.
    mapping(address token => uint256 amount) private _reserve;

    /// Gas an owner's own code gets to take a forward in ETH. Enough for a smart account's receive.
    uint256 internal constant FORWARD_GAS = 100_000;

    /// Creditors and the beneficiary are written into this payee's code.
    error Fixed();

    /// The hook pays a launch on the ether generation in the chain's own coin, and WETH pays it
    /// back here on an unwrap.
    receive() external payable { }

    function identityRegistry() public view returns (address) {
        (address registry,,,,) = _args();
        return registry;
    }

    function agentId() public view returns (uint256) {
        (, uint256 id,,,) = _args();
        return id;
    }

    function creditor() public view returns (address) {
        (,, address c,,) = _args();
        return c;
    }

    function weth() public view returns (address) {
        (,,, address w,) = _args();
        return w;
    }

    /// The agent's owner now. Never cached: a transfer of the agent moves the next forward with it.
    function beneficiary() public view returns (address) {
        (address registry, uint256 id,,, address adapter) = _args();
        address owner;
        try IERC721(registry).ownerOf(id) returns (address o) {
            owner = o;
        } catch {
            return address(0);
        }
        if (owner != adapter || adapter == address(0)) return owner;
        // The adapter owns every agent it binds and answers for the bound NFT's holder.
        try IERC721(adapter).ownerOf(id) returns (address holder) {
            return holder == adapter || holder == address(this) ? address(0) : holder;
        } catch {
            return address(0);
        }
    }

    function creditors() external view returns (address[] memory list) {
        list = new address[](1);
        list[0] = creditor();
    }

    function maxShareBps(address account) external view returns (uint16) {
        return account == creditor() ? BPS : 0;
    }

    function reserved(address account, address token) external view returns (uint256) {
        return account == creditor() ? _reserve[token] : 0;
    }

    function supportsInterface(bytes4 interfaceId) external pure returns (bool) {
        return interfaceId == type(IRepayFirstPayee).interfaceId
            || interfaceId == type(IERC165).interfaceId;
    }

    function addCreditor(address, uint16) external pure {
        revert Fixed();
    }

    function removeCreditor(address) external pure {
        revert Fixed();
    }

    function setBeneficiary(address) external pure {
        revert Fixed();
    }

    /// @notice Take what `hook` owes this payee in `currency`, when `hook` is set, then sweep it.
    ///         `address(0)` is the chain's own coin, swept as WETH. Open to anyone: the only
    ///         addresses it can pay are the creditor and the agent's owner.
    function collect(address hook, address currency)
        external
        nonReentrant
        returns (uint256 toCreditors, uint256 forwarded)
    {
        // The hook's claim reverts at zero, and a collect that finds nothing new on the ledger
        // still sweeps what was sent here directly.
        if (hook != address(0) && IPullEscrow(hook).owed(currency, address(this)) != 0) {
            IPullEscrow(hook).claimFor(currency, address(this));
        }
        return _sweep(currency == address(0) ? _wrapAll() : currency);
    }

    /// @notice Offer the creditor what it is owed out of this payee's `token`, keep what it does
    ///         not take for its next sweep, and forward the rest to the agent's owner.
    ///         `address(0)` sweeps the chain's own coin as WETH.
    function sweep(address token)
        external
        nonReentrant
        returns (uint256 toCreditors, uint256 forwarded)
    {
        return _sweep(token == address(0) ? _wrapAll() : token);
    }

    function _sweep(address token) private returns (uint256 toCreditors, uint256 forwarded) {
        (, uint256 id, address c, address w,) = _args();
        uint256 balance = IERC20(token).balanceOf(address(this));
        uint256 owed = _owed(c, id, token);
        uint256 offer = owed < balance ? owed : balance;
        if (offer != 0) {
            IERC20(token).forceApprove(c, offer);
            // A creditor that fails takes nothing this time; the money stays in its reserve.
            try IRepayFirstCreditor(c).collect(id, token, offer) { } catch { }
            IERC20(token).forceApprove(c, 0);
            uint256 left = IERC20(token).balanceOf(address(this));
            toCreditors = balance > left ? balance - left : 0;
        }
        // What was offered and not taken stays for the creditor, but only up to what it is still
        // owed: a swap that came in under its worst price leaves change, and that is the owner's.
        uint256 keep = offer - toCreditors;
        if (toCreditors != 0) {
            uint256 still = _owed(c, id, token);
            if (keep > still) keep = still;
        }
        if (_reserve[token] != keep) {
            _reserve[token] = keep;
            emit Reserved(c, token, keep);
        }
        address to = beneficiary();
        uint256 rest = balance - toCreditors - keep;
        if (to != address(0) && rest != 0 && _pay(token, w, to, rest)) forwarded = rest;
        emit Swept(token, toCreditors, forwarded);
    }

    /// A creditor that reverts, or runs out of the gas it was given, is owed everything.
    function _owed(address c, uint256 id, address token) private view returns (uint256 owed) {
        try IRepayFirstCreditor(c).amountOwed(id, token) returns (uint256 o) {
            owed = o;
        } catch {
            owed = type(uint256).max;
        }
    }

    function _wrapAll() private returns (address w) {
        w = weth();
        uint256 native = address(this).balance;
        if (native != 0) IWETH9Like(w).deposit{ value: native }();
    }

    /// Forward `amount` of `token` to the owner. Returns false, with the money still here, when
    /// the owner cannot take it.
    function _pay(address token, address w, address to, uint256 amount) private returns (bool) {
        if (token == w) {
            IWETH9Like(w).withdraw(amount);
            (bool sent,) = to.call{ value: amount, gas: FORWARD_GAS }("");
            if (sent) return true;
            IWETH9Like(w).deposit{ value: amount }();
        }
        return _tryTransfer(token, to, amount);
    }

    /// An ERC-20 transfer that reports a refusal instead of reverting. A revert or a `false` answer
    /// is a refusal, and so is any transfer that leaves this contract's balance where it was.
    function _tryTransfer(address token, address to, uint256 amount) private returns (bool) {
        uint256 before = IERC20(token).balanceOf(address(this));
        (bool ok, bytes memory answer) = token.call(abi.encodeCall(IERC20.transfer, (to, amount)));
        if (!ok) return false;
        // Read by hand: `abi.decode` would revert on an answer that is short or not a clean bool.
        if (answer.length >= 32 && uint256(bytes32(answer)) == 0) return false;
        return IERC20(token).balanceOf(address(this)) + amount <= before;
    }

    function _args()
        private
        view
        returns (address registry, uint256 id, address c, address w, address adapter)
    {
        return abi.decode(
            Clones.fetchCloneArgs(address(this)), (address, uint256, address, address, address)
        );
    }
}
