// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title IStrategyExecutor
/// @notice Interface for the strategy executor contract
interface IStrategyExecutor {
    // ============ Structs ============

    struct PositionInfo {
        uint256 shortSize;
        uint256 longSize;
        int256 netDelta;
        uint256 deltaBps;
        uint256 strategyValue;
        bool hasPendingOrders;
    }

    struct DeltaStatus {
        bool isNeutral;
        int256 netDelta;
        uint256 shortSize;
        uint256 longSize;
        uint256 deltaRatioBps;
    }

    struct RebalanceInfo {
        bool needed;
        int256 netDelta;
        uint256 deltaBps;
        uint256 suggestedSize;
    }

    // ============ Events ============

    event PositionOpened(uint256 notional, bytes16 shortCloid, bytes16 longCloid);
    event PositionClosed(uint64 size, bytes16 shortCloid, bytes16 longCloid);
    event StateSynced(int256 netDelta, uint256 deltaRatioBps);
    event RebalanceExecuted(bytes16 cloid, uint256 size, bool isShort);
    event EmergencyRebalanceExecuted(uint256 size, bool isShort);
    event EmergencyCloseAllExecuted();

    // ============ Position Management ============

    /// @notice Open a delta-neutral position
    function openPosition(uint256 notional) external;

    /// @notice Close a delta-neutral position
    function closePosition(uint64 size) external;

    // ============ State Management ============

    /// @notice Sync pending orders with actual state
    function syncState() external;

    /// @notice Emergency close all positions
    function emergencyCloseAll() external;

    // ============ Rebalancing ============

    /// @notice Execute external rebalance (with bounty)
    function executeRebalance(
        uint32 asset,
        bool isBuy,
        uint64 limitPx,
        uint64 sz,
        bytes16 cloid
    ) external;

    /// @notice Emergency rebalance (no bounty)
    function emergencyRebalance() external;

    /// @notice Claim rebalance bounty
    function claimBounty(bytes16 cloid) external;

    // ============ View Functions ============

    /// @notice Get current position info
    function getPositionInfo() external view returns (PositionInfo memory);

    /// @notice Verify delta neutrality
    function verifyDelta() external view returns (DeltaStatus memory);

    /// @notice Check if rebalance is needed
    function checkRebalanceNeeded() external view returns (RebalanceInfo memory);

    /// @notice Get strategy value (for vault's totalAssets)
    function getStrategyValue() external view returns (uint256);

    /// @notice Get pending order value
    function getPendingValue() external view returns (uint256);

    /// @notice Check if there are pending orders
    function hasPendingOrders() external view returns (bool);
}
