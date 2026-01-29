// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title OrderLib
/// @notice Order-related types and utilities for pending order tracking
library OrderLib {
    // ============ Enums ============

    enum OrderType {
        OPEN_SHORT,     // Short Perp 오픈
        OPEN_LONG,      // Long Spot 오픈
        CLOSE_SHORT,    // Short Perp 클로즈
        CLOSE_LONG,     // Long Spot 클로즈
        REBALANCE_SHORT,// Short 리밸런스
        REBALANCE_LONG  // Long 리밸런스
    }

    enum OrderStatus {
        PENDING,        // 확인 대기 중
        CONFIRMED,      // 체결 확인됨
        FAILED,         // 실패 확인됨
        EXPIRED,        // 만료됨
        CANCELLED       // 취소됨
    }

    // ============ Structs ============

    struct PendingOrder {
        bytes16 cloid;           // Client Order ID
        OrderType orderType;     // 주문 타입
        uint32 asset;            // Asset index
        uint64 expectedSize;     // 예상 체결 사이즈 (1e8)
        uint64 expectedPrice;    // 예상 체결 가격 (oracle/spot 기준, 1e8)
                                 // NOTE: limit 가격이 아닌 oracle 가격 기준
                                 //       pending value 계산에 약간의 오차 있음
        uint256 submittedAt;     // 제출 타임스탬프
        uint256 retryCount;      // 재시도 횟수
        OrderStatus status;      // 현재 상태
    }

    struct OrderPair {
        bytes16 shortCloid;
        bytes16 longCloid;
        uint256 notional;
        uint256 submittedAt;
    }

    // ============ Constants ============

    uint256 internal constant MAX_ORDER_AGE = 5 minutes;
    uint256 internal constant MAX_RETRIES = 3;

    // ============ Functions ============

    /// @notice Check if an order is still pending
    function isPending(PendingOrder memory order) internal pure returns (bool) {
        return order.status == OrderStatus.PENDING;
    }

    /// @notice Check if an order has expired based on age
    function isExpired(PendingOrder memory order) internal view returns (bool) {
        return order.submittedAt > 0 &&
               block.timestamp > order.submittedAt + MAX_ORDER_AGE;
    }

    /// @notice Check if an order can be retried
    function canRetry(PendingOrder memory order) internal pure returns (bool) {
        return order.retryCount < MAX_RETRIES;
    }

    /// @notice Get expected value of an order (for NAV calculation)
    /// @dev value = size * price / 1e8 (result in 1e6 USD)
    function getExpectedValue(PendingOrder memory order) internal pure returns (uint256) {
        // size is 1e8, price is 1e8
        // value = (size * price) / 1e8 / 100 = USD in 1e6
        return (uint256(order.expectedSize) * uint256(order.expectedPrice)) / 1e10;
    }

    /// @notice Check if order type is for opening positions
    function isOpenOrder(OrderType orderType) internal pure returns (bool) {
        return orderType == OrderType.OPEN_SHORT || orderType == OrderType.OPEN_LONG;
    }

    /// @notice Check if order type is for closing positions
    function isCloseOrder(OrderType orderType) internal pure returns (bool) {
        return orderType == OrderType.CLOSE_SHORT || orderType == OrderType.CLOSE_LONG;
    }

    /// @notice Check if order type affects short position
    function isShortOrder(OrderType orderType) internal pure returns (bool) {
        return orderType == OrderType.OPEN_SHORT ||
               orderType == OrderType.CLOSE_SHORT ||
               orderType == OrderType.REBALANCE_SHORT;
    }

    /// @notice Check if order type affects long position
    function isLongOrder(OrderType orderType) internal pure returns (bool) {
        return orderType == OrderType.OPEN_LONG ||
               orderType == OrderType.CLOSE_LONG ||
               orderType == OrderType.REBALANCE_LONG;
    }

    /// @notice Generate a client order ID
    /// @param sender Address of the sender (typically the vault)
    /// @param nonce Unique nonce
    /// @return cloid 16-byte client order ID
    function generateCloid(
        address sender,
        uint256 nonce
    ) internal view returns (bytes16) {
        return bytes16(keccak256(abi.encodePacked(
            sender,
            nonce,
            block.timestamp,
            block.prevrandao
        )));
    }
}
