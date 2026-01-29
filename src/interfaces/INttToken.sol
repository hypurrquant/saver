// SPDX-License-Identifier: Apache 2
pragma solidity >=0.8.8 <0.9.0;

/// @title INttToken
/// @notice Interface for Wormhole Native Token Transfers (NTT) compatible tokens
/// @dev Tokens must implement this interface to be used with NTT framework
interface INttToken {
    // ============ Errors ============

    /// @notice Triggered when the caller is not the minter
    error CallerNotMinter(address caller);

    /// @notice Triggered when trying to set minter to zero address
    error InvalidMinterZeroAddress();

    /// @notice Triggered when there's insufficient balance to burn
    error InsufficientBalance(uint256 balance, uint256 amount);

    // ============ Events ============

    /// @notice Emitted when the minter address is changed
    event NewMinter(address previousMinter, address newMinter);

    // ============ Functions ============

    /// @notice Mint tokens to an account
    /// @param account The address to mint tokens to
    /// @param amount The amount of tokens to mint
    function mint(address account, uint256 amount) external;

    /// @notice Set a new minter address
    /// @param newMinter The address of the new minter
    function setMinter(address newMinter) external;

    /// @notice Burn tokens from the caller's balance
    /// @param amount The amount of tokens to burn
    function burn(uint256 amount) external;
}
