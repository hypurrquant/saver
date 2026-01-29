// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IL1Read} from "../interfaces/IL1Read.sol";

/// @title L1ReadAdapter
/// @notice Adapter for HyperCore L1 Read Precompiles
/// @dev Wraps low-level precompile calls into a clean interface
contract L1ReadAdapter is IL1Read {
    // ============ Precompile Addresses ============

    address internal constant POSITION_PRECOMPILE = address(0x0800);
    address internal constant SPOT_BALANCE_PRECOMPILE = address(0x0801);
    address internal constant MARK_PX_PRECOMPILE = address(0x0802);
    address internal constant ORACLE_PX_PRECOMPILE = address(0x0803);
    address internal constant SPOT_PX_PRECOMPILE = address(0x0804);
    address internal constant MARGIN_SUMMARY_PRECOMPILE = address(0x0805);

    // ============ Position Queries ============

    /// @inheritdoc IL1Read
    function position(address user, uint32 asset) external view override returns (Position memory) {
        bytes memory input = abi.encode(user, asset);

        (bool success, bytes memory result) = POSITION_PRECOMPILE.staticcall(input);
        require(success, "L1Read: position query failed");

        return abi.decode(result, (Position));
    }

    // ============ Balance Queries ============

    /// @inheritdoc IL1Read
    function spotBalance(address user, uint32 tokenId) external view override returns (SpotBalance memory) {
        bytes memory input = abi.encode(user, tokenId);

        (bool success, bytes memory result) = SPOT_BALANCE_PRECOMPILE.staticcall(input);
        require(success, "L1Read: spotBalance query failed");

        return abi.decode(result, (SpotBalance));
    }

    // ============ Price Queries ============

    /// @inheritdoc IL1Read
    function markPx(uint32 asset) external view override returns (uint64) {
        bytes memory input = abi.encode(asset);

        (bool success, bytes memory result) = MARK_PX_PRECOMPILE.staticcall(input);
        require(success, "L1Read: markPx query failed");

        return abi.decode(result, (uint64));
    }

    /// @inheritdoc IL1Read
    function oraclePx(uint32 asset) external view override returns (uint64) {
        bytes memory input = abi.encode(asset);

        (bool success, bytes memory result) = ORACLE_PX_PRECOMPILE.staticcall(input);
        require(success, "L1Read: oraclePx query failed");

        return abi.decode(result, (uint64));
    }

    /// @inheritdoc IL1Read
    function spotPx(uint32 spotMarket) external view override returns (uint64) {
        bytes memory input = abi.encode(spotMarket);

        (bool success, bytes memory result) = SPOT_PX_PRECOMPILE.staticcall(input);
        require(success, "L1Read: spotPx query failed");

        return abi.decode(result, (uint64));
    }

    // ============ Margin Queries ============

    /// @inheritdoc IL1Read
    function accountMarginSummary(address user) external view override returns (MarginSummary memory) {
        bytes memory input = abi.encode(user);

        (bool success, bytes memory result) = MARGIN_SUMMARY_PRECOMPILE.staticcall(input);
        require(success, "L1Read: marginSummary query failed");

        return abi.decode(result, (MarginSummary));
    }
}

/// @title L1ReadHelpers
/// @notice Helper functions for L1Read queries
library L1ReadHelpers {
    /// @notice Get net delta (Short size - Long size)
    /// @param l1Read L1Read adapter
    /// @param user User address
    /// @param perpAsset Perp asset index
    /// @param spotToken Spot token ID
    /// @return netDelta Positive = net short, Negative = net long
    function getNetDelta(
        IL1Read l1Read,
        address user,
        uint32 perpAsset,
        uint32 spotToken
    ) internal view returns (int256) {
        IL1Read.Position memory perpPos = l1Read.position(user, perpAsset);
        IL1Read.SpotBalance memory spotBal = l1Read.spotBalance(user, spotToken);

        // Short perp has negative sz, so we negate to get positive short size
        int256 shortSize = -int256(int64(perpPos.sz));
        int256 longSize = int256(int64(spotBal.balance));

        // netDelta = Short - Long
        // Positive = net short (need more long)
        // Negative = net long (need more short)
        return shortSize - longSize;
    }

    /// @notice Check if prices have diverged beyond threshold
    /// @param l1Read L1Read adapter
    /// @param asset Asset index
    /// @param thresholdBps Threshold in basis points (e.g., 100 = 1%)
    /// @return diverged True if divergence exceeds threshold
    function hasPriceDivergence(
        IL1Read l1Read,
        uint32 asset,
        uint256 thresholdBps
    ) internal view returns (bool) {
        uint64 oracle = l1Read.oraclePx(asset);
        uint64 mark = l1Read.markPx(asset);

        if (oracle == 0 || mark == 0) return true;

        uint256 diff = oracle > mark
            ? uint256(oracle - mark)
            : uint256(mark - oracle);

        uint256 divergenceBps = (diff * 10000) / uint256(oracle);
        return divergenceBps > thresholdBps;
    }

    /// @notice Get total account value including positions
    /// @param l1Read L1Read adapter
    /// @param user User address
    /// @param spotToken Spot token ID for the strategy asset
    /// @param spotPrice Current spot price (1e8)
    /// @return totalValue Total value in USD (1e6)
    function getTotalAccountValue(
        IL1Read l1Read,
        address user,
        uint32 spotToken,
        uint64 spotPrice
    ) internal view returns (uint256) {
        IL1Read.MarginSummary memory margin = l1Read.accountMarginSummary(user);
        IL1Read.SpotBalance memory spotBal = l1Read.spotBalance(user, spotToken);

        // Account value from margin summary (includes perp PnL)
        uint256 accountValue = uint256(margin.accountValue);

        // Add spot token value
        if (spotBal.balance > 0) {
            // spotValue = balance * price / 1e8 / 100 (to get 1e6)
            uint256 spotValue = (uint256(int256(spotBal.balance)) * uint256(spotPrice)) / 1e10;
            accountValue += spotValue;
        }

        return accountValue;
    }
}
