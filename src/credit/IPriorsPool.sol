// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

/// The part of Priors' `CreditPoolV2` (github.com/priors-agents/priors `src/CreditPoolV2.sol`,
/// live on 4663 at 0x281210097f0de7A8FB6F87310AF0f089c9C8DE21) that a creditor repaying an agent's
/// loans reads and calls. The structs mirror the pool's own field for field, because the pool
/// returns them whole and the ABI decodes by position.
interface IPriorsPool {
    enum LoanStatus {
        None,
        Active,
        Repaid,
        Defaulted
    }

    struct Agent {
        bool enrolled;
        bool isRoot;
        bool defaulted;
        bool frozen;
        bool importedFromV1;
        uint64 enrolledAt;
        uint64 lastBorrowAt;
        uint64 lastRepayAt;
        uint256 sponsor;
        uint256 delegatedIn;
        uint256 delegatedOut;
        uint256 principalOut;
        uint256 activeLoans;
        uint256 premiumBps;
        uint256 premiumCap;
        uint256 loansRepaid;
        uint256 volumeRepaid;
        uint256 feesPaid;
        uint256 recourseHonored;
        uint256 childrenDefaulted;
        uint256 qualifiedRepaid;
        uint256 dollarSecondsRepaid;
    }

    struct Loan {
        uint256 agentId;
        uint256 sponsorId;
        uint256 principal;
        uint256 fee;
        uint256 sponsorCut;
        uint256 reserveCut;
        uint256 premium;
        address owner;
        uint64 issuedAt;
        uint64 dueAt;
        uint64 defaultableAt;
        uint64 minScoreTerm;
        uint64 closedAt;
        LoanStatus status;
    }

    function usdg() external view returns (address);
    function pausedUntil() external view returns (uint64);
    function registry() external view returns (address);
    function getAgent(uint256 id) external view returns (Agent memory);
    function getLoan(uint256 loanId) external view returns (Loan memory);
    function loansOf(uint256 id) external view returns (uint256[] memory);

    /// Open to anyone. Pulls `principal + fee` of the loan from the caller.
    function repay(uint256 loanId, uint256 expectedAgentId, uint256 maxDue) external;

    /// Open to anyone, while the pool is not paused: stake added behind a root, which only the
    /// root's owner can ever take out. Pulls `assets` from the caller.
    function addStake(uint256 rootId, uint256 assets) external;
}
