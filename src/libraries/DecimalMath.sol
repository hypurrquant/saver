// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title DecimalMath
/// @notice Decimal conversion utilities for HyperCore interactions
/// @dev HyperCore uses different decimal systems:
///      - Price (limitPx): 8 decimals (1e8)
///      - Size (sz): 8 decimals (1e8)
///      - USD (ntl, usd): 6 decimals (1e6)
///      - Token (wei): 8 decimals (1e8)
library DecimalMath {
    // ============ Constants ============

    uint256 internal constant PRICE_DECIMALS = 8;
    uint256 internal constant SIZE_DECIMALS = 8;
    uint256 internal constant USD_DECIMALS = 6;
    uint256 internal constant TOKEN_DECIMALS = 8;

    uint256 internal constant PRICE_PRECISION = 1e8;
    uint256 internal constant SIZE_PRECISION = 1e8;
    uint256 internal constant USD_PRECISION = 1e6;
    uint256 internal constant TOKEN_PRECISION = 1e8;

    uint256 internal constant BPS_PRECISION = 10000;

    // ============ Conversion Functions ============

    /// @notice Convert uint256 to price format (1e8)
    /// @param value Value in standard format
    /// @return price Value in HyperCore price format (uint64, 1e8)
    function toPrice(uint256 value) internal pure returns (uint64) {
        require(value <= type(uint64).max, "Price overflow");
        return uint64(value);
    }

    /// @notice Convert price format to uint256
    /// @param price Value in HyperCore price format (1e8)
    /// @return value Value in uint256
    function fromPrice(uint64 price) internal pure returns (uint256) {
        return uint256(price);
    }

    /// @notice Convert uint256 to size format (1e8)
    /// @param value Value in standard format
    /// @return size Value in HyperCore size format (uint64, 1e8)
    function toSize(uint256 value) internal pure returns (uint64) {
        require(value <= type(uint64).max, "Size overflow");
        return uint64(value);
    }

    /// @notice Convert size format to uint256
    /// @param size Value in HyperCore size format (1e8)
    /// @return value Value in uint256
    function fromSize(uint64 size) internal pure returns (uint256) {
        return uint256(size);
    }

    /// @notice Convert uint256 to USD format (1e6)
    /// @param value Value in standard format (already 1e6)
    /// @return usd Value in HyperCore USD format (uint64, 1e6)
    function toUsd(uint256 value) internal pure returns (uint64) {
        require(value <= type(uint64).max, "USD overflow");
        return uint64(value);
    }

    /// @notice Convert USD format to uint256
    /// @param usd Value in HyperCore USD format (1e6)
    /// @return value Value in uint256
    function fromUsd(uint64 usd) internal pure returns (uint256) {
        return uint256(usd);
    }

    // ============ Calculation Functions ============

    /// @notice Convert USD amount to size based on price
    /// @dev USD is 1e6 format, price is 1e8 format, result is 1e8 format
    ///      size = (N/P) * 1e8 where N is dollars, P is price per token
    ///      size = (usdAmount/1e6 / price/1e8) * 1e8
    ///      size = usdAmount * 1e10 / price
    /// @param usdAmount USD amount (1e6 format)
    /// @param price Price (1e8 format)
    /// @return size Size in 1e8 format
    function usdToSize(uint256 usdAmount, uint64 price) internal pure returns (uint64) {
        require(price > 0, "Price cannot be zero");
        // usdAmount is 1e6, price is 1e8, result should be 1e8
        // size = usdAmount * 1e10 / price
        uint256 size = (usdAmount * 1e10) / uint256(price);
        require(size <= type(uint64).max, "Size overflow");
        return uint64(size);
    }

    /// @notice Convert size to USD amount based on price
    /// @dev usd = size * price / 1e8
    /// @param size Size (1e8 format)
    /// @param price Price (1e8 format)
    /// @return usdAmount USD amount (1e6 format)
    function sizeToUsd(uint64 size, uint64 price) internal pure returns (uint256) {
        // size is 1e8, price is 1e8, result should be 1e6
        // usd = (size * price) / 1e8 / 1e2 = (size * price) / 1e10
        // But we want 1e6: (size * price) / 1e10
        return (uint256(size) * uint256(price)) / (SIZE_PRECISION * 100);
    }

    /// @notice Apply slippage to a price
    /// @param price Original price (1e8)
    /// @param slippageBps Slippage in basis points (e.g., 50 = 0.5%)
    /// @param isIncrease True to increase price, false to decrease
    /// @return adjustedPrice Price after slippage applied
    function applySlippage(
        uint64 price,
        uint256 slippageBps,
        bool isIncrease
    ) internal pure returns (uint64) {
        uint256 adjustment = (uint256(price) * slippageBps) / BPS_PRECISION;

        uint256 result;
        if (isIncrease) {
            result = uint256(price) + adjustment;
        } else {
            result = uint256(price) - adjustment;
        }

        require(result <= type(uint64).max, "Price overflow after slippage");
        return uint64(result);
    }

    /// @notice Calculate percentage in basis points
    /// @param numerator Numerator
    /// @param denominator Denominator
    /// @return bps Result in basis points (10000 = 100%)
    function toBps(uint256 numerator, uint256 denominator) internal pure returns (uint256) {
        if (denominator == 0) return 0;
        return (numerator * BPS_PRECISION) / denominator;
    }

    /// @notice Calculate absolute value of int256
    /// @param x Signed integer
    /// @return Absolute value as uint256
    function abs(int256 x) internal pure returns (uint256) {
        return x >= 0 ? uint256(x) : uint256(-x);
    }
}
