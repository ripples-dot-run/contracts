// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { ReentrancyGuard } from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import { IOFT, SendParam } from "@layerzerolabs/oft-evm/contracts/interfaces/IOFT.sol";
import {
    MessagingFee,
    MessagingReceipt
} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";
import { CrosscurrentRegistrar, GlobalBridgePlan } from "./CrosscurrentRegistrar.sol";
import { BridgePath } from "./SealedOFTConfig.sol";
import { FundedFillCoordinator, FundedFillConfig } from "../FundedFillCoordinator.sol";
import { LaunchParams } from "../TokenLaunchFactory.sol";
import { FundedLink } from "../FundedTokenLaunchFactory.sol";
import { CollectionParams } from "../Collection721.sol";

interface IWrappedNative {
    function deposit() external payable;
}

/// Everything the creator of a v4 launch does on the home chain after the bridge exists, in one
/// transaction: the two remote inventories leave over the bridge, the home leg registers, the
/// executor is paid for the two remote openings, and the home fill is created with the opening
/// buy in it. The whole supply is minted to this contract when the bridge is prepared and leaves it
/// again here, so nothing stays behind and nothing here can be moved by anyone but the creator
/// whose plan it is.
struct LaunchOrder {
    GlobalBridgePlan plan;
    /// The authorizer's registration attestation for the home chain, and its expiry.
    uint64 validUntil;
    bytes attestation;
    /// The home fill's terms, as the record commits to them.
    FundedFillConfig config;
    LaunchParams p;
    CollectionParams np;
    FundedLink link;
    /// What the creator pays the executor for the two remote openings, in the market's quote.
    uint256 funding;
}

contract CrosscurrentLauncher is ReentrancyGuard {
    using SafeERC20 for IERC20;

    CrosscurrentRegistrar public immutable REGISTRAR;
    FundedFillCoordinator public immutable COORDINATOR;

    error InvalidBinding();
    error NotCreator();
    error NotExecuted();
    error NotPrepared();
    error AlreadyLaunched();
    error WrongPayment();
    error InventoryLeft();
    error RefundFailed();

    event Launched(
        bytes32 indexed assetId,
        address indexed fill,
        bytes32 otherGuid,
        bytes32 solanaGuid,
        uint256 funding
    );

    /// Both are predicted addresses at deploy time and read only when a launch runs.
    constructor(address registrar, address coordinator) {
        if (registrar == address(0) || coordinator == address(0)) revert InvalidBinding();
        REGISTRAR = CrosscurrentRegistrar(registrar);
        COORDINATOR = FundedFillCoordinator(coordinator);
    }

    /// What one launch carries between its steps, kept off the stack.
    struct Run {
        bytes32 id;
        address bridge;
        address token;
        address quote;
        address feeToken;
        bool wrap;
        uint256 spent;
        bytes32 otherGuid;
        bytes32 solanaGuid;
    }

    function launch(LaunchOrder calldata o) external payable nonReentrant returns (address fill) {
        Run memory run = _admit(o);
        _sendInventories(o, run);
        // The home leg registers: the escrow now holds the two remote inventories and this
        // contract the home one, which is what the registrar checks.
        REGISTRAR.register(o.plan, o.validUntil, o.attestation);
        _fund(o, run);
        fill = _createFill(o, run);
        _settle(run);
        emit Launched(run.id, fill, run.otherGuid, run.solanaGuid, o.funding);
    }

    function _admit(LaunchOrder calldata o) private view returns (Run memory run) {
        if (msg.sender != o.plan.creator) revert NotCreator();
        if (o.plan.executor == address(0) || o.plan.origin != REGISTRAR.LOCAL_INDEX()) {
            revert NotExecuted();
        }
        if (REGISTRAR.LAUNCHER() != address(this) || COORDINATOR.LAUNCHER() != address(this)) {
            revert InvalidBinding();
        }
        run.id = REGISTRAR.assetId(o.plan);
        (bytes32 planHash, address bridge, address token, bool registered) =
            REGISTRAR.deployments(run.id);
        if (bridge == address(0) || planHash != REGISTRAR.planHash(o.plan)) revert NotPrepared();
        if (registered) revert AlreadyLaunched();
        run.bridge = bridge;
        run.token = token;
        run.quote = o.p.quote;
        run.feeToken = COORDINATOR.FEE_TOKEN();
        run.wrap = COORDINATOR.NATIVE_WRAP();
    }

    /// The two remote inventories leave from here. The fee is the bridge's own quote, paid from
    /// the value sent, and the bridge refunds any excess straight to the creator.
    function _sendInventories(LaunchOrder calldata o, Run memory run) private {
        BridgePath[2] memory paths = REGISTRAR.paths(o.plan);
        uint8 other = o.plan.origin == 0 ? 1 : 0;
        IERC20(run.token)
            .forceApprove(run.bridge, o.plan.inventories[other] + o.plan.inventories[2]);
        uint256 fee;
        (run.otherGuid, fee) = _send(
            run.bridge,
            paths[1].eid,
            bytes32(uint256(uint160(o.plan.executor))),
            o.plan.inventories[other]
        );
        run.spent += fee;
        (run.solanaGuid, fee) =
            _send(run.bridge, paths[0].eid, o.plan.solanaCreator, o.plan.inventories[2]);
        run.spent += fee;
        IERC20(run.token).forceApprove(run.bridge, 0);
    }

    /// The opening buy and the executor's funding in the market's quote, the fee budget in the fee
    /// token. On a chain that wraps its native the creator sends value and it is wrapped here;
    /// elsewhere the creator has approved this contract for the amounts.
    function _fund(LaunchOrder calldata o, Run memory run) private {
        uint256 quoteNeed =
            o.config.target + o.funding + (run.feeToken == run.quote ? o.config.feeBudget : 0);
        run.spent += _collect(run.quote, quoteNeed, run, msg.value - run.spent);
        if (run.feeToken != run.quote) {
            run.spent += _collect(run.feeToken, o.config.feeBudget, run, msg.value - run.spent);
        }
        if (o.funding != 0) IERC20(run.quote).safeTransfer(o.plan.executor, o.funding);
    }

    /// The home fill, in the creator's name: the coordinator pulls the inventory, the fee budget
    /// and the opening buy from here and credits the buy to the creator.
    function _createFill(LaunchOrder calldata o, Run memory run) private returns (address fill) {
        address coordinator = address(COORDINATOR);
        uint256 quoteAllowance =
            o.config.target + (run.feeToken == run.quote ? o.config.feeBudget : 0);
        IERC20(run.token).forceApprove(coordinator, o.plan.inventories[o.plan.origin]);
        IERC20(run.quote).forceApprove(coordinator, quoteAllowance);
        if (run.feeToken != run.quote) {
            IERC20(run.feeToken).forceApprove(coordinator, o.config.feeBudget);
        }
        fill = COORDINATOR.createFill(run.id, o.config, o.p, o.np, o.link);
        IERC20(run.token).forceApprove(coordinator, 0);
        IERC20(run.quote).forceApprove(coordinator, 0);
        if (run.feeToken != run.quote) IERC20(run.feeToken).forceApprove(coordinator, 0);
    }

    /// Nothing stays behind: no token, no quote, no fee token, and the value not spent goes back.
    function _settle(Run memory run) private {
        if (
            IERC20(run.token).balanceOf(address(this)) != 0
                || IERC20(run.quote).balanceOf(address(this)) != 0
                || IERC20(run.feeToken).balanceOf(address(this)) != 0
        ) revert InventoryLeft();
        if (msg.value > run.spent) {
            (bool ok,) = msg.sender.call{ value: msg.value - run.spent }("");
            if (!ok) revert RefundFailed();
        }
    }

    function _send(address bridge, uint32 eid, bytes32 to, uint256 amount)
        private
        returns (bytes32 guid, uint256 nativeFee)
    {
        SendParam memory params = SendParam(eid, to, amount, amount, "", "", "");
        MessagingFee memory fee = IOFT(bridge).quoteSend(params, false);
        if (fee.lzTokenFee != 0 || address(this).balance < fee.nativeFee) revert WrongPayment();
        (MessagingReceipt memory receipt,) =
            IOFT(bridge).send{ value: fee.nativeFee }(params, fee, msg.sender);
        return (receipt.guid, fee.nativeFee);
    }

    /// Takes `amount` of `token` from the creator: wrapped out of the value sent where the token
    /// is the chain's wrapped native, pulled by allowance otherwise. Returns the value used.
    function _collect(address token, uint256 amount, Run memory run, uint256 available)
        private
        returns (uint256)
    {
        if (amount == 0) return 0;
        if (run.wrap && token == run.feeToken) {
            if (available < amount) revert WrongPayment();
            IWrappedNative(token).deposit{ value: amount }();
            return amount;
        }
        IERC20(token).safeTransferFrom(msg.sender, address(this), amount);
        return 0;
    }
}
