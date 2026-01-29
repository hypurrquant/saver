// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {OrderLib} from "../libraries/OrderLib.sol";

/// @title PendingOrderTrackerLib
/// @notice Internal library for tracking pending orders within Vault
/// @dev Storage struct lives in Vault, library operates on it
library PendingOrderTrackerLib {
    // ============ Structs ============

    struct TrackerState {
        mapping(bytes16 => OrderLib.PendingOrder) orders;
        bytes16[] pendingCloids;
        PositionSnapshot lastSnapshot;
    }

    struct PositionSnapshot {
        uint256 shortSize;   // Last known Short Perp size
        uint256 longSize;    // Last known Long Spot size
        uint256 timestamp;   // When snapshot was taken
    }

    // ============ Events ============

    event OrderTracked(bytes16 indexed cloid, OrderLib.OrderType orderType, uint256 expectedValue);
    event OrderConfirmed(bytes16 indexed cloid, uint256 actualValue);
    event OrderFailed(bytes16 indexed cloid, string reason);
    event OrderExpired(bytes16 indexed cloid);

    // ============ Tracking Functions ============

    /// @notice Track a new pending order
    function trackOrder(
        TrackerState storage state,
        bytes16 cloid,
        OrderLib.OrderType orderType,
        uint32 asset,
        uint64 expectedSize,
        uint64 expectedPrice
    ) internal {
        require(state.orders[cloid].submittedAt == 0, "Order already tracked");

        OrderLib.PendingOrder memory order = OrderLib.PendingOrder({
            cloid: cloid,
            orderType: orderType,
            asset: asset,
            expectedSize: expectedSize,
            expectedPrice: expectedPrice,
            submittedAt: block.timestamp,
            retryCount: 0,
            status: OrderLib.OrderStatus.PENDING
        });

        state.orders[cloid] = order;
        state.pendingCloids.push(cloid);

        emit OrderTracked(cloid, orderType, OrderLib.getExpectedValue(order));
    }

    /// @notice Track order only if not already confirmed
    /// @dev Use this when CoreWriterLib returns immediate confirmation
    function trackIfPending(
        TrackerState storage state,
        bytes16 cloid,
        OrderLib.OrderType orderType,
        uint32 asset,
        uint64 expectedSize,
        uint64 expectedPrice,
        bool alreadyConfirmed
    ) internal {
        if (alreadyConfirmed) {
            // Store as confirmed for record keeping
            state.orders[cloid] = OrderLib.PendingOrder({
                cloid: cloid,
                orderType: orderType,
                asset: asset,
                expectedSize: expectedSize,
                expectedPrice: expectedPrice,
                submittedAt: block.timestamp,
                retryCount: 0,
                status: OrderLib.OrderStatus.CONFIRMED
            });
            emit OrderConfirmed(cloid, OrderLib.getExpectedValue(state.orders[cloid]));
            return;
        }

        trackOrder(state, cloid, orderType, asset, expectedSize, expectedPrice);
    }

    /// @notice Mark an order as confirmed
    function confirmOrder(
        TrackerState storage state,
        bytes16 cloid
    ) internal {
        require(state.orders[cloid].submittedAt != 0, "Order not found");
        require(state.orders[cloid].status == OrderLib.OrderStatus.PENDING, "Not pending");

        state.orders[cloid].status = OrderLib.OrderStatus.CONFIRMED;
        _removeFromPending(state, cloid);

        emit OrderConfirmed(cloid, OrderLib.getExpectedValue(state.orders[cloid]));
    }

    /// @notice Mark an order as failed
    function markFailed(
        TrackerState storage state,
        bytes16 cloid,
        string memory reason
    ) internal {
        require(state.orders[cloid].submittedAt != 0, "Order not found");
        require(state.orders[cloid].status == OrderLib.OrderStatus.PENDING, "Not pending");

        state.orders[cloid].status = OrderLib.OrderStatus.FAILED;
        _removeFromPending(state, cloid);

        emit OrderFailed(cloid, reason);
    }

    /// @notice Mark an order as expired
    function markExpired(
        TrackerState storage state,
        bytes16 cloid
    ) internal {
        require(state.orders[cloid].submittedAt != 0, "Order not found");
        require(state.orders[cloid].status == OrderLib.OrderStatus.PENDING, "Not pending");

        state.orders[cloid].status = OrderLib.OrderStatus.EXPIRED;
        _removeFromPending(state, cloid);

        emit OrderExpired(cloid);
    }

    // ============ Sync Functions ============

    /// @notice Sync pending orders with actual position state
    /// @dev Called by Keeper - does NOT blindly clear all pending
    function syncWithPosition(
        TrackerState storage state,
        uint256 actualShortSize,
        uint256 actualLongSize
    ) internal {
        PositionSnapshot memory last = state.lastSnapshot;

        // Calculate position changes since last sync
        int256 shortDelta = int256(actualShortSize) - int256(last.shortSize);
        int256 longDelta = int256(actualLongSize) - int256(last.longSize);

        // Process pending orders based on position changes
        uint256 length = state.pendingCloids.length;

        // Iterate backwards to safely remove
        for (uint256 i = length; i > 0; i--) {
            bytes16 cloid = state.pendingCloids[i - 1];
            OrderLib.PendingOrder storage order = state.orders[cloid];

            if (order.status != OrderLib.OrderStatus.PENDING) continue;

            // Check if order is expired
            if (OrderLib.isExpired(order)) {
                markExpired(state, cloid);
                continue;
            }

            // Check if position change matches expected order
            bool shouldConfirm = _checkPositionChange(
                order,
                shortDelta,
                longDelta
            );

            if (shouldConfirm) {
                confirmOrder(state, cloid);
                // Reduce deltas by confirmed amount
                if (OrderLib.isShortOrder(order.orderType)) {
                    shortDelta -= _getExpectedDelta(order);
                } else {
                    longDelta -= _getExpectedDelta(order);
                }
            }
        }

        // Update snapshot
        state.lastSnapshot = PositionSnapshot({
            shortSize: actualShortSize,
            longSize: actualLongSize,
            timestamp: block.timestamp
        });
    }

    /// @notice Check if position change matches order expectation
    function _checkPositionChange(
        OrderLib.PendingOrder memory order,
        int256 shortDelta,
        int256 longDelta
    ) private pure returns (bool) {
        int256 expectedChange = int256(uint256(order.expectedSize));
        // Allow 5% tolerance for partial fills
        int256 tolerance = expectedChange / 20;

        if (OrderLib.isShortOrder(order.orderType)) {
            if (order.orderType == OrderLib.OrderType.OPEN_SHORT) {
                // Short opened = positive short delta
                return shortDelta >= expectedChange - tolerance;
            } else if (order.orderType == OrderLib.OrderType.CLOSE_SHORT) {
                // Short closed = negative short delta
                return shortDelta <= -(expectedChange - tolerance);
            }
        } else {
            if (order.orderType == OrderLib.OrderType.OPEN_LONG) {
                // Long opened = positive long delta
                return longDelta >= expectedChange - tolerance;
            } else if (order.orderType == OrderLib.OrderType.CLOSE_LONG) {
                // Long closed = negative long delta
                return longDelta <= -(expectedChange - tolerance);
            }
        }

        return false;
    }

    /// @notice Get expected delta for an order
    function _getExpectedDelta(OrderLib.PendingOrder memory order) private pure returns (int256) {
        int256 size = int256(uint256(order.expectedSize));

        if (order.orderType == OrderLib.OrderType.CLOSE_SHORT ||
            order.orderType == OrderLib.OrderType.CLOSE_LONG) {
            return -size;
        }
        return size;
    }

    // ============ Query Functions ============

    /// @notice Get total pending value for NAV calculation
    /// @dev expectedPrice는 oracle/spot 가격 기준이며, 실제 주문의 limit 가격
    ///      (slippage 적용)과 다를 수 있습니다. 이로 인해 pending value는
    ///      보수적 추정치이며, 체결 시 약간의 오차가 발생할 수 있습니다.
    function getPendingValue(
        TrackerState storage state
    ) internal view returns (uint256 total) {
        uint256 length = state.pendingCloids.length;

        for (uint256 i = 0; i < length; i++) {
            OrderLib.PendingOrder memory order = state.orders[state.pendingCloids[i]];
            if (order.status == OrderLib.OrderStatus.PENDING) {
                total += OrderLib.getExpectedValue(order);
            }
        }
    }

    /// @notice Check if there are any pending orders
    function hasPendingOrders(
        TrackerState storage state
    ) internal view returns (bool) {
        return state.pendingCloids.length > 0;
    }

    /// @notice Get count of pending orders
    function getPendingCount(
        TrackerState storage state
    ) internal view returns (uint256) {
        return state.pendingCloids.length;
    }

    /// @notice Get all pending cloids
    function getPendingCloids(
        TrackerState storage state
    ) internal view returns (bytes16[] memory) {
        return state.pendingCloids;
    }

    /// @notice Get order by cloid
    function getOrder(
        TrackerState storage state,
        bytes16 cloid
    ) internal view returns (OrderLib.PendingOrder memory) {
        return state.orders[cloid];
    }

    /// @notice Get expired orders
    function getExpiredOrders(
        TrackerState storage state
    ) internal view returns (bytes16[] memory expired) {
        uint256 count = 0;
        uint256 length = state.pendingCloids.length;

        // First pass: count expired
        for (uint256 i = 0; i < length; i++) {
            if (OrderLib.isExpired(state.orders[state.pendingCloids[i]])) {
                count++;
            }
        }

        // Second pass: collect expired
        expired = new bytes16[](count);
        uint256 idx = 0;
        for (uint256 i = 0; i < length; i++) {
            if (OrderLib.isExpired(state.orders[state.pendingCloids[i]])) {
                expired[idx++] = state.pendingCloids[i];
            }
        }
    }

    // ============ Internal Functions ============

    /// @notice Remove a cloid from pending array
    function _removeFromPending(
        TrackerState storage state,
        bytes16 cloid
    ) private {
        uint256 length = state.pendingCloids.length;

        for (uint256 i = 0; i < length; i++) {
            if (state.pendingCloids[i] == cloid) {
                // Swap with last and pop
                state.pendingCloids[i] = state.pendingCloids[length - 1];
                state.pendingCloids.pop();
                return;
            }
        }
    }
}
