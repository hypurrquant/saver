// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {INttToken} from "./INttToken.sol";

/// @title IDnUsdtToken
/// @notice Interface for the dnUSDT share token (NTT compatible)
interface IDnUsdtToken is IERC20, INttToken {
    /// @notice Mint tokens to an address (only callable by MINTER_ROLE or nttMinter)
    function mint(address to, uint256 amount) external override;

    /// @notice Burn tokens from an address (only callable by MINTER_ROLE or nttMinter)
    function burnFrom(address from, uint256 amount) external;

    /// @notice Burn tokens from caller's balance
    function burn(uint256 amount) external override;

    /// @notice Set the NTT minter address
    function setMinter(address newMinter) external override;

    /// @notice Get the current NTT minter
    function minter() external view returns (address);

    /// @notice Get the NTT minter address (alias)
    function nttMinter() external view returns (address);

    /// @notice Check if an address has MINTER_ROLE
    function hasRole(bytes32 role, address account) external view returns (bool);

    /// @notice Grant a role to an address
    function grantRole(bytes32 role, address account) external;

    /// @notice Revoke a role from an address
    function revokeRole(bytes32 role, address account) external;

    /// @notice Transfer tokens without allowance (MINTER_ROLE only, used for share locking)
    function vaultTransferFrom(address from, address to, uint256 amount) external;

    /// @notice MINTER_ROLE identifier
    function MINTER_ROLE() external view returns (bytes32);
}
