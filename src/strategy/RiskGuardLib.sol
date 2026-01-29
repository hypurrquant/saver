// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IL1Read} from "../interfaces/IL1Read.sol";

/// @title RiskGuardLib
/// @notice Risk management checks for delta-neutral strategy
library RiskGuardLib {
    // ============ Constants ============

    /// @notice Maximum allowed oracle/mark price divergence (1%)
    uint256 internal constant MAX_PRICE_DIVERGENCE_BPS = 100;

    /// @notice Minimum health buffer required ($100 in 1e6)
    uint256 internal constant MIN_HEALTH_BUFFER = 100e6;

    /// @notice Maximum delta imbalance allowed (3%)
    uint256 internal constant MAX_DELTA_IMBALANCE_BPS = 300;

    uint256 internal constant BPS_DENOMINATOR = 10000;

    // ============ Price Checks ============

    /// @notice Check if oracle and mark prices are within acceptable range
    /// @param l1Read L1Read adapter
    /// @param asset Asset index
    /// @return valid True if price divergence is acceptable
    function checkPriceDivergence(
        IL1Read l1Read,
        uint32 asset
    ) internal view returns (bool valid) {
        uint64 oracle = l1Read.oraclePx(asset);
        uint64 mark = l1Read.markPx(asset);

        if (oracle == 0 || mark == 0) return false;

        uint256 diff = oracle > mark
            ? uint256(oracle - mark)
            : uint256(mark - oracle);

        uint256 divergenceBps = (diff * BPS_DENOMINATOR) / uint256(oracle);
        return divergenceBps <= MAX_PRICE_DIVERGENCE_BPS;
    }

    /// @notice Check if oracle and mark prices are within custom threshold
    function checkPriceDivergenceWithThreshold(
        IL1Read l1Read,
        uint32 asset,
        uint256 thresholdBps
    ) internal view returns (bool valid) {
        uint64 oracle = l1Read.oraclePx(asset);
        uint64 mark = l1Read.markPx(asset);

        if (oracle == 0 || mark == 0) return false;

        uint256 diff = oracle > mark
            ? uint256(oracle - mark)
            : uint256(mark - oracle);

        uint256 divergenceBps = (diff * BPS_DENOMINATOR) / uint256(oracle);
        return divergenceBps <= thresholdBps;
    }

    // ============ Health Checks ============

    /// @notice Check if account has sufficient health buffer
    /// @param l1Read L1Read adapter
    /// @param account Account address
    /// @return valid True if health buffer is sufficient
    function checkHealthBuffer(
        IL1Read l1Read,
        address account
    ) internal view returns (bool valid) {
        IL1Read.MarginSummary memory margin = l1Read.accountMarginSummary(account);

        // withdrawable can be negative
        return margin.withdrawable >= int64(int256(MIN_HEALTH_BUFFER));
    }

    /// @notice Check if account has sufficient health buffer with custom threshold
    function checkHealthBufferWithThreshold(
        IL1Read l1Read,
        address account,
        uint256 minBuffer
    ) internal view returns (bool valid) {
        IL1Read.MarginSummary memory margin = l1Read.accountMarginSummary(account);

        return margin.withdrawable >= int64(int256(minBuffer));
    }

    // ============ Combined Checks ============

    /// @notice Run all risk checks before position operation
    /// @param l1Read L1Read adapter
    /// @param asset Asset index
    /// @param account Account address
    /// @return valid True if all checks pass
    /// @return reason Failure reason if not valid
    function runPreTradeChecks(
        IL1Read l1Read,
        uint32 asset,
        address account
    ) internal view returns (bool valid, string memory reason) {
        if (!checkPriceDivergence(l1Read, asset)) {
            return (false, "Price divergence too high");
        }

        if (!checkHealthBuffer(l1Read, account)) {
            return (false, "Insufficient health buffer");
        }

        return (true, "");
    }

    /// @notice Check if position sizes are reasonably balanced
    /// @param shortSize Short position size (1e8)
    /// @param longSize Long position size (1e8)
    /// @return balanced True if delta is within acceptable range
    function checkDeltaBalance(
        uint256 shortSize,
        uint256 longSize
    ) internal pure returns (bool balanced) {
        if (shortSize == 0 && longSize == 0) return true;

        uint256 totalSize = shortSize + longSize;
        if (totalSize == 0) return true;

        int256 delta = int256(shortSize) - int256(longSize);
        uint256 absDelta = delta >= 0 ? uint256(delta) : uint256(-delta);

        uint256 deltaRatioBps = (absDelta * BPS_DENOMINATOR) / totalSize;
        return deltaRatioBps <= MAX_DELTA_IMBALANCE_BPS;
    }

    /// @notice Calculate delta ratio in basis points
    /// @param shortSize Short position size
    /// @param longSize Long position size
    /// @return deltaBps Delta ratio in BPS
    function getDeltaRatioBps(
        uint256 shortSize,
        uint256 longSize
    ) internal pure returns (uint256 deltaBps) {
        uint256 totalSize = shortSize + longSize;
        if (totalSize == 0) return 0;

        int256 delta = int256(shortSize) - int256(longSize);
        uint256 absDelta = delta >= 0 ? uint256(delta) : uint256(-delta);

        return (absDelta * BPS_DENOMINATOR) / totalSize;
    }
}
