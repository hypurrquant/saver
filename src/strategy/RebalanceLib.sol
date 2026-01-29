// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IL1Read} from "../interfaces/IL1Read.sol";
import {CoreWriterLib} from "../hypercore/CoreWriterLib.sol";
import {StateReconcilerLib} from "./StateReconcilerLib.sol";
import {DecimalMath} from "../libraries/DecimalMath.sol";

/// @title RebalanceLib
/// @notice Rebalancing logic with external bounty mechanism
library RebalanceLib {
    // ============ Constants ============

    uint256 internal constant BASE_BOUNTY = 10e6;           // $10 base bounty (1e6)
    uint256 internal constant BOUNTY_MULTIPLIER = 5e6;      // $5 per 1% imbalance
    uint256 internal constant MAX_BOUNTY = 100e6;           // $100 max bounty
    uint256 internal constant BOUNTY_CLAIM_WINDOW = 5 minutes;
    uint256 internal constant REBALANCE_THRESHOLD_BPS = 300; // 3%
    uint256 internal constant BPS_DENOMINATOR = 10000;

    // ============ Structs ============

    struct RebalanceConfig {
        uint256 thresholdBps;     // Delta threshold to trigger rebalance
        uint256 baseBounty;       // Base bounty amount
        uint256 bountyMultiplier; // Additional bounty per % imbalance
        uint256 maxBounty;        // Maximum bounty
        uint256 claimWindow;      // Time window to claim bounty
    }

    struct RebalanceState {
        IL1Read l1Read;
        uint32 perpAsset;
        uint32 spotMarket;
        uint32 spotToken;
        RebalanceConfig config;
    }

    struct RebalanceParams {
        uint32 asset;           // Asset to trade (perpAsset or spotMarket)
        bool isBuy;             // Buy or sell
        uint64 limitPx;         // Limit price
        uint64 sz;              // Size
        bytes16 cloid;          // Client order ID
    }

    struct PendingBounty {
        address executor;       // Who submitted the rebalance
        uint256 bountyAmount;   // Bounty to claim
        uint256 submittedAt;    // When submitted
        bytes16 cloid;          // Order cloid for verification
        bool claimed;           // Whether claimed
    }

    // ============ Events ============

    event RebalanceSubmitted(address indexed executor, bytes16 indexed cloid, uint256 size, uint256 bountyAmount);
    event RebalanceBountyClaimed(address indexed executor, bytes16 indexed cloid, uint256 bounty);
    event RebalanceBountyExpired(address indexed executor, bytes16 indexed cloid, uint256 bounty);
    event EmergencyRebalanceTriggered(int256 netDelta, uint256 deltaBps);

    // ============ Query Functions ============

    /// @notice Check if rebalance is needed
    function checkRebalanceNeeded(
        RebalanceState memory state
    ) internal view returns (
        bool needed,
        int256 netDelta,
        uint256 deltaBps,
        uint256 suggestedSize
    ) {
        StateReconcilerLib.ReconcilerState memory reconcilerState = StateReconcilerLib.ReconcilerState({
            l1Read: state.l1Read,
            perpAsset: state.perpAsset,
            spotMarket: state.spotMarket,
            spotToken: state.spotToken
        });

        StateReconcilerLib.DeltaStatus memory status = StateReconcilerLib.verifyDelta(reconcilerState);

        netDelta = status.netDelta;
        deltaBps = status.deltaRatioBps;
        needed = deltaBps > state.config.thresholdBps;
        suggestedSize = DecimalMath.abs(netDelta);
    }

    /// @notice Calculate bounty for a rebalance
    function calculateBounty(
        RebalanceState memory state,
        uint256 deltaBps
    ) internal pure returns (uint256 bounty) {
        if (deltaBps <= state.config.thresholdBps) {
            return 0;
        }

        // Base bounty + (imbalance% * multiplier)
        uint256 imbalancePercent = deltaBps / 100; // Convert BPS to percent
        bounty = state.config.baseBounty + (imbalancePercent * state.config.bountyMultiplier);

        if (bounty > state.config.maxBounty) {
            bounty = state.config.maxBounty;
        }
    }

    /// @notice Get default rebalance config
    function getDefaultConfig() internal pure returns (RebalanceConfig memory) {
        return RebalanceConfig({
            thresholdBps: REBALANCE_THRESHOLD_BPS,
            baseBounty: BASE_BOUNTY,
            bountyMultiplier: BOUNTY_MULTIPLIER,
            maxBounty: MAX_BOUNTY,
            claimWindow: BOUNTY_CLAIM_WINDOW
        });
    }

    // ============ Validation Functions ============

    /// @notice Validate that rebalance order reduces delta
    function validateRebalanceOrder(
        RebalanceState memory state,
        RebalanceParams memory params,
        int256 currentDelta
    ) internal pure returns (bool valid) {
        // Check asset is valid
        require(
            params.asset == state.perpAsset || params.asset == state.spotMarket,
            "Invalid asset"
        );

        // Check order direction reduces delta
        if (currentDelta > 0) {
            // Net short: need to reduce short (buy perp) or increase long (buy spot)
            if (params.asset == state.perpAsset) {
                // Perp: must buy to reduce short
                return params.isBuy;
            } else {
                // Spot: buying would increase delta further (wrong direction)
                return false;
            }
        } else if (currentDelta < 0) {
            // Net long: need to reduce long (sell spot) or increase short (sell perp)
            if (params.asset == state.spotMarket) {
                // Spot: must sell to reduce long
                return !params.isBuy;
            } else {
                // Perp: selling would increase delta further (wrong direction)
                return false;
            }
        }

        return false; // No rebalance needed if delta is 0
    }

    // ============ Execution Functions ============

    /// @notice Execute external rebalance (with bounty)
    /// @dev Caller must verify delta and track bounty externally
    function executeExternalRebalance(
        RebalanceState memory state,
        RebalanceParams memory params,
        uint256 /* nonce */
    ) internal returns (bool confirmed, uint256 bountyAmount) {
        // Get current delta
        (bool needed, int256 netDelta, uint256 deltaBps, ) = checkRebalanceNeeded(state);
        require(needed, "Rebalance not needed");

        // Validate order direction
        require(validateRebalanceOrder(state, params, netDelta), "Order increases delta");

        // Calculate bounty before execution
        bountyAmount = calculateBounty(state, deltaBps);

        // Execute order
        CoreWriterLib.VerificationType verifyType = params.asset == state.perpAsset
            ? CoreWriterLib.VerificationType.POSITION
            : CoreWriterLib.VerificationType.SPOT_BALANCE;

        // Use reduce only for perp closes
        bool reduceOnly = params.asset == state.perpAsset && params.isBuy;

        confirmed = CoreWriterLib.placeLimitOrder(
            state.l1Read,
            params.asset,
            params.isBuy,
            params.limitPx,
            params.sz,
            reduceOnly,
            params.cloid,
            verifyType
        );

        emit RebalanceSubmitted(msg.sender, params.cloid, params.sz, bountyAmount);
    }

    /// @notice Execute emergency rebalance (keeper only, no bounty)
    function executeEmergencyRebalance(
        RebalanceState memory state,
        uint256 nonce
    ) internal returns (StateReconcilerLib.ReconcileResult memory result) {
        StateReconcilerLib.ReconcilerState memory reconcilerState = StateReconcilerLib.ReconcilerState({
            l1Read: state.l1Read,
            perpAsset: state.perpAsset,
            spotMarket: state.spotMarket,
            spotToken: state.spotToken
        });

        StateReconcilerLib.DeltaStatus memory status = StateReconcilerLib.verifyDelta(reconcilerState);

        emit EmergencyRebalanceTriggered(status.netDelta, status.deltaRatioBps);

        result = StateReconcilerLib.reconcileDelta(reconcilerState, nonce);
    }

    // ============ Bounty Functions ============

    /// @notice Check if bounty can be claimed
    function canClaimBounty(
        PendingBounty memory bounty,
        bool orderConfirmed
    ) internal view returns (bool) {
        if (bounty.claimed) return false;
        if (!orderConfirmed) return false;
        if (block.timestamp > bounty.submittedAt + BOUNTY_CLAIM_WINDOW) return false;

        return true;
    }

    /// @notice Check if bounty has expired
    function isBountyExpired(
        PendingBounty memory bounty
    ) internal view returns (bool) {
        return !bounty.claimed &&
               block.timestamp > bounty.submittedAt + BOUNTY_CLAIM_WINDOW;
    }
}
