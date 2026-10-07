// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { ReentrancyGuard } from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import { IPullEscrow } from "../interfaces/IPullEscrow.sol";

/// The wrapped form of the chain's coin, for the one leg that needs it.
interface IWrappedEther {
    function deposit() external payable;
    function transfer(address to, uint256 amount) external returns (bool);
}

/// @title EtherFeeRouter
/// @notice The treasury for a launch on the ether generation: every trade's fee is credited to
///         this address in the chain's own coin, and this router is the whole policy for it.
///
/// @dev `QuoteFeeRouter` with the asset made native. The split and both destinations are the
///      same and fixed at construction: `BURN_SHARE_BPS` to `BUYBACK`, which buys and burns the
///      platform token, and the rest to `SAFE`, whole. The buyback leg is the one place this
///      generation touches wrapped ether: `BuybackBurner` spends WETH on the $RIPPLES market,
///      which is WETH-quoted and immutable, so this router wraps that leg on the way out and
///      nobody else ever sees WETH. The Safe's leg is ETH.
///
///      ERC-20 fees (a launch quoted in a stock, in $RIPPLES, in PENGU) arrive here too and have
///      no split rule, exactly as on `QuoteFeeRouter`: the guardian recovers them with
///      `sweepUnknown`. Native currency is the protected asset here and is refused to the sweep.
contract EtherFeeRouter is ReentrancyGuard {
    using SafeERC20 for IERC20;

    uint256 public immutable BURN_SHARE_BPS;
    uint256 private constant BPS_DENOMINATOR = 10_000;

    /// The wrapped form the buyback takes its leg in.
    IWrappedEther public immutable WETH;
    address public immutable BUYBACK;
    address public immutable SAFE;
    address public immutable GUARDIAN;

    error NothingToRoute();
    error ZeroAddress();
    error InvalidShare();
    error DuplicateDestination();
    error NativeTransferFailed();
    error NotGuardian();
    error ProtectedAsset();

    event Routed(uint256 total, uint256 toBuyback, uint256 toSafe);
    event SweptUnknown(address indexed asset, address indexed to, uint256 amount);

    constructor(
        address weth_,
        address buyback_,
        address safe_,
        address guardian_,
        uint256 burnShareBps_
    ) {
        if (
            weth_ == address(0) || buyback_ == address(0) || safe_ == address(0)
                || guardian_ == address(0)
        ) revert ZeroAddress();
        if (buyback_ == safe_) revert DuplicateDestination();
        if (burnShareBps_ > BPS_DENOMINATOR) revert InvalidShare();
        WETH = IWrappedEther(weth_);
        BUYBACK = buyback_;
        SAFE = safe_;
        GUARDIAN = guardian_;
        BURN_SHARE_BPS = burnShareBps_;
    }

    modifier onlyGuardian() {
        if (msg.sender != GUARDIAN) revert NotGuardian();
        _;
    }

    /// @notice Split this contract's whole balance: `BURN_SHARE_BPS` to `BUYBACK` as WETH, the
    ///         rest to `SAFE` as ETH. Permissionless.
    function route() external nonReentrant returns (uint256 toBuyback, uint256 toSafe) {
        return _route();
    }

    /// @notice Pull what `escrow` owes this router in the chain's coin and route it in the same
    ///         transaction. `escrow` is the hook for trade fees, a locker or a collection for
    ///         their protocol legs.
    function claimAndRoute(address escrow)
        external
        nonReentrant
        returns (uint256 toBuyback, uint256 toSafe)
    {
        IPullEscrow(escrow).claimFor(address(0), address(this));
        return _route();
    }

    /// @notice Recover an ERC-20 this contract has no rule for. The chain's coin is the fee and
    ///         is refused: `route` is its only exit.
    function sweepUnknown(IERC20 asset, address to)
        external
        onlyGuardian
        nonReentrant
        returns (uint256 amount)
    {
        if (address(asset) == address(0) || address(asset) == address(WETH)) {
            revert ProtectedAsset();
        }
        if (to == address(0)) revert ZeroAddress();
        amount = asset.balanceOf(address(this));
        if (amount == 0) revert NothingToRoute();
        asset.safeTransfer(to, amount);
        emit SweptUnknown(address(asset), to, amount);
    }

    /// @notice What `route` would move right now.
    function pending() external view returns (uint256 toBuyback, uint256 toSafe) {
        return _split(address(this).balance);
    }

    function _route() private returns (uint256 toBuyback, uint256 toSafe) {
        uint256 amount = address(this).balance;
        if (amount == 0) revert NothingToRoute();
        (toBuyback, toSafe) = _split(amount);
        if (toBuyback != 0) {
            WETH.deposit{ value: toBuyback }();
            if (!WETH.transfer(BUYBACK, toBuyback)) revert NativeTransferFailed();
        }
        if (toSafe != 0) {
            (bool ok,) = SAFE.call{ value: toSafe }("");
            if (!ok) revert NativeTransferFailed();
        }
        emit Routed(amount, toBuyback, toSafe);
    }

    function _split(uint256 amount) private view returns (uint256 toBuyback, uint256 toSafe) {
        toBuyback = (amount * BURN_SHARE_BPS) / BPS_DENOMINATOR;
        toSafe = amount - toBuyback;
    }

    receive() external payable { }
}
