// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC20Burnable} from "@openzeppelin/contracts/token/ERC20/extensions/ERC20Burnable.sol";
import {AccessControl} from "@openzeppelin/contracts/access/AccessControl.sol";
import {INttToken} from "../interfaces/INttToken.sol";

/// @title DnUsdtToken
/// @notice Share token for the USDT Delta-Neutral Vault
/// @dev ERC20 with minting/burning, compatible with Wormhole NTT
contract DnUsdtToken is ERC20, ERC20Burnable, AccessControl, INttToken {
    // ============ Constants ============

    /// @notice Role for minting and burning tokens (assigned to vault)
    bytes32 public constant MINTER_ROLE = keccak256("MINTER_ROLE");

    /// @notice Token decimals (matches USDT - 6 decimals)
    uint8 private constant DECIMALS = 6;

    // ============ State ============

    /// @notice NTT Minter address (for Wormhole NTT compatibility)
    address public nttMinter;

    // ============ Constructor ============

    /// @notice Constructor
    /// @param admin Address to receive DEFAULT_ADMIN_ROLE
    constructor(address admin) ERC20("Delta Neutral USDT", "dnUSDT") {
        _grantRole(DEFAULT_ADMIN_ROLE, admin);
    }

    // ============ ERC20 Overrides ============

    /// @notice Returns the number of decimals
    function decimals() public pure override returns (uint8) {
        return DECIMALS;
    }

    // ============ Minting Functions ============

    /// @notice Mint tokens (MINTER_ROLE or nttMinter)
    /// @param to Recipient address
    /// @param amount Amount to mint
    function mint(address to, uint256 amount) external override(INttToken) {
        if (!hasRole(MINTER_ROLE, msg.sender) && msg.sender != nttMinter) {
            revert CallerNotMinter(msg.sender);
        }
        _mint(to, amount);
    }

    // ============ Burning Functions ============

    /// @notice Burn tokens from caller's balance (INttToken interface)
    /// @param amount Amount to burn
    function burn(uint256 amount) public override(ERC20Burnable, INttToken) {
        uint256 balance = balanceOf(msg.sender);
        if (balance < amount) {
            revert InsufficientBalance(balance, amount);
        }
        _burn(msg.sender, amount);
    }

    /// @notice Burn tokens from an address (MINTER_ROLE or nttMinter only)
    /// @param from Address to burn from
    /// @param amount Amount to burn
    function burnFrom(address from, uint256 amount) public override {
        if (!hasRole(MINTER_ROLE, msg.sender) && msg.sender != nttMinter) {
            revert CallerNotMinter(msg.sender);
        }
        uint256 balance = balanceOf(from);
        if (balance < amount) {
            revert InsufficientBalance(balance, amount);
        }
        _burn(from, amount);
    }

    // ============ Vault Functions ============

    /// @notice Transfer tokens from an address without allowance (MINTER_ROLE only)
    /// @dev Used by vault to lock shares during withdrawal request without requiring user approval
    /// @param from Source address
    /// @param to Destination address
    /// @param amount Amount to transfer
    function vaultTransferFrom(address from, address to, uint256 amount) external {
        if (!hasRole(MINTER_ROLE, msg.sender)) {
            revert CallerNotMinter(msg.sender);
        }
        _transfer(from, to, amount);
    }

    // ============ NTT Functions ============

    /// @notice Set the NTT minter address (for Wormhole NTT)
    /// @dev Only callable by admin
    /// @param newMinter The new minter address
    function setMinter(address newMinter) external override onlyRole(DEFAULT_ADMIN_ROLE) {
        if (newMinter == address(0)) {
            revert InvalidMinterZeroAddress();
        }
        address previousMinter = nttMinter;
        nttMinter = newMinter;
        emit NewMinter(previousMinter, newMinter);
    }

    // ============ View Functions ============

    /// @notice Get the current NTT minter
    /// @return The NTT minter address
    function minter() external view returns (address) {
        return nttMinter;
    }
}
