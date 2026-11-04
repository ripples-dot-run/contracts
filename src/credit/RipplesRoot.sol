// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import { Ownable2Step, Ownable } from "@openzeppelin/contracts/access/Ownable2Step.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {
    ReentrancyGuardTransient
} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import { PoolId } from "v4-core/src/types/PoolId.sol";
import { ILaunchHook } from "../hook/interfaces/ILaunchHook.sol";
import { IPriorsPool } from "./IPriorsPool.sol";
import { PriorsCreditor } from "./PriorsCreditor.sol";
import { RepayFirstPayeeFactory } from "./RepayFirstPayeeFactory.sol";

/// The pool's calls a root makes, on top of what a creditor reads.
interface IPriorsRootPool is IPriorsPool {
    struct Consent {
        uint256 agentId;
        uint256 sponsorId;
        address owner;
        uint256 maxPremiumBps;
        uint256 nonce;
        uint256 deadline;
    }

    function enrollRoot(uint256 rootId, uint256 assets) external;
    function addStake(uint256 rootId, uint256 assets) external;
    function vouchWithConsent(
        uint256 sponsorId,
        uint256 agentId,
        uint256 amount,
        uint256 premiumBps,
        Consent calldata c,
        bytes calldata sig
    ) external;
    function vouch(uint256 sponsorId, uint256 agentId, uint256 amount) external;
    function unvouch(uint256 sponsorId, uint256 agentId, uint256 amount) external;
    function unlock(uint256 rootId, uint256 shares, address to) external returns (uint256);
    function retireRoot(uint256 rootId) external;
    function claimSponsorFees(uint256 sponsorId, address to) external returns (uint256);
    function freeze(uint256 agentId, bool frozen) external;
    function importFromV1(uint256 agentId) external;
}

interface IIdentityRegister {
    function register(string calldata agentURI) external returns (uint256 agentId);
}

/// Ripples as a backer on Priors' credit pool: it stakes USDG behind a root identity of its own and
/// vouches a line for an agent whose Ripples market repays the line first. That is, the market's
/// creator fee recipient on a Ripples hook is the agent's repay-first payee, and the payee pays the
/// agent's creditor before its owner. The hook lets only the current recipient move a market's
/// income and the payee never asks, so once checked it stays true.
///
/// Where a market's income goes says nothing about whether it earns any, and a market costs nothing
/// to launch, so the owner (Ripples' Safe) opens each line: anything else lets throwaway agents draw
/// the stake down. A line opens at `FIRST_LINE` and grows to `SECOND_LINE` after one loan repaid and
/// held long enough to count on the agent's Priors record, and to `TOP_LINE` after three, never above
/// what the stake backs: the pool refuses a vouch its free backing does not cover. Every line is
/// opened at no premium, with the agent owner's signed consent, which only the agent's owner can give.
///
/// Anyone may fund the stake or raise a line that has earned it. The owner can freeze a line, pull
/// what is not drawn, take back what backs nothing and collect the sponsor fees. Nothing else is
/// configurable: the pool, the payee factory, the hooks and the line sizes are fixed at deploy.
contract RipplesRoot is Ownable2Step, ReentrancyGuardTransient {
    using SafeERC20 for IERC20;

    uint256 public constant FIRST_LINE = 25e6;
    uint256 public constant SECOND_LINE = 50e6;
    uint256 public constant TOP_LINE = 100e6;

    IPriorsRootPool public immutable POOL;
    IERC20 public immutable USDG;
    RepayFirstPayeeFactory public immutable PAYEES;
    /// The Ripples hooks whose markets a line may be opened against.
    address[] private _hooks;
    mapping(address hook => bool) public isRipplesHook;

    /// This contract's own identity on the registry, which the pool knows as the root.
    uint256 public immutable ROOT_ID;
    /// The agent's loans repaid and held long enough to count, when this root opened its line.
    mapping(uint256 agentId => uint256 qualified) public qualifiedAtOpen;

    event Funded(address indexed from, uint256 assets);
    event LineOpened(uint256 indexed agentId, address indexed hook, bytes32 indexed poolId, uint256 amount);
    event LineRaised(uint256 indexed agentId, uint256 line);

    error NoHooks();
    error Miswired();
    error NotRipplesHook(address hook);
    error PayeeMissing(uint256 agentId);
    error NotRepayFirst(uint256 agentId, address recipient);
    error AlreadySponsored(uint256 agentId, uint256 sponsor);
    error NotOurs(uint256 agentId);
    error NotEarned(uint256 agentId);
    error Frozen(uint256 agentId);
    error CannotRenounce();

    constructor(
        IPriorsRootPool pool,
        RepayFirstPayeeFactory payees,
        address[] memory hooks,
        string memory rootUri,
        address owner_
    ) Ownable(owner_) {
        if (hooks.length == 0) revert NoHooks();
        // The payees this root trusts have to pay a creditor of this same pool, on this pool's registry.
        if (payees.REGISTRY() != pool.registry() || address(PriorsCreditor(payees.CREDITOR()).POOL()) != address(pool)) {
            revert Miswired();
        }
        POOL = pool;
        USDG = IERC20(pool.usdg());
        PAYEES = payees;
        for (uint256 i; i < hooks.length; ++i) {
            if (hooks[i] == address(0)) revert Miswired();
            isRipplesHook[hooks[i]] = true;
            _hooks.push(hooks[i]);
        }
        // Minted with no code at this address yet, so no ERC-721 receiver is needed.
        ROOT_ID = IIdentityRegister(pool.registry()).register(rootUri);
    }

    /// Whether the pool knows this contract's identity as a root, which it stops being once retired.
    function enrolled() public view returns (bool) {
        return POOL.getAgent(ROOT_ID).isRoot;
    }

    function hooks() external view returns (address[] memory) {
        return _hooks;
    }

    /// @notice Add `assets` of the caller's USDG to the stake. The first funding enrolls the root;
    ///         the pool's minimum stake applies to it. Only the owner can ever take stake out.
    function fund(uint256 assets) external nonReentrant {
        USDG.safeTransferFrom(msg.sender, address(this), assets);
        USDG.forceApprove(address(POOL), assets);
        if (enrolled()) POOL.addStake(ROOT_ID, assets);
        else POOL.enrollRoot(ROOT_ID, assets);
        emit Funded(msg.sender, assets);
    }

    /// @notice Open a `FIRST_LINE` line for an agent whose market on `hook` (pool `poolId`) pays
    ///         its creator income to the agent's repay-first payee, with the agent owner's consent
    ///         to this root at no premium.
    function open(
        uint256 agentId,
        address hook,
        bytes32 poolId,
        IPriorsRootPool.Consent calldata consent,
        bytes calldata sig
    ) external onlyOwner nonReentrant {
        if (!isRipplesHook[hook]) revert NotRipplesHook(hook);
        address payee = PAYEES.payeeOf(agentId);
        if (payee.code.length == 0) revert PayeeMissing(agentId);
        address recipient = ILaunchHook(hook).configOf(PoolId.wrap(poolId)).creatorFeeRecipient;
        if (recipient != payee) revert NotRepayFirst(agentId, recipient);
        // A record still on Priors' first pool is brought across now, so it cannot be imported
        // later and read as repayments made on this line.
        try POOL.importFromV1(agentId) { } catch { }
        IPriorsPool.Agent memory agent = POOL.getAgent(agentId);
        if (agent.sponsor != 0) revert AlreadySponsored(agentId, agent.sponsor);
        qualifiedAtOpen[agentId] = agent.qualifiedRepaid;
        POOL.vouchWithConsent(ROOT_ID, agentId, FIRST_LINE, 0, consent, sig);
        emit LineOpened(agentId, hook, poolId, FIRST_LINE);
    }

    /// @notice Raise a line this root backs to the size its repayments since opening have earned.
    ///         Only loans held long enough to count on the agent's Priors record are counted.
    function raise(uint256 agentId) external nonReentrant returns (uint256 line) {
        IPriorsPool.Agent memory agent = POOL.getAgent(agentId);
        if (agent.sponsor != ROOT_ID) revert NotOurs(agentId);
        if (agent.frozen) revert Frozen(agentId);
        uint256 repaid = agent.qualifiedRepaid - qualifiedAtOpen[agentId];
        uint256 earned = repaid >= 3 ? TOP_LINE : repaid >= 1 ? SECOND_LINE : FIRST_LINE;
        if (earned <= agent.delegatedIn) revert NotEarned(agentId);
        POOL.vouch(ROOT_ID, agentId, earned - agent.delegatedIn);
        line = earned;
        emit LineRaised(agentId, line);
    }

    // ---------------------------------------------------------------- the owner's

    function claimFees(address to) external onlyOwner returns (uint256) {
        return POOL.claimSponsorFees(ROOT_ID, to);
    }

    /// A frozen line lends nothing more, and `raise` leaves it alone.
    function freeze(uint256 agentId, bool frozen) external onlyOwner {
        POOL.freeze(agentId, frozen);
    }

    /// Without an owner the stake and the fees could never be taken out.
    function renounceOwnership() public pure override {
        revert CannotRenounce();
    }

    function unvouch(uint256 agentId, uint256 amount) external onlyOwner {
        POOL.unvouch(ROOT_ID, agentId, amount);
    }

    function unlock(uint256 shares, address to) external onlyOwner returns (uint256) {
        return POOL.unlock(ROOT_ID, shares, to);
    }

    function retire() external onlyOwner {
        POOL.retireRoot(ROOT_ID);
    }
}
