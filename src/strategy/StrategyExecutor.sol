// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {AccessControl} from "@openzeppelin/contracts/access/AccessControl.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

import {IL1Read} from "../interfaces/IL1Read.sol";
import {IStrategyExecutor} from "./IStrategyExecutor.sol";
import {PositionLib} from "./PositionLib.sol";
import {RebalanceLib} from "./RebalanceLib.sol";
import {StateReconcilerLib} from "./StateReconcilerLib.sol";
import {PendingOrderTrackerLib} from "./PendingOrderTrackerLib.sol";
import {OrderLib} from "../libraries/OrderLib.sol";
import {CoreWriterLib} from "../hypercore/CoreWriterLib.sol";

/// @dev CoreDepositWallet interface for HyperEVM -> HyperCore USDC deposits
interface ICoreDepositWallet {
    /// @param amount USDC amount in 6 decimals
    /// @param destinationDex 4294967295 for spot, 0 for perps
    function deposit(uint256 amount, uint32 destinationDex) external;

    /// @param recipient Address to receive the deposit on HyperCore
    /// @param amount USDC amount in 6 decimals
    /// @param destinationDex 4294967295 for spot, 0 for perps
    function depositFor(address recipient, uint256 amount, uint32 destinationDex) external;
}

/// @title StrategyExecutor
/// @notice Executes delta-neutral strategy operations
/// @dev Separate contract to reduce vault size below 24KB limit
contract StrategyExecutor is IStrategyExecutor, AccessControl, Pausable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    // ============ Roles ============

    bytes32 public constant VAULT_ROLE = keccak256("VAULT_ROLE");
    bytes32 public constant KEEPER_ROLE = keccak256("KEEPER_ROLE");
    bytes32 public constant GUARDIAN_ROLE = keccak256("GUARDIAN_ROLE");

    // ============ Events ============

    event AgentWalletRegistered(address indexed wallet, string name);
    event KeeperCoreAddressSet(address indexed keeper);

    // ============ State ============

    /// @notice The keeper EOA address that holds funds on HyperCore
    /// @dev HyperCore only supports EOA deposits, not contract deposits
    address public keeperCoreAddress;

    IL1Read public immutable l1Read;
    IERC20 public immutable usdc;
    uint32 public immutable perpAsset;
    uint32 public immutable spotMarket;
    uint32 public immutable spotToken;

    uint256 public positionNonce;
    uint256 public reconcileNonce;

    PendingOrderTrackerLib.TrackerState internal pendingTracker;
    RebalanceLib.RebalanceConfig internal rebalanceConfig;
    mapping(bytes16 => RebalanceLib.PendingBounty) public pendingBounties;

    // ============ Constructor ============

    constructor(
        address _l1Read,
        address _usdc,
        uint32 _perpAsset,
        uint32 _spotMarket,
        uint32 _spotToken,
        address admin,
        address vault,
        address keeper,
        address guardian
    ) {
        l1Read = IL1Read(_l1Read);
        usdc = IERC20(_usdc);
        perpAsset = _perpAsset;
        spotMarket = _spotMarket;
        spotToken = _spotToken;

        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        _grantRole(VAULT_ROLE, vault);
        _grantRole(KEEPER_ROLE, keeper);
        _grantRole(GUARDIAN_ROLE, guardian);

        rebalanceConfig = RebalanceLib.getDefaultConfig();
    }

    // ============ Position Management ============

    function openPosition(uint256 notional) external override onlyRole(KEEPER_ROLE) nonReentrant whenNotPaused {
        require(notional > 0, "Zero notional");

        PositionLib.PositionState memory state = _getPositionState();
        PositionLib.OpenParams memory params = PositionLib.OpenParams({
            notional: notional,
            maxSlippageBps: 50,
            skipRiskCheck: false
        });

        uint64 perpPrice = l1Read.oraclePx(perpAsset);
        uint64 spotPrice = l1Read.spotPx(spotMarket);

        PositionLib.OrderResult memory result = PositionLib.openPosition(state, params, positionNonce);
        positionNonce += 2;

        _trackOrder(result.shortCloid, OrderLib.OrderType.OPEN_SHORT, perpAsset, result.size, perpPrice, result.shortConfirmed);
        _trackOrder(result.longCloid, OrderLib.OrderType.OPEN_LONG, spotMarket, result.size, spotPrice, result.longConfirmed);

        emit PositionOpened(notional, result.shortCloid, result.longCloid);
    }

    function closePosition(uint64 size) external override onlyRole(KEEPER_ROLE) nonReentrant whenNotPaused {
        require(size > 0, "Zero size");

        PositionLib.PositionState memory state = _getPositionState();
        PositionLib.CloseParams memory params = PositionLib.CloseParams({
            size: size,
            maxSlippageBps: 50
        });

        uint64 perpPrice = l1Read.oraclePx(perpAsset);
        uint64 spotPrice = l1Read.spotPx(spotMarket);

        PositionLib.OrderResult memory result = PositionLib.closePosition(state, params, positionNonce);
        positionNonce += 2;

        _trackOrder(result.shortCloid, OrderLib.OrderType.CLOSE_SHORT, perpAsset, size, perpPrice, result.shortConfirmed);
        _trackOrder(result.longCloid, OrderLib.OrderType.CLOSE_LONG, spotMarket, size, spotPrice, result.longConfirmed);

        emit PositionClosed(size, result.shortCloid, result.longCloid);
    }

    function _trackOrder(
        bytes16 cloid,
        OrderLib.OrderType orderType,
        uint32 asset,
        uint64 size,
        uint64 price,
        bool confirmed
    ) internal {
        PendingOrderTrackerLib.trackIfPending(
            pendingTracker,
            cloid,
            orderType,
            asset,
            size,
            price,
            confirmed
        );
    }

    // ============ State Management ============

    function syncState() external override onlyRole(KEEPER_ROLE) {
        StateReconcilerLib.ReconcilerState memory reconcilerState = _getReconcilerState();
        (uint256 shortSize, uint256 longSize) = StateReconcilerLib.getActualPositions(reconcilerState);

        PendingOrderTrackerLib.syncWithPosition(pendingTracker, shortSize, longSize);

        StateReconcilerLib.DeltaStatus memory status = StateReconcilerLib.syncAndCheck(reconcilerState);

        emit StateSynced(status.netDelta, status.deltaRatioBps);
    }

    function emergencyCloseAll() external override onlyRole(GUARDIAN_ROLE) {
        StateReconcilerLib.ReconcilerState memory state = _getReconcilerState();
        StateReconcilerLib.emergencyCloseAll(state, reconcileNonce++);
        _pause();
        emit EmergencyCloseAllExecuted();
    }

    // ============ Rebalancing ============

    function executeRebalance(
        uint32 asset,
        bool isBuy,
        uint64 limitPx,
        uint64 sz,
        bytes16 cloid
    ) external override nonReentrant whenNotPaused {
        RebalanceLib.RebalanceState memory state = _getRebalanceState();
        RebalanceLib.RebalanceParams memory params = RebalanceLib.RebalanceParams({
            asset: asset,
            isBuy: isBuy,
            limitPx: limitPx,
            sz: sz,
            cloid: cloid
        });

        (, uint256 bountyAmount) = RebalanceLib.executeExternalRebalance(state, params, reconcileNonce++);

        pendingBounties[cloid] = RebalanceLib.PendingBounty({
            executor: msg.sender,
            bountyAmount: bountyAmount,
            submittedAt: block.timestamp,
            cloid: cloid,
            claimed: false
        });

        emit RebalanceExecuted(cloid, sz, isBuy);
    }

    function emergencyRebalance() external override onlyRole(KEEPER_ROLE) nonReentrant {
        RebalanceLib.RebalanceState memory state = _getRebalanceState();
        RebalanceLib.executeEmergencyRebalance(state, reconcileNonce++);
        emit EmergencyRebalanceExecuted(0, false);
    }

    function claimBounty(bytes16 cloid) external override nonReentrant {
        RebalanceLib.PendingBounty storage bounty = pendingBounties[cloid];

        require(bounty.executor == msg.sender, "Not executor");
        require(!bounty.claimed, "Already claimed");

        OrderLib.PendingOrder memory order = PendingOrderTrackerLib.getOrder(pendingTracker, cloid);
        require(order.status == OrderLib.OrderStatus.CONFIRMED, "Order not confirmed");

        require(RebalanceLib.canClaimBounty(bounty, true), "Cannot claim bounty");

        bounty.claimed = true;
        usdc.safeTransfer(msg.sender, bounty.bountyAmount);

        emit RebalanceLib.RebalanceBountyClaimed(msg.sender, cloid, bounty.bountyAmount);
    }

    // ============ View Functions ============

    function getPositionInfo() external view override returns (PositionInfo memory) {
        PositionLib.PositionState memory state = _getPositionState();

        IL1Read.Position memory perpPos = l1Read.position(address(this), perpAsset);
        IL1Read.SpotBalance memory spotBal = l1Read.spotBalance(address(this), spotToken);

        uint256 shortSize = perpPos.sz < 0 ? uint256(uint64(-perpPos.sz)) : 0;
        uint256 longSize = spotBal.balance > 0 ? uint256(uint64(spotBal.balance)) : 0;
        int256 netDelta = int256(longSize) - int256(shortSize);

        uint256 totalSize = shortSize + longSize;
        uint256 deltaBps = totalSize > 0 ? (uint256(netDelta >= 0 ? netDelta : -netDelta) * 10000) / totalSize : 0;

        return PositionInfo({
            shortSize: shortSize,
            longSize: longSize,
            netDelta: netDelta,
            deltaBps: deltaBps,
            strategyValue: PositionLib.getTotalValue(state),
            hasPendingOrders: PendingOrderTrackerLib.hasPendingOrders(pendingTracker)
        });
    }

    function verifyDelta() external view override returns (DeltaStatus memory) {
        StateReconcilerLib.ReconcilerState memory state = _getReconcilerState();
        StateReconcilerLib.DeltaStatus memory status = StateReconcilerLib.verifyDelta(state);

        return DeltaStatus({
            isNeutral: status.isNeutral,
            netDelta: status.netDelta,
            shortSize: status.shortSize,
            longSize: status.longSize,
            deltaRatioBps: status.deltaRatioBps
        });
    }

    function checkRebalanceNeeded() external view override returns (RebalanceInfo memory) {
        RebalanceLib.RebalanceState memory state = _getRebalanceState();
        (bool needed, int256 netDelta, uint256 deltaBps, uint256 suggestedSize) = RebalanceLib.checkRebalanceNeeded(state);

        return RebalanceInfo({
            needed: needed,
            netDelta: netDelta,
            deltaBps: deltaBps,
            suggestedSize: suggestedSize
        });
    }

    function getStrategyValue() external view override returns (uint256) {
        PositionLib.PositionState memory state = _getPositionState();
        return PositionLib.getTotalValue(state);
    }

    function getPendingValue() external view override returns (uint256) {
        return PendingOrderTrackerLib.getPendingValue(pendingTracker);
    }

    function hasPendingOrders() external view override returns (bool) {
        return PendingOrderTrackerLib.hasPendingOrders(pendingTracker);
    }

    // ============ Admin Functions ============

    /// @notice Testnet CoreDepositWallet address
    address public constant CORE_DEPOSIT_WALLET = 0x0B80659a4076E9E93C7DbE0f10675A16a3e5C206;

    /// @notice Deposit USDC to HyperCore via CoreDepositWallet
    /// @param amount Amount of USDC to deposit (6 decimals)
    function depositToHyperCore(uint256 amount) external onlyRole(KEEPER_ROLE) {
        _depositToHyperCore(amount);
    }

    /// @notice Set the keeper EOA address for HyperCore deposits
    /// @dev HyperCore only credits EOA addresses, not contracts
    /// @param keeper The keeper EOA address
    function setKeeperCoreAddress(address keeper) external onlyRole(DEFAULT_ADMIN_ROLE) {
        require(keeper != address(0), "Zero address");
        require(keeper.code.length == 0, "Must be EOA"); // Ensure it's not a contract
        keeperCoreAddress = keeper;
        emit KeeperCoreAddressSet(keeper);
    }

    /// @notice Admin: Emergency deposit USDC to HyperCore (keeper's account)
    /// @param amount Amount of USDC to deposit (6 decimals)
    function emergencyDepositToHyperCore(uint256 amount) external onlyRole(DEFAULT_ADMIN_ROLE) {
        _depositToHyperCore(amount);
    }

    /// @dev destinationDex values
    uint32 internal constant DESTINATION_PERPS = 0;
    uint32 internal constant DESTINATION_SPOT = type(uint32).max; // 4294967295

    function _depositToHyperCore(uint256 amount) internal {
        _depositToHyperCoreWithDex(amount, DESTINATION_SPOT);
    }

    function _depositToHyperCoreWithDex(uint256 amount, uint32 destinationDex) internal {
        require(amount > 0, "Zero amount");
        require(keeperCoreAddress != address(0), "Keeper core address not set");
        // Step 1: Approve USDC to CoreDepositWallet
        usdc.forceApprove(CORE_DEPOSIT_WALLET, amount);
        // Step 2: Call depositFor() to deposit to keeper's HyperCore account
        // HyperCore only credits EOA addresses, so we deposit to keeperCoreAddress
        ICoreDepositWallet(CORE_DEPOSIT_WALLET).depositFor(keeperCoreAddress, amount, destinationDex);
        emit DepositedToHyperCore(amount);
    }

    /// @notice Admin: Deposit to perp account on HyperCore
    function emergencyDepositToHyperCorePerp(uint256 amount) external onlyRole(DEFAULT_ADMIN_ROLE) {
        _depositToHyperCoreWithDex(amount, DESTINATION_PERPS);
    }

    event DepositedToHyperCore(uint256 amount);

    /// @notice Deposit any token to HyperCore via CoreDepositWallet
    /// @param token Token address to deposit
    /// @param amount Amount to deposit
    function depositTokenToHyperCore(address token, uint256 amount) external onlyRole(DEFAULT_ADMIN_ROLE) {
        require(amount > 0, "Zero amount");
        IERC20(token).safeTransfer(CORE_DEPOSIT_WALLET, amount);
        emit TokenDepositedToHyperCore(token, amount);
    }

    event TokenDepositedToHyperCore(address indexed token, uint256 amount);

    /// @notice Withdraw USDC from HyperCore to this contract (HyperEVM)
    /// @dev Uses CoreWriter spotSend action (ID 6)
    /// @param amount Amount in wei (8 decimals on HyperCore)
    function withdrawFromHyperCore(uint64 amount) external onlyRole(KEEPER_ROLE) {
        _withdrawFromHyperCore(amount);
    }

    /// @notice Admin: Emergency withdraw USDC from HyperCore to HyperEVM
    /// @param amount Amount in wei (8 decimals on HyperCore)
    function emergencyWithdrawFromHyperCore(uint64 amount) external onlyRole(DEFAULT_ADMIN_ROLE) {
        _withdrawFromHyperCore(amount);
    }

    function _withdrawFromHyperCore(uint64 amount) internal {
        require(amount > 0, "Zero amount");
        // spotSend: destination must be this contract's address
        // token 0 = USDC
        CoreWriterLib.spotSend(address(this), 0, amount);
        emit WithdrawnFromHyperCore(amount);
    }

    event WithdrawnFromHyperCore(uint64 amount);

    /// @notice Transfer USD between Spot and Perp margins in HyperCore
    /// @param amount Amount in USD (6 decimals)
    /// @param toPerp True = Spot → Perp, False = Perp → Spot
    function transferUsdClass(uint64 amount, bool toPerp) external onlyRole(KEEPER_ROLE) {
        _transferUsdClass(amount, toPerp);
    }

    /// @notice Admin: Emergency USD class transfer
    /// @param amount Amount in USD (6 decimals)
    /// @param toPerp True = Spot → Perp, False = Perp → Spot
    function emergencyTransferUsdClass(uint64 amount, bool toPerp) external onlyRole(DEFAULT_ADMIN_ROLE) {
        _transferUsdClass(amount, toPerp);
    }

    function _transferUsdClass(uint64 amount, bool toPerp) internal {
        require(amount > 0, "Zero amount");
        CoreWriterLib.usdClassTransfer(l1Read, amount, toPerp);
        emit UsdClassTransferred(amount, toPerp);
    }

    event UsdClassTransferred(uint64 amount, bool toPerp);

    /// @notice Admin: Emergency withdraw ERC20 tokens from this contract
    /// @param token Token address
    /// @param to Recipient address
    /// @param amount Amount to withdraw
    function emergencyWithdrawToken(address token, address to, uint256 amount) external onlyRole(DEFAULT_ADMIN_ROLE) {
        require(to != address(0), "Zero address");
        IERC20(token).safeTransfer(to, amount);
        emit EmergencyWithdraw(token, to, amount);
    }

    event EmergencyWithdraw(address indexed token, address indexed to, uint256 amount);

    /// @notice Register an API wallet for off-chain operations
    /// @param wallet EOA address to authorize as agent
    /// @param name Human-readable name (empty string = primary agent)
    function registerAgentWallet(
        address wallet,
        string calldata name
    ) external onlyRole(DEFAULT_ADMIN_ROLE) {
        CoreWriterLib.addApiWallet(wallet, name);
        emit AgentWalletRegistered(wallet, name);
    }

    function pause() external onlyRole(GUARDIAN_ROLE) {
        _pause();
    }

    function unpause() external onlyRole(DEFAULT_ADMIN_ROLE) {
        _unpause();
    }

    // ============ Internal ============

    function _getPositionState() internal view returns (PositionLib.PositionState memory) {
        return PositionLib.PositionState({
            l1Read: l1Read,
            perpAsset: perpAsset,
            spotMarket: spotMarket,
            spotToken: spotToken
        });
    }

    function _getReconcilerState() internal view returns (StateReconcilerLib.ReconcilerState memory) {
        return StateReconcilerLib.ReconcilerState({
            l1Read: l1Read,
            perpAsset: perpAsset,
            spotMarket: spotMarket,
            spotToken: spotToken
        });
    }

    function _getRebalanceState() internal view returns (RebalanceLib.RebalanceState memory) {
        return RebalanceLib.RebalanceState({
            l1Read: l1Read,
            perpAsset: perpAsset,
            spotMarket: spotMarket,
            spotToken: spotToken,
            config: rebalanceConfig
        });
    }
}
