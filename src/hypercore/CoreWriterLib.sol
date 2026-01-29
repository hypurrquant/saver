// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IL1Read} from "../interfaces/IL1Read.sol";
import {ICoreWriter} from "../interfaces/ICoreWriter.sol";
import {ActionEncoder} from "../libraries/ActionEncoder.sol";

/// @title CoreWriterLib
/// @notice Library for executing HyperCore actions from smart contracts
/// @dev Executes in contract context, enabling HyperCore access control
/// @dev Reference: https://hyperliquid.gitbook.io/hyperliquid-docs/for-developers/hyperevm/interacting-with-hypercore
library CoreWriterLib {
    // ============ Constants ============

    /// @notice CoreWriter system contract address
    /// @dev Predeployed system contract on HyperEVM (Mainnet & Testnet)
    ICoreWriter internal constant CORE_WRITER = ICoreWriter(0x3333333333333333333333333333333333333333);

    // ============ Errors ============

    error CoreWriterCallFailed();

    // ============ Events ============

    event ActionExecuted(uint24 indexed actionId, bool verified);
    event OrderPlaced(uint32 indexed asset, bool isBuy, uint64 limitPx, uint64 sz, bytes16 cloid);
    event OrderCancelled(uint32 indexed asset, uint64 oid);
    event TransferExecuted(uint24 indexed actionId, uint64 amount);
    event ApiWalletAdded(address indexed wallet, string name);

    // ============ Enums ============

    enum VerificationType {
        NONE,           // No verification
        POSITION,       // Verify via L1Read.position()
        SPOT_BALANCE,   // Verify via L1Read.spotBalance()
        MARGIN          // Verify via L1Read.accountMarginSummary()
    }

    // ============ Internal Functions ============

    /// @notice Execute an action on CoreWriter
    /// @param action Encoded action bytes
    /// @return success True if call succeeded
    function _sendAction(bytes memory action) private returns (bool success) {
        try CORE_WRITER.sendRawAction(action) {
            success = true;
        } catch {
            success = false;
        }
    }

    /// @notice Capture state hash for verification
    function _captureStateHash(
        IL1Read l1Read,
        VerificationType verifyType,
        uint32 assetOrToken
    ) private view returns (bytes32) {
        if (verifyType == VerificationType.POSITION) {
            IL1Read.Position memory pos = l1Read.position(address(this), assetOrToken);
            return keccak256(abi.encode(pos.sz, pos.marginUsed));
        } else if (verifyType == VerificationType.SPOT_BALANCE) {
            IL1Read.SpotBalance memory bal = l1Read.spotBalance(address(this), assetOrToken);
            return keccak256(abi.encode(bal.balance, bal.hold));
        } else if (verifyType == VerificationType.MARGIN) {
            IL1Read.MarginSummary memory margin = l1Read.accountMarginSummary(address(this));
            return keccak256(abi.encode(margin.accountValue, margin.withdrawable));
        }
        return bytes32(0);
    }

    // ============ Order Functions ============

    /// @notice Place a limit order with optional verification
    /// @param l1Read L1Read adapter for verification
    /// @param asset Asset index (perp: 0-224, spot: 10000+)
    /// @param isBuy True for buy, false for sell
    /// @param limitPx Limit price (8 decimals)
    /// @param sz Size (8 decimals)
    /// @param reduceOnly True for reduce-only orders
    /// @param cloid Client order ID
    /// @param verifyType Type of verification
    /// @return verified True if state change was detected
    function placeLimitOrder(
        IL1Read l1Read,
        uint32 asset,
        bool isBuy,
        uint64 limitPx,
        uint64 sz,
        bool reduceOnly,
        bytes16 cloid,
        VerificationType verifyType
    ) internal returns (bool verified) {
        bytes32 beforeHash = _captureStateHash(l1Read, verifyType, asset);

        bytes memory action = ActionEncoder.encodeLimitOrderGTC(
            asset, isBuy, limitPx, sz, reduceOnly, cloid
        );

        if (!_sendAction(action)) revert CoreWriterCallFailed();

        bytes32 afterHash = _captureStateHash(l1Read, verifyType, asset);
        verified = (beforeHash != afterHash);

        emit OrderPlaced(asset, isBuy, limitPx, sz, cloid);
        emit ActionExecuted(ActionEncoder.ACTION_LIMIT_ORDER, verified);
    }

    /// @notice Place a limit order with custom TIF
    function placeLimitOrderWithTif(
        IL1Read l1Read,
        uint32 asset,
        bool isBuy,
        uint64 limitPx,
        uint64 sz,
        bool reduceOnly,
        uint8 tif,
        bytes16 cloid,
        VerificationType verifyType
    ) internal returns (bool verified) {
        bytes32 beforeHash = _captureStateHash(l1Read, verifyType, asset);

        bytes memory action = ActionEncoder.encodeLimitOrder(
            asset, isBuy, limitPx, sz, reduceOnly, tif, cloid
        );

        if (!_sendAction(action)) revert CoreWriterCallFailed();

        bytes32 afterHash = _captureStateHash(l1Read, verifyType, asset);
        verified = (beforeHash != afterHash);

        emit OrderPlaced(asset, isBuy, limitPx, sz, cloid);
        emit ActionExecuted(ActionEncoder.ACTION_LIMIT_ORDER, verified);
    }

    /// @notice Cancel an order by order ID
    /// @param asset Asset index
    /// @param oid Order ID
    function cancelOrderByOid(uint32 asset, uint64 oid) internal {
        bytes memory action = ActionEncoder.encodeCancelByOid(asset, oid);
        if (!_sendAction(action)) revert CoreWriterCallFailed();

        emit OrderCancelled(asset, oid);
        emit ActionExecuted(ActionEncoder.ACTION_CANCEL_BY_OID, true);
    }

    /// @notice Cancel an order by client order ID
    /// @param asset Asset index
    /// @param cloid Client order ID
    function cancelOrderByCloid(uint32 asset, bytes16 cloid) internal {
        bytes memory action = ActionEncoder.encodeCancelByCloid(asset, cloid);
        if (!_sendAction(action)) revert CoreWriterCallFailed();

        emit ActionExecuted(ActionEncoder.ACTION_CANCEL_BY_CLOID, true);
    }

    // ============ Transfer Functions ============

    /// @notice Transfer USD between Spot and Perp classes
    /// @param l1Read L1Read adapter for verification
    /// @param ntl Amount in USD (6 decimals)
    /// @param toPerp True = Spot -> Perp, False = Perp -> Spot
    /// @return verified True if state change was detected
    function usdClassTransfer(
        IL1Read l1Read,
        uint64 ntl,
        bool toPerp
    ) internal returns (bool verified) {
        bytes32 beforeHash = _captureStateHash(l1Read, VerificationType.MARGIN, 0);

        bytes memory action = ActionEncoder.encodeUsdClassTransfer(ntl, toPerp);
        if (!_sendAction(action)) revert CoreWriterCallFailed();

        bytes32 afterHash = _captureStateHash(l1Read, VerificationType.MARGIN, 0);
        verified = (beforeHash != afterHash);

        emit TransferExecuted(ActionEncoder.ACTION_USD_CLASS_TRANSFER, ntl);
        emit ActionExecuted(ActionEncoder.ACTION_USD_CLASS_TRANSFER, verified);
    }

    /// @notice Send spot tokens (HyperCore → HyperEVM withdrawal)
    /// @param destination System address for token withdrawal
    /// @param token Token index (0 = USDC, 268 = USDT0)
    /// @param wei_ Amount in wei (8 decimals)
    /// @dev System addresses:
    ///      - USDC: 0x2000000000000000000000000000000000000000
    ///      - USDT0: 0x200000000000000000000000000000000000010C
    function spotSend(address destination, uint64 token, uint64 wei_) internal {
        bytes memory action = ActionEncoder.encodeSpotSend(destination, token, wei_);
        if (!_sendAction(action)) revert CoreWriterCallFailed();

        emit TransferExecuted(ActionEncoder.ACTION_SPOT_SEND, wei_);
        emit ActionExecuted(ActionEncoder.ACTION_SPOT_SEND, true);
    }

    /// @notice Send asset with flexible dex routing
    /// @param destination Destination address
    /// @param sourceDex Source ("" = perp, "spot" = spot)
    /// @param destinationDex Destination ("" = perp, "spot" = spot/EVM)
    /// @param token Token name (e.g., "USDC")
    /// @param wei_ Amount in wei (8 decimals)
    function sendAsset(
        address destination,
        string memory sourceDex,
        string memory destinationDex,
        string memory token,
        uint64 wei_
    ) internal {
        bytes memory action = ActionEncoder.encodeSendAsset(
            destination, "", sourceDex, destinationDex, token, wei_
        );
        if (!_sendAction(action)) revert CoreWriterCallFailed();

        emit TransferExecuted(ActionEncoder.ACTION_SEND_ASSET, wei_);
        emit ActionExecuted(ActionEncoder.ACTION_SEND_ASSET, true);
    }

    /// @notice Transfer to/from HyperLiquid vault
    /// @param vault Vault address
    /// @param isDeposit True for deposit, false for withdraw
    /// @param usd Amount in USD (6 decimals)
    function vaultTransfer(address vault, bool isDeposit, uint64 usd) internal {
        bytes memory action = ActionEncoder.encodeVaultTransfer(vault, isDeposit, usd);
        if (!_sendAction(action)) revert CoreWriterCallFailed();

        emit TransferExecuted(ActionEncoder.ACTION_VAULT_TRANSFER, usd);
        emit ActionExecuted(ActionEncoder.ACTION_VAULT_TRANSFER, true);
    }

    // ============ Agent/Wallet Functions ============

    /// @notice Add an API wallet for off-chain operations
    /// @param wallet Wallet address to authorize
    /// @param name Human-readable name (empty = main API wallet)
    /// @dev The registered wallet can sign L1 actions on behalf of this contract
    function addApiWallet(address wallet, string memory name) internal {
        bytes memory action = ActionEncoder.encodeAddApiWallet(wallet, name);
        if (!_sendAction(action)) revert CoreWriterCallFailed();

        emit ApiWalletAdded(wallet, name);
        emit ActionExecuted(ActionEncoder.ACTION_ADD_API_WALLET, true);
    }

    /// @notice Approve builder fee
    /// @param maxFeeRate Maximum fee rate (8 decimals)
    /// @param builder Builder address
    function approveBuilderFee(uint64 maxFeeRate, address builder) internal {
        bytes memory action = ActionEncoder.encodeApproveBuilderFee(maxFeeRate, builder);
        if (!_sendAction(action)) revert CoreWriterCallFailed();

        emit ActionExecuted(ActionEncoder.ACTION_APPROVE_BUILDER_FEE, true);
    }

    // ============ Staking Functions ============

    /// @notice Delegate tokens to validator
    /// @param validator Validator address
    /// @param wei_ Amount in wei (18 decimals)
    /// @param isUndelegate True to undelegate
    function tokenDelegate(address validator, uint64 wei_, bool isUndelegate) internal {
        bytes memory action = ActionEncoder.encodeTokenDelegate(validator, wei_, isUndelegate);
        if (!_sendAction(action)) revert CoreWriterCallFailed();

        emit ActionExecuted(ActionEncoder.ACTION_TOKEN_DELEGATE, true);
    }

    /// @notice Deposit to staking
    /// @param wei_ Amount in wei (18 decimals)
    function stakingDeposit(uint64 wei_) internal {
        bytes memory action = ActionEncoder.encodeStakingDeposit(wei_);
        if (!_sendAction(action)) revert CoreWriterCallFailed();

        emit ActionExecuted(ActionEncoder.ACTION_STAKING_DEPOSIT, true);
    }

    /// @notice Withdraw from staking
    /// @param wei_ Amount in wei (18 decimals)
    function stakingWithdraw(uint64 wei_) internal {
        bytes memory action = ActionEncoder.encodeStakingWithdraw(wei_);
        if (!_sendAction(action)) revert CoreWriterCallFailed();

        emit ActionExecuted(ActionEncoder.ACTION_STAKING_WITHDRAW, true);
    }

    // ============ EVM Token Functions ============

    /// @notice Finalize EVM contract for native token
    /// @param token Token index
    /// @param variant Finalize variant
    /// @param createNonce Nonce used for CREATE
    function finalizeEvmContract(uint64 token, uint8 variant, uint64 createNonce) internal {
        bytes memory action = ActionEncoder.encodeFinalizeEvmContract(token, variant, createNonce);
        if (!_sendAction(action)) revert CoreWriterCallFailed();

        emit ActionExecuted(ActionEncoder.ACTION_FINALIZE_EVM_CONTRACT, true);
    }

    /// @notice Reflect EVM supply changes
    /// @param token Token index
    /// @param wei_ Amount in wei
    /// @param isMint True for mint, false for burn
    function reflectEvmSupply(uint64 token, uint64 wei_, bool isMint) internal {
        bytes memory action = ActionEncoder.encodeReflectEvmSupply(token, wei_, isMint);
        if (!_sendAction(action)) revert CoreWriterCallFailed();

        emit ActionExecuted(ActionEncoder.ACTION_REFLECT_EVM_SUPPLY, true);
    }

    // ============ Borrow-Lend Functions (Testnet) ============

    /// @notice Execute borrow-lend operation (Testnet only)
    /// @param operation 0=Deposit, 1=Withdraw, 2=Borrow, 3=Repay
    /// @param token Token index
    /// @param wei_ Amount in wei
    function borrowLendOp(uint8 operation, uint64 token, uint64 wei_) internal {
        bytes memory action = ActionEncoder.encodeBorrowLendOp(operation, token, wei_);
        if (!_sendAction(action)) revert CoreWriterCallFailed();

        emit ActionExecuted(ActionEncoder.ACTION_BORROW_LEND_OP, true);
    }
}
