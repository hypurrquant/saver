// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

/// @title WithdrawalQueueLib
/// @notice Library for managing withdrawal requests with timelock
/// @dev Shares are locked at request time, assets calculated at claim time
library WithdrawalQueueLib {
    using SafeERC20 for IERC20;

    // ============ Constants ============

    uint256 internal constant DEFAULT_WITHDRAWAL_DELAY = 24 hours;
    uint256 internal constant MIN_WITHDRAWAL_DELAY = 0; // Allow instant for emergencies
    uint256 internal constant MAX_WITHDRAWAL_DELAY = 7 days;

    // ============ Structs ============

    struct WithdrawalRequest {
        address user;           // Request owner
        uint256 shares;         // Locked shares (NOT burned)
        uint256 requestedAt;    // Request timestamp
        bool ready;             // Whether funds are ready (Admin marked)
        bool claimed;           // Whether claimed
    }

    struct QueueState {
        mapping(uint256 => WithdrawalRequest) requests;
        mapping(address => uint256[]) userRequests;  // User's request IDs
        uint256 nextRequestId;
        uint256 totalLockedShares;    // Total shares locked for withdrawal
        uint256 withdrawalDelay;      // Configurable timelock duration
    }

    // ============ Events ============

    event WithdrawalQueued(
        uint256 indexed requestId,
        address indexed user,
        uint256 shares,
        uint256 claimableAt
    );

    event WithdrawalReady(uint256 indexed requestId);

    event WithdrawalClaimed(
        uint256 indexed requestId,
        address indexed user,
        uint256 shares,
        uint256 assets
    );

    event WithdrawalCancelled(
        uint256 indexed requestId,
        address indexed user,
        uint256 shares
    );

    // ============ Queue Functions ============

    /// @notice Enqueue a new withdrawal request
    /// @param state Queue state
    /// @param user User address
    /// @param shares Shares to lock (will be transferred to vault)
    /// @return requestId New request ID
    function enqueue(
        QueueState storage state,
        address user,
        uint256 shares
    ) internal returns (uint256 requestId) {
        requestId = state.nextRequestId++;

        state.requests[requestId] = WithdrawalRequest({
            user: user,
            shares: shares,
            requestedAt: block.timestamp,
            ready: false,
            claimed: false
        });

        state.userRequests[user].push(requestId);
        state.totalLockedShares += shares;

        uint256 delay = state.withdrawalDelay > 0 ? state.withdrawalDelay : DEFAULT_WITHDRAWAL_DELAY;

        emit WithdrawalQueued(
            requestId,
            user,
            shares,
            block.timestamp + delay
        );
    }

    /// @notice Set withdrawal delay
    /// @param state Queue state
    /// @param newDelay New delay in seconds
    function setWithdrawalDelay(
        QueueState storage state,
        uint256 newDelay
    ) internal {
        require(newDelay <= MAX_WITHDRAWAL_DELAY, "Delay too long");
        state.withdrawalDelay = newDelay;
    }

    /// @notice Get current withdrawal delay
    function getWithdrawalDelay(
        QueueState storage state
    ) internal view returns (uint256) {
        return state.withdrawalDelay > 0 ? state.withdrawalDelay : DEFAULT_WITHDRAWAL_DELAY;
    }

    /// @notice Mark withdrawal as ready (Admin only)
    /// @param state Queue state
    /// @param requestId Request ID
    function markReady(
        QueueState storage state,
        uint256 requestId
    ) internal {
        WithdrawalRequest storage request = state.requests[requestId];

        require(request.user != address(0), "Request not found");
        require(!request.claimed, "Already claimed");
        require(!request.ready, "Already ready");

        request.ready = true;

        emit WithdrawalReady(requestId);
    }

    /// @notice Process claim - updates state and returns shares
    /// @param state Queue state
    /// @param requestId Request ID
    /// @param caller Caller address (must be request owner)
    /// @param skipTimelock Whether to skip timelock check (for emergency)
    /// @return shares Shares to burn
    function processClaim(
        QueueState storage state,
        uint256 requestId,
        address caller,
        bool skipTimelock
    ) internal returns (uint256 shares) {
        WithdrawalRequest storage request = state.requests[requestId];

        require(request.user == caller, "Not request owner");
        require(!request.claimed, "Already claimed");
        require(request.ready, "Not ready");

        if (!skipTimelock) {
            uint256 delay = state.withdrawalDelay > 0 ? state.withdrawalDelay : DEFAULT_WITHDRAWAL_DELAY;
            require(
                block.timestamp >= request.requestedAt + delay,
                "Timelock not expired"
            );
        }

        shares = request.shares;
        request.claimed = true;
        state.totalLockedShares -= shares;
    }

    /// @notice Process emergency claim by admin - no owner check
    /// @param state Queue state
    /// @param requestId Request ID
    /// @return user User to receive funds
    /// @return shares Shares to burn
    function processEmergencyClaim(
        QueueState storage state,
        uint256 requestId
    ) internal returns (address user, uint256 shares) {
        WithdrawalRequest storage request = state.requests[requestId];

        require(request.user != address(0), "Request not found");
        require(!request.claimed, "Already claimed");

        user = request.user;
        shares = request.shares;
        request.claimed = true;
        request.ready = true; // Mark as ready if not already
        state.totalLockedShares -= shares;
    }

    /// @notice Cancel a withdrawal request (returns shares)
    /// @param state Queue state
    /// @param requestId Request ID
    /// @param caller Caller address
    /// @return shares Shares to return to user
    function cancel(
        QueueState storage state,
        uint256 requestId,
        address caller
    ) internal returns (uint256 shares) {
        WithdrawalRequest storage request = state.requests[requestId];

        require(request.user == caller, "Not request owner");
        require(!request.claimed, "Already claimed");
        require(!request.ready, "Already ready, cannot cancel");

        shares = request.shares;

        // Mark as claimed to prevent reuse
        request.claimed = true;
        state.totalLockedShares -= shares;

        emit WithdrawalCancelled(requestId, caller, shares);
    }

    // ============ Query Functions ============

    /// @notice Get withdrawal request
    function getRequest(
        QueueState storage state,
        uint256 requestId
    ) internal view returns (WithdrawalRequest memory) {
        return state.requests[requestId];
    }

    /// @notice Check if request is claimable
    function isClaimable(
        QueueState storage state,
        uint256 requestId
    ) internal view returns (bool) {
        WithdrawalRequest memory request = state.requests[requestId];
        uint256 delay = state.withdrawalDelay > 0 ? state.withdrawalDelay : DEFAULT_WITHDRAWAL_DELAY;

        return !request.claimed &&
               request.ready &&
               block.timestamp >= request.requestedAt + delay;
    }

    /// @notice Check if timelock has expired (but may not be ready)
    function isTimelockExpired(
        QueueState storage state,
        uint256 requestId
    ) internal view returns (bool) {
        WithdrawalRequest memory request = state.requests[requestId];
        uint256 delay = state.withdrawalDelay > 0 ? state.withdrawalDelay : DEFAULT_WITHDRAWAL_DELAY;

        return block.timestamp >= request.requestedAt + delay;
    }

    /// @notice Get total locked shares
    function getTotalLockedShares(
        QueueState storage state
    ) internal view returns (uint256) {
        return state.totalLockedShares;
    }

    /// @notice Get time until claimable
    function getTimeUntilClaimable(
        QueueState storage state,
        uint256 requestId
    ) internal view returns (uint256) {
        WithdrawalRequest memory request = state.requests[requestId];
        uint256 delay = state.withdrawalDelay > 0 ? state.withdrawalDelay : DEFAULT_WITHDRAWAL_DELAY;

        uint256 claimableAt = request.requestedAt + delay;
        if (block.timestamp >= claimableAt) {
            return 0;
        }
        return claimableAt - block.timestamp;
    }

    /// @notice Get user's withdrawal request IDs
    function getUserRequests(
        QueueState storage state,
        address user
    ) internal view returns (uint256[] memory) {
        return state.userRequests[user];
    }

    /// @notice Get total withdrawal request count
    function getRequestCount(
        QueueState storage state
    ) internal view returns (uint256) {
        return state.nextRequestId;
    }
}
