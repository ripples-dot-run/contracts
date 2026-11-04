// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { IBuyVenue } from "./BuybackBurner.sol";

interface IBuybackBurner {
    function buyAndBurn(uint256 amountIn, uint256 minTokensOut) external returns (uint256 burned);
}

/// @title DevBurnVenue
/// @notice The buyback's venue for a burn that has to read as the dev's own. Charts mark a burn
///         when the token's creator sends it to the dead address in a transfer of its own, and
///         `BuybackBurner` burns from its own address, so its buybacks showed as dev buys with no
///         burn beside them.
///
///         This contract is the burner's keeper and its venue at once. The dev wallet starts a buy
///         here; the burner spends its own quote through `buy`, exactly as it would through the
///         market; what the market delivers goes to the dev wallet, which sends it to the dead
///         address in its next transaction. One unit goes to the burner instead, because the burner
///         refuses a buy that delivers it nothing, and it burns that unit itself.
///
///         A delivery the dev wallet has not burned yet is `owed`, and no new buy starts until it
///         is: the dev's own balance from before the delivery is held apart, so only what was
///         delivered is ever asked of it. The quote stays the buyback's alone: the burner checks
///         that a buy spent exactly what it was asked to, and nothing is held here between
///         transactions.
contract DevBurnVenue is IBuyVenue {
    using SafeERC20 for IERC20;

    IBuybackBurner public immutable BURNER;
    /// The market the burner bought through before this: it spends its caller's quote and pays its
    /// caller the token, with its own floor.
    IBuyVenue public immutable MARKET;
    IERC20 public immutable QUOTE;
    IERC20 public immutable TOKEN;
    /// The token's creator, whose transfer to the dead address is what a chart reads as a burn.
    address public immutable DEV;

    /// What the dev wallet held of its own when the last delivery reached it.
    uint256 public held;
    /// The last delivery, which the dev wallet burns before the next buy.
    uint256 public delivered;
    /// Every unit ever delivered to the dev wallet for burning, for a reader that reconciles it
    /// against the dev wallet's transfers to the dead address.
    uint256 public deliveredTotal;

    /// The floor the dev asked for, held for the one buy `burn` starts and read back by `buy`.
    uint256 private transient pendingFloor;

    event Delivered(uint256 amountIn, uint256 amount);

    error NotDev();
    error NotBurner();
    error NoBuyPending();
    error ZeroAddress();
    error ZeroAmount();
    error SlippageExceeded();
    error BurnOwed(uint256 owed);

    constructor(address burner_, IBuyVenue market_, IERC20 quote_, IERC20 token_, address dev_) {
        if (
            burner_ == address(0) || address(market_) == address(0) || address(quote_) == address(0)
                || address(token_) == address(0) || dev_ == address(0)
        ) revert ZeroAddress();
        BURNER = IBuybackBurner(burner_);
        MARKET = market_;
        QUOTE = quote_;
        TOKEN = token_;
        DEV = dev_;
    }

    /// @notice What the dev wallet still has to send to the dead address of the last delivery.
    function owed() public view returns (uint256) {
        uint256 balance = TOKEN.balanceOf(DEV);
        if (balance <= held) return 0;
        uint256 extra = balance - held;
        return extra < delivered ? extra : delivered;
    }

    /// @notice Spend `amountIn` of the burner's quote on the token, at least `minOut` of it,
    ///         delivered to the dev wallet for it to burn. Dev only, and only once the last
    ///         delivery has been burned.
    function burn(uint256 amountIn, uint256 minOut) external returns (uint256 amount) {
        if (msg.sender != DEV) revert NotDev();
        if (minOut <= 1) revert ZeroAmount();
        uint256 due = owed();
        if (due != 0) revert BurnOwed(due);
        held = TOKEN.balanceOf(DEV);
        pendingFloor = minOut;
        BURNER.buyAndBurn(amountIn, 1);
        amount = delivered;
    }

    /// @notice The burner's call, and only inside `burn`. Returns the one unit the burner keeps.
    function buy(uint256 amountIn, uint256) external returns (uint256) {
        if (msg.sender != address(BURNER)) revert NotBurner();
        uint256 floor = pendingFloor;
        if (floor == 0) revert NoBuyPending();
        pendingFloor = 0;

        QUOTE.safeTransferFrom(msg.sender, address(this), amountIn);
        QUOTE.forceApprove(address(MARKET), amountIn);
        uint256 before = TOKEN.balanceOf(address(this));
        MARKET.buy(amountIn, floor);
        uint256 out = TOKEN.balanceOf(address(this)) - before;
        if (out < floor) revert SlippageExceeded();

        uint256 amount = out - 1;
        TOKEN.safeTransfer(msg.sender, 1);
        TOKEN.safeTransfer(DEV, amount);
        delivered = amount;
        deliveredTotal += amount;
        emit Delivered(amountIn, amount);
        return 1;
    }
}
