// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {
    ReentrancyGuardTransient
} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import { FixedPoint96 } from "v4-core/src/libraries/FixedPoint96.sol";
import { FullMath } from "v4-core/src/libraries/FullMath.sol";
import { TickMath } from "v4-core/src/libraries/TickMath.sol";
import { IPriorsPool } from "./IPriorsPool.sol";
import { IRepayFirstCreditor } from "./IRepayFirstPayee.sol";
import { IUniswapV3PoolLike } from "./IUniswapV3PoolLike.sol";

/// Repays an agent's loans on Priors' credit pool from money a repay-first payee offers it: the
/// creditor side of the Agent Repay-First Payees draft (ERC-8464) for Priors' `CreditPoolV2`.
///
/// What it is owed is the principal plus fee of every loan still active, both fixed when the loan
/// was taken, and, for each defaulted loan whose backer is still a root, its principal plus fee less
/// what this contract has already paid that backer. Priors takes a loan back only whole, so a
/// collect repays the loans it can cover in full, earliest due first, and takes nothing for the
/// rest; the payee keeps what was offered and not taken in reserve and offers it again next time.
/// A defaulted loan cannot be repaid to the pool any more, so its share goes to the backer instead,
/// as stake behind its root (`addStake`), where only the root's owner can take it out.
///
/// The loan history is read newest first, with no cap, until every active loan is found (all of it
/// for a defaulted agent), so newer loans cannot push an older one out of view. If the active loans
/// found hold less principal than the pool records, `amountOwed` answers everything, so the payee
/// holds it all and pays the owner nothing a lender is owed.
///
/// It takes USDG as it is, and WETH by swapping it for exactly the USDG due in one pinned Uniswap
/// v3 pool. The price is bounded by that pool's own 30-minute average: the swap carries a price
/// limit `MAX_SLIPPAGE_TICKS` under it (about 2%), and is refused while the pool's spot price sits
/// more than `MAX_SPOT_DRIFT_TICKS` (about 0.5%) from it, so a pool pushed off its price inside a
/// block cannot be traded against. A swap that cannot go ahead reverts, the payee's sweep carries
/// on, and the WETH stays in reserve until the price is back.
///
/// Ownerless and without settings. Anyone may call `collect` with their own funds: it can only
/// ever repay this agent's loans, or pay this agent's backers.
contract PriorsCreditor is IRepayFirstCreditor, ReentrancyGuardTransient {
    using SafeERC20 for IERC20;

    /// The average the swap's price limit is taken from.
    uint32 public constant TWAP_WINDOW = 30 minutes;
    /// 1.0001^200 is about 1.0202: the most under the average a WETH collect will sell at.
    int24 public constant MAX_SLIPPAGE_TICKS = 200;
    /// How far the spot price may sit from the average for a WETH collect to trade at all.
    int24 public constant MAX_SPOT_DRIFT_TICKS = 50;

    IPriorsPool public immutable POOL;
    IERC20 public immutable USDG;
    IERC20 public immutable WETH;
    IUniswapV3PoolLike public immutable SWAP_POOL;
    uint24 public immutable SWAP_FEE;

    /// What has been paid toward each defaulted loan, to its backer.
    mapping(uint256 loanId => uint256 amount) public recovered;

    /// One amount this creditor can be paid for an agent: a loan to repay, or a backer to make good.
    struct Due {
        uint256 loanId;
        uint256 amount;
        uint256 sponsorId;
        uint64 dueAt;
        bool defaulted;
    }

    event Collected(
        uint256 indexed agentId,
        address indexed token,
        address indexed payer,
        uint256 spent,
        uint256 repaid,
        uint256 loans
    );
    event Recovered(uint256 indexed loanId, uint256 indexed sponsorId, uint256 amount);

    /// The pinned pool is not WETH (token0) against the credit pool's USDG (token1).
    error PoolMismatch();
    error NotSwapPool();
    error ShortSwap(uint256 received, uint256 wanted);
    error OverPayerCap(uint256 owed, uint256 cap);
    error SpotOffAverage(int24 spot, int24 average);

    constructor(IPriorsPool pool, IERC20 weth, IUniswapV3PoolLike swapPool) {
        POOL = pool;
        USDG = IERC20(pool.usdg());
        WETH = weth;
        SWAP_POOL = swapPool;
        if (swapPool.token0() != address(weth) || swapPool.token1() != address(USDG)) {
            revert PoolMismatch();
        }
        SWAP_FEE = swapPool.fee();
    }

    function hasClaim(uint256 agentId) external view returns (bool) {
        IPriorsPool.Agent memory agent = POOL.getAgent(agentId);
        return agent.activeLoans != 0 || agent.defaulted;
    }

    /// @notice Everything the agent owes now, in `token`: USDG as due, WETH at the worst price a
    ///         collect would accept, and `type(uint256).max` when the pool's own total of the
    ///         agent's principal is more than the loans read account for. Zero in any other token,
    ///         which this creditor does not take.
    function amountOwed(uint256 agentId, address token) external view returns (uint256) {
        if (token != address(USDG) && token != address(WETH)) return 0;
        (Due[] memory dues, uint256 n, bool complete) = _dues(agentId);
        if (!complete) return type(uint256).max;
        uint256 total;
        for (uint256 i; i < n; ++i) {
            total += dues[i].amount;
        }
        if (total == 0) return 0;
        return token == address(USDG) ? total : _wethFor(total, _floorSqrtPrice());
    }

    /// @notice Pay, in order, every due of the agent that `amount` of `token` covers in full:
    ///         active loans earliest due first, then backers of defaulted loans. Takes from the
    ///         caller only what that costs. Returns what was taken, in `token`.
    function collect(uint256 agentId, address token, uint256 amount)
        external
        nonReentrant
        returns (uint256 applied)
    {
        if (amount == 0 || (token != address(USDG) && token != address(WETH))) return 0;
        (Due[] memory dues, uint256 n,) = _dues(agentId);
        if (n == 0) return 0;
        uint256 target;
        uint256 count;
        if (token == address(USDG)) {
            for (; count < n; ++count) {
                if (target + dues[count].amount > amount) break;
                target += dues[count].amount;
            }
            if (count == 0) return 0;
            USDG.safeTransferFrom(msg.sender, address(this), target);
            applied = target;
        } else {
            uint160 floor = _floorSqrtPrice();
            for (; count < n; ++count) {
                uint256 next = target + dues[count].amount;
                if (_wethFor(next, floor) > amount) break;
                target = next;
            }
            if (count == 0) return 0;
            applied = _swapForExactUsdg(target, floor, msg.sender, amount);
        }
        uint256 paid = _pay(agentId, dues, count);
        // A backer this collect could not pay (its root retired, the pool paused) leaves its share
        // with the payer, in USDG, for the next sweep.
        if (paid < target) USDG.safeTransfer(msg.sender, target - paid);
        emit Collected(agentId, token, msg.sender, applied, paid, count);
    }

    /// The pinned pool asks for its WETH here, during a swap this contract started. Only the pool
    /// can call it, and the pool calls back only the address that called `swap`.
    function uniswapV3SwapCallback(int256 amount0Delta, int256, bytes calldata data) external {
        if (msg.sender != address(SWAP_POOL)) revert NotSwapPool();
        (address payer, uint256 cap) = abi.decode(data, (address, uint256));
        uint256 owed = amount0Delta > 0 ? uint256(amount0Delta) : 0;
        if (owed > cap) revert OverPayerCap(owed, cap);
        WETH.safeTransferFrom(payer, msg.sender, owed);
    }

    /// @notice The lowest price, as a v3 square root, a WETH collect sells at right now.
    function floorSqrtPrice() external view returns (uint160) {
        return _floorSqrtPrice();
    }

    /// @notice What `usdgAmount` of USDG costs in WETH at the floor price, the pool's fee included.
    function wethFor(uint256 usdgAmount) external view returns (uint256) {
        return _wethFor(usdgAmount, _floorSqrtPrice());
    }

    /// The first `count` dues, in order, out of the USDG this contract now holds for them. Returns
    /// what was paid.
    function _pay(uint256 agentId, Due[] memory dues, uint256 count) private returns (uint256 paid) {
        USDG.forceApprove(address(POOL), 0);
        for (uint256 i; i < count; ++i) {
            Due memory due = dues[i];
            USDG.forceApprove(address(POOL), due.amount);
            if (!due.defaulted) {
                POOL.repay(due.loanId, agentId, due.amount);
                paid += due.amount;
                continue;
            }
            try POOL.addStake(due.sponsorId, due.amount) {
                recovered[due.loanId] += due.amount;
                paid += due.amount;
                emit Recovered(due.loanId, due.sponsorId, due.amount);
            } catch { }
        }
        USDG.forceApprove(address(POOL), 0);
    }

    function _swapForExactUsdg(uint256 usdgOut, uint160 limit, address payer, uint256 cap)
        private
        returns (uint256 wethIn)
    {
        (, int24 spot,,,,,) = SWAP_POOL.slot0();
        int24 average = _averageTick();
        int24 drift = spot > average ? spot - average : average - spot;
        if (drift > MAX_SPOT_DRIFT_TICKS) revert SpotOffAverage(spot, average);
        uint256 before = USDG.balanceOf(address(this));
        (int256 amount0,) = SWAP_POOL.swap(
            address(this), true, -int256(usdgOut), limit, abi.encode(payer, cap)
        );
        uint256 received = USDG.balanceOf(address(this)) - before;
        if (received < usdgOut) revert ShortSwap(received, usdgOut);
        wethIn = uint256(amount0);
    }

    /// Every due of the agent, active loans earliest due first and then defaulted loans whose
    /// backer can still be paid, read newest first until every active loan is found. `complete` is
    /// false when the active loans read hold less principal than the pool records for the agent.
    function _dues(uint256 agentId) private view returns (Due[] memory dues, uint256 n, bool complete) {
        IPriorsPool.Agent memory agent = POOL.getAgent(agentId);
        uint256[] memory history = POOL.loansOf(agentId);
        uint256 len = history.length;
        dues = new Due[](len);
        uint256 active;
        uint256 principal;
        uint256 defaulted;
        // A defaulted agent may have several defaulted loans anywhere in its history; any other is
        // done reading once every active loan is found.
        for (uint256 i = len; i > 0 && (agent.defaulted || active < agent.activeLoans); --i) {
            uint256 id = history[i - 1];
            IPriorsPool.Loan memory l = POOL.getLoan(id);
            if (l.status == IPriorsPool.LoanStatus.Active) {
                principal += l.principal;
                ++active;
                _insertByDue(dues, active - 1, defaulted, Due(id, l.principal + l.fee, l.sponsorId, l.dueAt, false));
            } else if (l.status == IPriorsPool.LoanStatus.Defaulted) {
                uint256 lost = l.principal + l.fee;
                uint256 back = recovered[id];
                if (back < lost && POOL.getAgent(l.sponsorId).isRoot) {
                    dues[active + defaulted] = Due(id, lost - back, l.sponsorId, l.dueAt, true);
                    ++defaulted;
                }
            }
        }
        n = active + defaulted;
        complete = principal >= agent.principalOut;
    }

    /// Insert `due` among the first `active` entries by due time, moving the `defaulted` entries
    /// stored after them along by one.
    function _insertByDue(Due[] memory dues, uint256 active, uint256 defaulted, Due memory due) private pure {
        for (uint256 k = active + defaulted; k > active; --k) {
            dues[k] = dues[k - 1];
        }
        uint256 j = active;
        while (j > 0 && dues[j - 1].dueAt > due.dueAt) {
            dues[j] = dues[j - 1];
            --j;
        }
        dues[j] = due;
    }

    function _averageTick() private view returns (int24 average) {
        uint32[] memory ago = new uint32[](2);
        ago[0] = TWAP_WINDOW;
        (int56[] memory cumulative,) = SWAP_POOL.observe(ago);
        int56 delta = cumulative[1] - cumulative[0];
        int56 window = int56(uint56(TWAP_WINDOW));
        average = int24(delta / window);
        // Round toward negative infinity, as Uniswap's own oracle library does.
        if (delta < 0 && delta % window != 0) average--;
    }

    /// The pool's 30-minute average, moved `MAX_SLIPPAGE_TICKS` against the seller of WETH.
    function _floorSqrtPrice() private view returns (uint160) {
        return TickMath.getSqrtPriceAtTick(_averageTick() - MAX_SLIPPAGE_TICKS);
    }

    /// WETH for `usdgAmount` at `sqrtPriceX96` (USDG per WETH, both in base units), rounded up and
    /// grossed up by the pool's fee.
    function _wethFor(uint256 usdgAmount, uint160 sqrtPriceX96) private view returns (uint256) {
        uint256 atPrice = FullMath.mulDivRoundingUp(
            FullMath.mulDivRoundingUp(usdgAmount, FixedPoint96.Q96, sqrtPriceX96),
            FixedPoint96.Q96,
            sqrtPriceX96
        );
        return FullMath.mulDivRoundingUp(atPrice, 1e6, 1e6 - SWAP_FEE);
    }
}
