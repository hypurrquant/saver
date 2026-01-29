// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IL1Read} from "../interfaces/IL1Read.sol";
import {CoreWriterLib} from "../hypercore/CoreWriterLib.sol";
import {RiskGuardLib} from "./RiskGuardLib.sol";
import {DecimalMath} from "../libraries/DecimalMath.sol";
import {OrderLib} from "../libraries/OrderLib.sol";

/// @title PositionLib
/// @notice Library for delta-neutral position management with 3x leverage
library PositionLib {
    // ============ Constants ============

    uint256 internal constant LEVERAGE_MULTIPLIER = 3;  // 3x leverage
    uint256 internal constant BPS_BASE = 10000;

    // ============ Structs ============

    struct PositionState {
        IL1Read l1Read;
        uint32 perpAsset;
        uint32 spotMarket;
        uint32 spotToken;
    }

    struct OpenParams {
        uint256 notional;       // Total notional to deploy
        uint64 maxSlippageBps;  // Max slippage in BPS (e.g., 50 = 0.5%)
        bool skipRiskCheck;     // Skip risk checks (for emergency)
    }

    struct CloseParams {
        uint64 size;            // Size to close (1e8)
        uint64 maxSlippageBps;  // Max slippage in BPS
    }

    struct OrderResult {
        bytes16 shortCloid;
        bytes16 longCloid;
        bool shortConfirmed;
        bool longConfirmed;
        uint64 size;
        uint64 perpPrice;
        uint64 spotPrice;
    }

    struct PositionInfo {
        uint256 shortSize;      // Short Perp size (1e8)
        uint256 longSize;       // Long Spot size (1e8)
        uint256 accountValue;   // Account value from marginSummary (1e6)
        uint256 spotValue;      // Spot token value (1e6)
        int256 unrealizedPnl;   // Unrealized PnL (1e6)
        int256 netDelta;        // Net Delta (Short - Long, positive = net short)
    }

    // ============ Events ============

    event PositionOpened(
        bytes16 indexed shortCloid,
        bytes16 indexed longCloid,
        uint256 notional,
        uint64 perpPrice,
        uint64 spotPrice
    );

    event PositionClosed(
        bytes16 indexed shortCloid,
        bytes16 indexed longCloid,
        uint64 size,
        uint256 usdcReleased
    );

    // ============ Position Functions ============

    /// @notice Open a delta-neutral position with 3x leverage
    /// @param state Position state reference
    /// @param params Open parameters
    /// @param nonce Current nonce for cloid generation
    /// @return result Order result with cloids and confirmation status
    function openPosition(
        PositionState memory state,
        OpenParams memory params,
        uint256 nonce
    ) internal returns (OrderResult memory result) {
        // 1. Risk checks
        if (!params.skipRiskCheck) {
            require(
                RiskGuardLib.checkPriceDivergence(state.l1Read, state.perpAsset),
                "Price divergence too high"
            );
            require(
                RiskGuardLib.checkHealthBuffer(state.l1Read, address(this)),
                "Insufficient health buffer"
            );
        }

        // 2. Calculate position size based on 3x leverage
        // Total funds = margin (X/3) + spot (X) = 4X/3
        // X = Total * 3/4 = notional * 3/4
        uint256 positionNotional = (params.notional * LEVERAGE_MULTIPLIER) / (LEVERAGE_MULTIPLIER + 1);

        // 3. Get prices
        uint64 perpPrice = state.l1Read.oraclePx(state.perpAsset);
        uint64 spotPrice = state.l1Read.spotPx(state.spotMarket);

        require(perpPrice > 0 && spotPrice > 0, "Invalid prices");

        result.perpPrice = perpPrice;
        result.spotPrice = spotPrice;

        // 4. Calculate size
        uint64 size = DecimalMath.usdToSize(positionNotional, perpPrice);
        result.size = size;

        // 5. Apply slippage for limit orders
        // NOTE: 실제 주문은 slippage 적용된 가격 사용
        //       pending tracking은 oracle 가격 사용
        uint64 shortPrice = DecimalMath.applySlippage(perpPrice, params.maxSlippageBps, false);  // Lower for sell
        uint64 longPrice = DecimalMath.applySlippage(spotPrice, params.maxSlippageBps, true);    // Higher for buy

        // 6. USD Class Transfer: Spot -> Perp (margin)
        // Short Perp margin = positionNotional / 3 (3x leverage)
        uint256 marginRequired = positionNotional / LEVERAGE_MULTIPLIER;
        CoreWriterLib.usdClassTransfer(
            state.l1Read,
            DecimalMath.toUsd(marginRequired),
            true  // toPerp = true (Spot -> Perp)
        );

        // 7. Generate cloids
        result.shortCloid = OrderLib.generateCloid(address(this), nonce);
        result.longCloid = OrderLib.generateCloid(address(this), nonce + 1);

        // 8. Place Short Perp order (POSITION verification)
        result.shortConfirmed = CoreWriterLib.placeLimitOrder(
            state.l1Read,
            state.perpAsset,
            false,          // Sell/Short
            shortPrice,
            size,
            false,          // Not reduce only
            result.shortCloid,
            CoreWriterLib.VerificationType.POSITION
        );

        // 9. Place Long Spot order (SPOT_BALANCE verification)
        result.longConfirmed = CoreWriterLib.placeLimitOrder(
            state.l1Read,
            state.spotMarket,
            true,           // Buy/Long
            longPrice,
            size,
            false,
            result.longCloid,
            CoreWriterLib.VerificationType.SPOT_BALANCE
        );

        emit PositionOpened(
            result.shortCloid,
            result.longCloid,
            positionNotional,
            perpPrice,
            spotPrice
        );
    }

    /// @notice Close a delta-neutral position
    /// @param state Position state reference
    /// @param params Close parameters
    /// @param nonce Current nonce for cloid generation
    /// @return result Order result with cloids and confirmation status
    function closePosition(
        PositionState memory state,
        CloseParams memory params,
        uint256 nonce
    ) internal returns (OrderResult memory result) {
        require(params.size > 0, "Size must be positive");

        PositionInfo memory info = getPositionInfo(state);
        require(params.size <= info.shortSize && params.size <= info.longSize, "Size exceeds position");

        uint64 perpPrice = state.l1Read.oraclePx(state.perpAsset);
        uint64 spotPrice = state.l1Read.spotPx(state.spotMarket);

        result.perpPrice = perpPrice;
        result.spotPrice = spotPrice;
        result.size = params.size;

        // Apply slippage (opposite direction from open)
        uint64 buyToCoverPrice = DecimalMath.applySlippage(perpPrice, params.maxSlippageBps, true);  // Higher for buy
        uint64 sellSpotPrice = DecimalMath.applySlippage(spotPrice, params.maxSlippageBps, false);   // Lower for sell

        result.shortCloid = OrderLib.generateCloid(address(this), nonce);
        result.longCloid = OrderLib.generateCloid(address(this), nonce + 1);

        // 1. Close Short (Buy to cover) - reduce only
        result.shortConfirmed = CoreWriterLib.placeLimitOrder(
            state.l1Read,
            state.perpAsset,
            true,           // Buy to close
            buyToCoverPrice,
            params.size,
            true,           // Reduce only!
            result.shortCloid,
            CoreWriterLib.VerificationType.POSITION
        );

        // 2. Close Long (Sell spot)
        result.longConfirmed = CoreWriterLib.placeLimitOrder(
            state.l1Read,
            state.spotMarket,
            false,          // Sell
            sellSpotPrice,
            params.size,
            false,
            result.longCloid,
            CoreWriterLib.VerificationType.SPOT_BALANCE
        );

        // 3. USD Class Transfer: Perp -> Spot (release margin)
        uint256 marginReleased = DecimalMath.sizeToUsd(params.size, perpPrice) / LEVERAGE_MULTIPLIER;
        if (marginReleased > 0) {
            CoreWriterLib.usdClassTransfer(
                state.l1Read,
                DecimalMath.toUsd(marginReleased),
                false  // toPerp = false (Perp -> Spot)
            );
        }

        emit PositionClosed(
            result.shortCloid,
            result.longCloid,
            params.size,
            marginReleased
        );
    }

    // ============ Query Functions ============

    /// @notice Get current position information
    function getPositionInfo(
        PositionState memory state
    ) internal view returns (PositionInfo memory info) {
        // Get perp position
        IL1Read.Position memory perpPos = state.l1Read.position(address(this), state.perpAsset);
        info.shortSize = perpPos.sz < 0 ? uint256(uint64(-perpPos.sz)) : 0;

        // Get spot balance
        IL1Read.SpotBalance memory spotBal = state.l1Read.spotBalance(address(this), state.spotToken);
        info.longSize = spotBal.balance > 0 ? uint256(uint64(spotBal.balance)) : 0;

        // Get account value from margin summary
        IL1Read.MarginSummary memory margin = state.l1Read.accountMarginSummary(address(this));
        info.accountValue = uint256(margin.accountValue);

        // Calculate spot value
        uint64 spotPrice = state.l1Read.spotPx(state.spotMarket);
        info.spotValue = info.longSize > 0
            ? DecimalMath.sizeToUsd(uint64(info.longSize), spotPrice)
            : 0;

        // Unrealized PnL
        info.unrealizedPnl = int256(int64(perpPos.unrealizedPnl));

        // Net delta: Short - Long (positive = net short, negative = net long)
        info.netDelta = int256(info.shortSize) - int256(info.longSize);
    }

    /// @notice Get total position value for NAV calculation
    /// @dev accountValue (from marginSummary) + Spot Value
    function getTotalValue(
        PositionState memory state
    ) internal view returns (uint256) {
        PositionInfo memory info = getPositionInfo(state);

        // Total = Account Value (from marginSummary) + Spot Value
        // accountMarginSummary.accountValue includes:
        //   - Perp margin
        //   - Unrealized PnL
        //   - Spot USDC balance (in cross-margin)
        // So we only add the Spot token value
        return info.accountValue + info.spotValue;
    }

    /// @notice Calculate delta ratio in BPS
    function getDeltaRatioBps(
        PositionState memory state
    ) internal view returns (uint256) {
        PositionInfo memory info = getPositionInfo(state);

        uint256 totalSize = info.shortSize + info.longSize;
        if (totalSize == 0) return 0;

        uint256 absDelta = DecimalMath.abs(info.netDelta);
        return (absDelta * BPS_BASE) / totalSize;
    }
}
