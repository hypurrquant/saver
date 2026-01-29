// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IL1Read} from "../interfaces/IL1Read.sol";
import {CoreWriterLib} from "../hypercore/CoreWriterLib.sol";
import {DecimalMath} from "../libraries/DecimalMath.sol";
import {OrderLib} from "../libraries/OrderLib.sol";

/// @title StateReconcilerLib
/// @notice Delta-based state verification and recovery
/// @dev Validates and reconciles position state based on overall delta
library StateReconcilerLib {
    // ============ Constants ============

    uint256 internal constant DELTA_WARNING_THRESHOLD = 300;   // 3%
    uint256 internal constant DELTA_CRITICAL_THRESHOLD = 1000; // 10%
    uint256 internal constant BPS_DENOMINATOR = 10000;

    // ============ Structs ============

    struct ReconcilerState {
        IL1Read l1Read;
        uint32 perpAsset;
        uint32 spotMarket;
        uint32 spotToken;
    }

    struct DeltaStatus {
        bool isNeutral;         // Delta within acceptable range
        int256 netDelta;        // Short - Long (positive = net short)
        uint256 shortSize;      // Actual Short Perp size (1e8)
        uint256 longSize;       // Actual Long Spot size (1e8)
        uint256 deltaRatioBps;  // Delta as percentage of total
    }

    struct ReconcileResult {
        bool adjusted;          // Whether adjustment was made
        uint256 adjustedSize;   // Size that was adjusted
        bool isShortAdjusted;   // True if short was adjusted
        bytes16 cloid;          // Client order ID of adjustment
        bool confirmed;         // Whether adjustment was confirmed
    }

    // ============ Events ============

    event DeltaChecked(int256 netDelta, uint256 deltaRatioBps);
    event DeltaWarning(int256 netDelta, uint256 deltaRatioBps);
    event DeltaCritical(int256 netDelta, uint256 deltaRatioBps);
    event DeltaReconciled(ReconcileResult result);
    event EmergencyCloseInitiated(uint256 shortSize, uint256 longSize);

    // ============ Query Functions ============

    /// @notice Get actual position sizes from L1Read
    function getActualPositions(
        ReconcilerState memory state
    ) internal view returns (uint256 shortSize, uint256 longSize) {
        // Get perp position (negative sz = short)
        IL1Read.Position memory perpPos = state.l1Read.position(address(this), state.perpAsset);
        shortSize = perpPos.sz < 0 ? uint256(uint64(-perpPos.sz)) : 0;

        // Get spot balance
        IL1Read.SpotBalance memory spotBal = state.l1Read.spotBalance(address(this), state.spotToken);
        longSize = spotBal.balance > 0 ? uint256(uint64(spotBal.balance)) : 0;
    }

    /// @notice Verify delta neutrality
    function verifyDelta(
        ReconcilerState memory state
    ) internal view returns (DeltaStatus memory status) {
        (uint256 shortSize, uint256 longSize) = getActualPositions(state);

        // netDelta = Short - Long (positive = net short, negative = net long)
        int256 netDelta = int256(shortSize) - int256(longSize);
        uint256 totalSize = shortSize + longSize;

        uint256 deltaRatioBps = 0;
        if (totalSize > 0) {
            deltaRatioBps = (DecimalMath.abs(netDelta) * BPS_DENOMINATOR) / totalSize;
        }

        status = DeltaStatus({
            isNeutral: deltaRatioBps <= DELTA_WARNING_THRESHOLD,
            netDelta: netDelta,
            shortSize: shortSize,
            longSize: longSize,
            deltaRatioBps: deltaRatioBps
        });
    }

    /// @notice Check if reconciliation is needed
    function needsReconciliation(
        ReconcilerState memory state
    ) internal view returns (bool needed, int256 netDelta) {
        (uint256 shortSize, uint256 longSize) = getActualPositions(state);
        netDelta = int256(shortSize) - int256(longSize);

        uint256 totalSize = shortSize + longSize;
        if (totalSize == 0) return (false, 0);

        uint256 deltaRatioBps = (DecimalMath.abs(netDelta) * BPS_DENOMINATOR) / totalSize;
        needed = deltaRatioBps > DELTA_CRITICAL_THRESHOLD;
    }

    // ============ Sync Functions ============

    /// @notice Sync state and emit appropriate events
    function syncAndCheck(
        ReconcilerState memory state
    ) internal returns (DeltaStatus memory status) {
        status = verifyDelta(state);

        emit DeltaChecked(status.netDelta, status.deltaRatioBps);

        if (status.deltaRatioBps > DELTA_CRITICAL_THRESHOLD) {
            emit DeltaCritical(status.netDelta, status.deltaRatioBps);
        } else if (status.deltaRatioBps > DELTA_WARNING_THRESHOLD) {
            emit DeltaWarning(status.netDelta, status.deltaRatioBps);
        }
    }

    // ============ Reconciliation Functions ============

    /// @notice Reconcile delta imbalance
    /// @param state Reconciler state
    /// @param nonce Nonce for cloid generation
    /// @return result Reconciliation result
    function reconcileDelta(
        ReconcilerState memory state,
        uint256 nonce
    ) internal returns (ReconcileResult memory result) {
        DeltaStatus memory status = verifyDelta(state);

        if (status.deltaRatioBps <= DELTA_WARNING_THRESHOLD) {
            // No reconciliation needed
            return result;
        }

        // Calculate adjustment needed
        uint256 adjustSize = DecimalMath.abs(status.netDelta);
        bytes16 cloid = OrderLib.generateCloid(address(this), nonce);

        uint64 price;
        bool confirmed;

        if (status.netDelta > 0) {
            // Net Short: close some short (Buy perp to reduce short)
            price = state.l1Read.oraclePx(state.perpAsset);
            uint64 buyPrice = DecimalMath.applySlippage(price, 50, true); // 0.5% slippage

            confirmed = CoreWriterLib.placeLimitOrder(
                state.l1Read,
                state.perpAsset,
                true,           // Buy
                buyPrice,
                uint64(adjustSize),
                true,           // Reduce only
                cloid,
                CoreWriterLib.VerificationType.POSITION
            );

            result = ReconcileResult({
                adjusted: true,
                adjustedSize: adjustSize,
                isShortAdjusted: true,
                cloid: cloid,
                confirmed: confirmed
            });
        } else {
            // Net Long: sell some spot
            price = state.l1Read.spotPx(state.spotMarket);
            uint64 sellPrice = DecimalMath.applySlippage(price, 50, false); // 0.5% slippage

            confirmed = CoreWriterLib.placeLimitOrder(
                state.l1Read,
                state.spotMarket,
                false,          // Sell
                sellPrice,
                uint64(adjustSize),
                false,          // Not reduce only for spot
                cloid,
                CoreWriterLib.VerificationType.SPOT_BALANCE
            );

            result = ReconcileResult({
                adjusted: true,
                adjustedSize: adjustSize,
                isShortAdjusted: false,
                cloid: cloid,
                confirmed: confirmed
            });
        }

        emit DeltaReconciled(result);
    }

    // ============ Emergency Functions ============

    /// @notice Emergency close all positions
    /// @param state Reconciler state
    /// @param nonce Nonce for cloid generation
    function emergencyCloseAll(
        ReconcilerState memory state,
        uint256 nonce
    ) internal {
        (uint256 shortSize, uint256 longSize) = getActualPositions(state);

        emit EmergencyCloseInitiated(shortSize, longSize);

        // Close short position (buy to cover)
        if (shortSize > 0) {
            uint64 price = state.l1Read.oraclePx(state.perpAsset);
            uint64 buyPrice = DecimalMath.applySlippage(price, 100, true); // 1% slippage for emergency

            bytes16 cloid = OrderLib.generateCloid(address(this), nonce);

            CoreWriterLib.placeLimitOrder(
                state.l1Read,
                state.perpAsset,
                true,           // Buy to close
                buyPrice,
                uint64(shortSize),
                true,           // Reduce only
                cloid,
                CoreWriterLib.VerificationType.POSITION
            );
        }

        // Close long position (sell spot)
        if (longSize > 0) {
            uint64 price = state.l1Read.spotPx(state.spotMarket);
            uint64 sellPrice = DecimalMath.applySlippage(price, 100, false); // 1% slippage for emergency

            bytes16 cloid = OrderLib.generateCloid(address(this), nonce + 1);

            CoreWriterLib.placeLimitOrder(
                state.l1Read,
                state.spotMarket,
                false,          // Sell
                sellPrice,
                uint64(longSize),
                false,
                cloid,
                CoreWriterLib.VerificationType.SPOT_BALANCE
            );
        }
    }
}
