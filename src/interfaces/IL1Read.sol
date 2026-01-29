// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title IL1Read
/// @notice Interface for HyperCore L1 Read Precompiles
/// @dev Precompile addresses: 0x0800 - 0x0812
///      Gas formula: 2000 + 65 * (input_len + output_len)
interface IL1Read {
    // ============ Structs ============

    /// @notice Perpetual position data
    struct Position {
        int64 sz;               // Size (negative = short, positive = long)
        uint64 entryPx;         // Entry price (1e8)
        int64 unrealizedPnl;    // Unrealized PnL (1e6)
        uint64 marginUsed;      // Margin used (1e6)
        uint64 liquidationPx;   // Liquidation price (1e8)
    }

    /// @notice Spot balance data
    struct SpotBalance {
        int64 balance;          // Token balance (1e8, can be negative if borrowed)
        int64 hold;             // Amount on hold for orders
    }

    /// @notice Account margin summary
    struct MarginSummary {
        uint64 accountValue;    // Total account value (1e6)
        uint64 totalMarginUsed; // Total margin used (1e6)
        uint64 totalNtlPos;     // Total notional position (1e6)
        int64 withdrawable;     // Withdrawable amount (1e6, can be negative)
    }

    // ============ Position Queries (0x0800) ============

    /// @notice Get perpetual position for an address
    /// @param user User address
    /// @param asset Asset index (0-224 for perps)
    /// @return position Position data
    function position(address user, uint32 asset) external view returns (Position memory);

    // ============ Balance Queries (0x0801) ============

    /// @notice Get spot token balance
    /// @param user User address
    /// @param tokenId Token ID (USDC=0, etc.)
    /// @return balance Spot balance data
    function spotBalance(address user, uint32 tokenId) external view returns (SpotBalance memory);

    // ============ Price Queries ============

    /// @notice Get mark price for perpetual (0x0802)
    /// @param asset Asset index
    /// @return price Mark price (1e8)
    function markPx(uint32 asset) external view returns (uint64);

    /// @notice Get oracle price for perpetual (0x0803)
    /// @param asset Asset index
    /// @return price Oracle price (1e8)
    function oraclePx(uint32 asset) external view returns (uint64);

    /// @notice Get spot price (0x0804)
    /// @param spotMarket Spot market index (asset + 10000)
    /// @return price Spot price (1e8)
    function spotPx(uint32 spotMarket) external view returns (uint64);

    // ============ Margin Queries (0x0805) ============

    /// @notice Get account margin summary
    /// @param user User address
    /// @return summary Margin summary data
    function accountMarginSummary(address user) external view returns (MarginSummary memory);
}
