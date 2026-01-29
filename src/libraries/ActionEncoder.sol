// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title ActionEncoder
/// @notice Encodes actions for HyperCore CoreWriter
/// @dev Action format: [0x01: version][3 bytes: action_id (big-endian)][ABI-encoded params]
/// @dev Reference: https://hyperliquid.gitbook.io/hyperliquid-docs/for-developers/hyperevm/interacting-with-hypercore
library ActionEncoder {
    // ============ Action IDs ============
    // Complete list from HyperCore documentation

    uint24 internal constant ACTION_LIMIT_ORDER = 1;
    uint24 internal constant ACTION_VAULT_TRANSFER = 2;
    uint24 internal constant ACTION_TOKEN_DELEGATE = 3;
    uint24 internal constant ACTION_STAKING_DEPOSIT = 4;
    uint24 internal constant ACTION_STAKING_WITHDRAW = 5;
    uint24 internal constant ACTION_SPOT_SEND = 6;
    uint24 internal constant ACTION_USD_CLASS_TRANSFER = 7;
    uint24 internal constant ACTION_FINALIZE_EVM_CONTRACT = 8;
    uint24 internal constant ACTION_ADD_API_WALLET = 9;
    uint24 internal constant ACTION_CANCEL_BY_OID = 10;
    uint24 internal constant ACTION_CANCEL_BY_CLOID = 11;
    uint24 internal constant ACTION_APPROVE_BUILDER_FEE = 12;
    uint24 internal constant ACTION_SEND_ASSET = 13;
    uint24 internal constant ACTION_REFLECT_EVM_SUPPLY = 14;
    uint24 internal constant ACTION_BORROW_LEND_OP = 15;

    // ============ Time-In-Force (TIF) ============

    uint8 internal constant TIF_GTC = 0;  // Good-Til-Cancelled
    uint8 internal constant TIF_IOC = 1;  // Immediate-Or-Cancel
    uint8 internal constant TIF_ALO = 2;  // Add-Liquidity-Only

    // ============ Borrow-Lend Operations ============

    uint8 internal constant BORROW_LEND_DEPOSIT = 0;
    uint8 internal constant BORROW_LEND_WITHDRAW = 1;
    uint8 internal constant BORROW_LEND_BORROW = 2;
    uint8 internal constant BORROW_LEND_REPAY = 3;

    // ============ Finalize Variants ============

    uint8 internal constant FINALIZE_CREATE = 1;
    uint8 internal constant FINALIZE_FIRST_STORAGE_SLOT = 2;
    uint8 internal constant FINALIZE_CUSTOM_STORAGE_SLOT = 3;

    // ============ Private Functions ============

    /// @notice Encode action header (version + action ID)
    /// @param actionId The action ID (3 bytes, big-endian)
    /// @return header 4-byte header
    function _encodeHeader(uint24 actionId) private pure returns (bytes memory) {
        return abi.encodePacked(
            uint8(0x01),                    // Version
            uint8(actionId >> 16),          // Action ID byte 1 (MSB)
            uint8(actionId >> 8),           // Action ID byte 2
            uint8(actionId)                 // Action ID byte 3 (LSB)
        );
    }

    // ============ Order Actions ============

    /// @notice Encode a limit order action (Action ID: 1)
    /// @param asset Asset index (perp: 0-224, spot: 10000+)
    /// @param isBuy True for buy, false for sell
    /// @param limitPx Limit price (8 decimals)
    /// @param sz Size (8 decimals)
    /// @param reduceOnly True for reduce-only orders
    /// @param tif Time-in-force (0=GTC, 1=IOC, 2=ALO)
    /// @param cloid Client order ID (16 bytes)
    /// @return Encoded action bytes
    function encodeLimitOrder(
        uint32 asset,
        bool isBuy,
        uint64 limitPx,
        uint64 sz,
        bool reduceOnly,
        uint8 tif,
        bytes16 cloid
    ) internal pure returns (bytes memory) {
        bytes memory header = _encodeHeader(ACTION_LIMIT_ORDER);
        bytes memory params = abi.encode(asset, isBuy, limitPx, sz, reduceOnly, tif, cloid);
        return bytes.concat(header, params);
    }

    /// @notice Encode a limit order with default TIF (GTC)
    function encodeLimitOrderGTC(
        uint32 asset,
        bool isBuy,
        uint64 limitPx,
        uint64 sz,
        bool reduceOnly,
        bytes16 cloid
    ) internal pure returns (bytes memory) {
        return encodeLimitOrder(asset, isBuy, limitPx, sz, reduceOnly, TIF_GTC, cloid);
    }

    /// @notice Encode cancel order by OID action (Action ID: 10)
    /// @param asset Asset index
    /// @param oid Order ID
    function encodeCancelByOid(
        uint32 asset,
        uint64 oid
    ) internal pure returns (bytes memory) {
        bytes memory header = _encodeHeader(ACTION_CANCEL_BY_OID);
        bytes memory params = abi.encode(asset, oid);
        return bytes.concat(header, params);
    }

    /// @notice Encode cancel order by CLOID action (Action ID: 11)
    /// @param asset Asset index
    /// @param cloid Client order ID
    function encodeCancelByCloid(
        uint32 asset,
        bytes16 cloid
    ) internal pure returns (bytes memory) {
        bytes memory header = _encodeHeader(ACTION_CANCEL_BY_CLOID);
        bytes memory params = abi.encode(asset, cloid);
        return bytes.concat(header, params);
    }

    // ============ Transfer Actions ============

    /// @notice Encode vault transfer action (Action ID: 2)
    /// @param vault Vault address
    /// @param isDeposit True for deposit, false for withdraw
    /// @param usd Amount in USD (6 decimals)
    function encodeVaultTransfer(
        address vault,
        bool isDeposit,
        uint64 usd
    ) internal pure returns (bytes memory) {
        bytes memory header = _encodeHeader(ACTION_VAULT_TRANSFER);
        bytes memory params = abi.encode(vault, isDeposit, usd);
        return bytes.concat(header, params);
    }

    /// @notice Encode USD class transfer (Action ID: 7) - Spot <-> Perp margin
    /// @param ntl Amount in USD (6 decimals)
    /// @param toPerp True = Spot -> Perp, False = Perp -> Spot
    function encodeUsdClassTransfer(
        uint64 ntl,
        bool toPerp
    ) internal pure returns (bytes memory) {
        bytes memory header = _encodeHeader(ACTION_USD_CLASS_TRANSFER);
        bytes memory params = abi.encode(ntl, toPerp);
        return bytes.concat(header, params);
    }

    /// @notice Encode spot send action (Action ID: 6) - HyperCore → HyperEVM
    /// @param destination System address for HyperEVM withdrawal
    /// @param token Token index (0 = USDC, 268 = USDT0)
    /// @param wei_ Amount in wei (8 decimals)
    /// @dev System addresses:
    ///      - USDC: 0x2000000000000000000000000000000000000000
    ///      - USDT0: 0x200000000000000000000000000000000000010C
    function encodeSpotSend(
        address destination,
        uint64 token,
        uint64 wei_
    ) internal pure returns (bytes memory) {
        bytes memory header = _encodeHeader(ACTION_SPOT_SEND);
        bytes memory params = abi.encode(destination, token, wei_);
        return bytes.concat(header, params);
    }

    /// @notice Encode send asset action (Action ID: 13) - flexible transfer
    /// @param destination Destination address
    /// @param subAccount Sub-account (empty for main)
    /// @param sourceDex Source ("" = perp, "spot" = spot)
    /// @param destinationDex Destination ("" = perp, "spot" = spot/EVM)
    /// @param token Token name (e.g., "USDC")
    /// @param wei_ Amount in wei (8 decimals)
    function encodeSendAsset(
        address destination,
        string memory subAccount,
        string memory sourceDex,
        string memory destinationDex,
        string memory token,
        uint64 wei_
    ) internal pure returns (bytes memory) {
        bytes memory header = _encodeHeader(ACTION_SEND_ASSET);
        bytes memory params = abi.encode(destination, subAccount, sourceDex, destinationDex, token, wei_);
        return bytes.concat(header, params);
    }

    // ============ Agent/Wallet Actions ============

    /// @notice Encode add API wallet action (Action ID: 9)
    /// @param wallet Wallet address to authorize
    /// @param name Human-readable name (empty = main API wallet)
    function encodeAddApiWallet(
        address wallet,
        string memory name
    ) internal pure returns (bytes memory) {
        bytes memory header = _encodeHeader(ACTION_ADD_API_WALLET);
        bytes memory params = abi.encode(wallet, name);
        return bytes.concat(header, params);
    }

    /// @notice Encode approve builder fee action (Action ID: 12)
    /// @param maxFeeRate Maximum fee rate (in bps, 8 decimals)
    /// @param builder Builder address
    function encodeApproveBuilderFee(
        uint64 maxFeeRate,
        address builder
    ) internal pure returns (bytes memory) {
        bytes memory header = _encodeHeader(ACTION_APPROVE_BUILDER_FEE);
        bytes memory params = abi.encode(maxFeeRate, builder);
        return bytes.concat(header, params);
    }

    // ============ Staking Actions ============

    /// @notice Encode token delegate action (Action ID: 3)
    /// @param validator Validator address
    /// @param wei_ Amount in wei (18 decimals for HYPE)
    /// @param isUndelegate True to undelegate
    function encodeTokenDelegate(
        address validator,
        uint64 wei_,
        bool isUndelegate
    ) internal pure returns (bytes memory) {
        bytes memory header = _encodeHeader(ACTION_TOKEN_DELEGATE);
        bytes memory params = abi.encode(validator, wei_, isUndelegate);
        return bytes.concat(header, params);
    }

    /// @notice Encode staking deposit action (Action ID: 4)
    /// @param wei_ Amount in wei (18 decimals)
    function encodeStakingDeposit(uint64 wei_) internal pure returns (bytes memory) {
        bytes memory header = _encodeHeader(ACTION_STAKING_DEPOSIT);
        bytes memory params = abi.encode(wei_);
        return bytes.concat(header, params);
    }

    /// @notice Encode staking withdraw action (Action ID: 5)
    /// @param wei_ Amount in wei (18 decimals)
    function encodeStakingWithdraw(uint64 wei_) internal pure returns (bytes memory) {
        bytes memory header = _encodeHeader(ACTION_STAKING_WITHDRAW);
        bytes memory params = abi.encode(wei_);
        return bytes.concat(header, params);
    }

    // ============ EVM Token Actions ============

    /// @notice Encode finalize EVM contract action (Action ID: 8)
    /// @param token Token index
    /// @param variant Finalize variant (1=CREATE, 2=FIRST_STORAGE, 3=CUSTOM_STORAGE)
    /// @param createNonce Nonce used for CREATE
    function encodeFinalizeEvmContract(
        uint64 token,
        uint8 variant,
        uint64 createNonce
    ) internal pure returns (bytes memory) {
        bytes memory header = _encodeHeader(ACTION_FINALIZE_EVM_CONTRACT);
        bytes memory params = abi.encode(token, variant, createNonce);
        return bytes.concat(header, params);
    }

    /// @notice Encode reflect EVM supply action (Action ID: 14)
    /// @param token Token index
    /// @param wei_ Amount in wei
    /// @param isMint True for mint, false for burn
    function encodeReflectEvmSupply(
        uint64 token,
        uint64 wei_,
        bool isMint
    ) internal pure returns (bytes memory) {
        bytes memory header = _encodeHeader(ACTION_REFLECT_EVM_SUPPLY);
        bytes memory params = abi.encode(token, wei_, isMint);
        return bytes.concat(header, params);
    }

    // ============ Borrow-Lend Actions ============

    /// @notice Encode borrow-lend operation (Action ID: 15) - Testnet only
    /// @param operation Operation type (0=Deposit, 1=Withdraw, 2=Borrow, 3=Repay)
    /// @param token Token index
    /// @param wei_ Amount in wei
    function encodeBorrowLendOp(
        uint8 operation,
        uint64 token,
        uint64 wei_
    ) internal pure returns (bytes memory) {
        bytes memory header = _encodeHeader(ACTION_BORROW_LEND_OP);
        bytes memory params = abi.encode(operation, token, wei_);
        return bytes.concat(header, params);
    }
}
