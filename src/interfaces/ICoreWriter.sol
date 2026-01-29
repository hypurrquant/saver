// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title ICoreWriter
/// @notice Interface for HyperCore CoreWriter system contract
/// @dev CoreWriter is a system contract at 0x3333333333333333333333333333333333333333
///      for sending transactions from HyperEVM to HyperCore
interface ICoreWriter {
    /// @notice Send a raw action to HyperCore
    /// @param data Encoded action data in format: [version (1 byte)][action_id (3 bytes BE)][ABI-encoded params]
    /// @dev Gas consumption: ~47,000 gas for basic calls
    /// @dev Actions are processed with a few seconds delay for order routing
    function sendRawAction(bytes calldata data) external;
}
