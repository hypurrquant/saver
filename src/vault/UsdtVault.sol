// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

import {AccessControlEnumerableUpgradeable} from
    "@openzeppelin/contracts-upgradeable/access/extensions/AccessControlEnumerableUpgradeable.sol";
import {PausableUpgradeable} from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";

import {IL1Read} from "../interfaces/IL1Read.sol";
import {IDnUsdtToken} from "../interfaces/IDnUsdtToken.sol";
import {CoreWriterLib} from "../hypercore/CoreWriterLib.sol";
import {ICoreWriter} from "../interfaces/ICoreWriter.sol";
import {ActionEncoder} from "../libraries/ActionEncoder.sol";
import {WithdrawalQueueLib} from "./WithdrawalQueueLib.sol";
import {IStrategyExecutor} from "../strategy/IStrategyExecutor.sol";

/// @title UsdtVault
/// @notice ERC4626-style vault for USDT delta-neutral strategy on Hyperliquid
/// @dev Uses native transfer to system address for HyperCore deposits
contract UsdtVault is
    AccessControlEnumerableUpgradeable,
    PausableUpgradeable,
    ReentrancyGuard,
    UUPSUpgradeable
{
    using SafeERC20 for IERC20;
    using Math for uint256;
    using SafeCast for uint256;

    // ============ Roles ============

    bytes32 public constant KEEPER_ROLE = keccak256("KEEPER_ROLE");
    bytes32 public constant GUARDIAN_ROLE = keccak256("GUARDIAN_ROLE");
    bytes32 public constant ADMIN_ROLE = keccak256("ADMIN_ROLE");

    // ============ Constants ============

    uint256 public constant BPS_DENOMINATOR = 10000;
    uint256 public constant MAX_PERFORMANCE_FEE_BPS = 3000;  // Max 30%
    uint256 public constant MAX_BUFFER_RATIO_BPS = 5000;     // Max 50%
    uint256 public constant MAX_BALANCE_CHANGE_BPS = 5000;   // Max 50% change per setHyperCoreBalance call

    /// @notice Virtual offset to prevent first depositor attack (10^6 for 6-decimal token)
    uint256 private constant VIRTUAL_SHARES = 1e6;
    uint256 private constant VIRTUAL_ASSETS = 1e6;

    // ============ Immutable-like State (set once in initialize) ============

    /// @notice The underlying asset (USDT)
    IERC20 public usdt;

    /// @notice The share token (dnUSDT)
    IDnUsdtToken public shareToken;

    /// @notice L1 read adapter for HyperCore queries
    IL1Read public l1Read;

    /// @notice System address for USDT on HyperCore (0x20...{token_index})
    address public usdtSystemAddress;

    /// @notice USDT token index on HyperCore
    uint32 public usdtTokenIndex;

    /// @notice Perp asset index for delta-neutral strategy
    uint32 public perpAsset;

    /// @notice Spot market index
    uint32 public spotMarket;

    /// @notice Spot token index
    uint32 public spotToken;

    // ============ State Variables ============

    /// @notice Fee recipient address
    address public feeRecipient;

    /// @notice High water mark for performance fee calculation
    uint256 public highWaterMark;

    /// @notice Total USDT deposited to HyperCore
    uint256 public hyperCoreBalance;

    /// @notice Withdrawal queue state
    WithdrawalQueueLib.QueueState internal withdrawalQueue;

    // ============ Configurable Parameters ============

    /// @notice Buffer ratio in BPS (default 10%)
    uint256 public bufferRatioBps;

    /// @notice Performance fee in BPS (default 10%)
    uint256 public performanceFeeBps;

    /// @notice Maximum total deposit cap (0 = unlimited)
    uint256 public maxTotalDeposit;

    /// @notice Maximum deposit per user (0 = unlimited)
    uint256 public maxUserDeposit;

    /// @notice User deposit tracking
    mapping(address => uint256) public userDeposits;

    /// @notice Strategy executor contract for delta-neutral operations
    IStrategyExecutor public strategy;

    /// @notice Whether to include strategy position value in totalAssets
    bool public includePositionValue;

    // ============ Depositor Tracking ============

    /// @notice All deposit records
    DepositRecord[] private _depositRecords;

    /// @notice Unique depositor addresses
    address[] private _depositors;

    /// @notice Whether address has deposited before
    mapping(address => bool) public isDepositor;

    /// @notice Deposit record indices per user
    mapping(address => uint256[]) private _userDepositIndices;

    /// @notice All withdraw records
    WithdrawRecord[] private _withdrawRecords;

    /// @notice Withdraw record indices per user
    mapping(address => uint256[]) private _userWithdrawIndices;

    // ============ Events ============

    event Deposited(address indexed user, uint256 assets, uint256 shares);
    event DepositedToHyperCore(uint256 amount);
    event WithdrawnFromHyperCore(uint256 amount);
    event WithdrawRequested(address indexed user, uint256 requestId, uint256 shares);
    event WithdrawClaimed(address indexed user, uint256 requestId, uint256 shares, uint256 assets);
    event WithdrawCancelled(address indexed user, uint256 requestId, uint256 shares);
    event EmergencyWithdrawClaimed(address indexed user, uint256 requestId, uint256 shares, uint256 assets);
    event YieldHarvested(uint256 yield, uint256 feeShares);
    event HighWaterMarkUpdated(uint256 oldHWM, uint256 newHWM);
    event AgentWalletRegistered(address indexed wallet, string name);
    event HyperCoreBalanceUpdated(uint256 newBalance);
    event BufferRatioUpdated(uint256 oldRatio, uint256 newRatio);
    event PerformanceFeeUpdated(uint256 oldFee, uint256 newFee);
    event WithdrawalDelayUpdated(uint256 oldDelay, uint256 newDelay);
    event MaxTotalDepositUpdated(uint256 oldMax, uint256 newMax);
    event MaxUserDepositUpdated(uint256 oldMax, uint256 newMax);
    event FeeRecipientUpdated(address indexed oldRecipient, address indexed newRecipient);
    event StrategyUpdated(address indexed oldStrategy, address indexed newStrategy);
    event IncludePositionValueUpdated(bool oldValue, bool newValue);

    // ============ Errors ============

    error ZeroAmount();
    error ZeroAddress();
    error InsufficientShares(uint256 balance, uint256 amount);
    error InsufficientHyperCoreBalance(uint256 available, uint256 requested);
    error ExceedsMaxTotalDeposit(uint256 totalAfter, uint256 max);
    error ExceedsMaxUserDeposit(uint256 userAfter, uint256 max);
    error InvalidParameter();

    // ============ Structs ============

    struct DepositRecord {
        address depositor;
        uint256 assets;
        uint256 shares;
        uint256 timestamp;
    }

    struct WithdrawRecord {
        address user;
        uint256 assets;
        uint256 shares;
        uint256 timestamp;
    }

    struct InitParams {
        address usdt;               // USDT ERC20 on HyperEVM
        address shareToken;         // dnUSDT token address
        address l1ReadAdapter;      // L1Read precompile adapter
        address usdtSystemAddress;  // 0x20...{token_index} for USDT
        uint32 usdtTokenIndex;      // USDT token index on HyperCore
        uint32 perpAsset;           // Perp asset index (e.g., HYPE = 159)
        uint32 spotMarket;          // Spot market index
        uint32 spotToken;           // Spot token index
        address admin;
        address keeper;
        address guardian;
        address feeRecipient;
    }

    // ============ Initialization ============

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// @notice Initialize the vault
    /// @param params Initialization parameters
    function initialize(InitParams calldata params) external initializer {
        __AccessControlEnumerable_init();
        __Pausable_init();

        if (params.usdt == address(0)) revert ZeroAddress();
        if (params.shareToken == address(0)) revert ZeroAddress();
        if (params.l1ReadAdapter == address(0)) revert ZeroAddress();
        if (params.usdtSystemAddress == address(0)) revert ZeroAddress();
        if (params.feeRecipient == address(0)) revert ZeroAddress();

        usdt = IERC20(params.usdt);
        shareToken = IDnUsdtToken(params.shareToken);
        l1Read = IL1Read(params.l1ReadAdapter);
        usdtSystemAddress = params.usdtSystemAddress;
        usdtTokenIndex = params.usdtTokenIndex;
        perpAsset = params.perpAsset;
        spotMarket = params.spotMarket;
        spotToken = params.spotToken;
        feeRecipient = params.feeRecipient;

        _grantRole(DEFAULT_ADMIN_ROLE, params.admin);
        _grantRole(ADMIN_ROLE, params.admin);
        _grantRole(KEEPER_ROLE, params.keeper);
        _grantRole(GUARDIAN_ROLE, params.guardian);

        highWaterMark = 1e18; // 1.0 initial price per share
        bufferRatioBps = 1000; // 10% default
        performanceFeeBps = 1000; // 10% default
    }

    // ============ ERC4626-style View Functions ============

    /// @notice Returns the underlying asset (USDT)
    function asset() public view returns (address) {
        return address(usdt);
    }

    /// @notice Total assets including EVM balance, HyperCore balance, and optional position value
    /// @dev Position value includes unrealized PnL from delta-neutral strategy
    function totalAssets() public view returns (uint256) {
        uint256 evmBalance = usdt.balanceOf(address(this));
        uint256 total = evmBalance + hyperCoreBalance;

        // Include strategy position value if enabled and strategy is set
        if (includePositionValue && address(strategy) != address(0)) {
            try strategy.getStrategyValue() returns (uint256 positionValue) {
                total += positionValue;
            } catch {
                // If strategy call fails, just use tracked balances
            }
        }

        return total;
    }

    /// @notice Total supply of share tokens
    function totalSupply() public view returns (uint256) {
        return shareToken.totalSupply();
    }

    /// @notice Balance of share tokens for an account
    function balanceOf(address account) public view returns (uint256) {
        return shareToken.balanceOf(account);
    }

    /// @notice Convert assets to shares (uses virtual offset to prevent first depositor attack)
    function convertToShares(uint256 assets) public view returns (uint256) {
        return assets.mulDiv(totalSupply() + VIRTUAL_SHARES, totalAssets() + VIRTUAL_ASSETS, Math.Rounding.Floor);
    }

    /// @notice Convert shares to assets (uses virtual offset to prevent first depositor attack)
    function convertToAssets(uint256 shares) public view returns (uint256) {
        return shares.mulDiv(totalAssets() + VIRTUAL_ASSETS, totalSupply() + VIRTUAL_SHARES, Math.Rounding.Floor);
    }

    /// @notice Preview deposit (shares to be minted)
    function previewDeposit(uint256 assets) public view returns (uint256) {
        return convertToShares(assets);
    }

    /// @notice Preview redeem (assets to be received)
    function previewRedeem(uint256 shares) public view returns (uint256) {
        return convertToAssets(shares);
    }

    // ============ Deposit Functions ============

    /// @notice Deposit USDT and receive dnUSDT shares
    /// @param assets Amount of USDT to deposit
    /// @param receiver Address to receive share tokens
    /// @return shares Amount of shares minted
    function deposit(
        uint256 assets,
        address receiver
    ) public nonReentrant whenNotPaused returns (uint256 shares) {
        if (assets == 0) revert ZeroAmount();

        // Check deposit caps
        _checkDepositCaps(receiver, assets);

        shares = previewDeposit(assets);

        // Transfer USDT from sender to vault
        usdt.safeTransferFrom(msg.sender, address(this), assets);

        // Track user deposits
        userDeposits[receiver] += assets;

        // Mint share tokens to receiver
        shareToken.mint(receiver, shares);

        // Record deposit history
        _recordDeposit(receiver, assets, shares);

        emit Deposited(receiver, assets, shares);
    }

    /// @notice Check deposit caps
    function _checkDepositCaps(address user, uint256 assets) internal view {
        // Check total deposit cap
        if (maxTotalDeposit > 0) {
            uint256 totalAfter = totalAssets() + assets;
            if (totalAfter > maxTotalDeposit) {
                revert ExceedsMaxTotalDeposit(totalAfter, maxTotalDeposit);
            }
        }

        // Check user deposit cap
        if (maxUserDeposit > 0) {
            uint256 userAfter = userDeposits[user] + assets;
            if (userAfter > maxUserDeposit) {
                revert ExceedsMaxUserDeposit(userAfter, maxUserDeposit);
            }
        }
    }

    /// @notice Mint exact shares by depositing USDT
    /// @param shares Amount of shares to mint
    /// @param receiver Address to receive share tokens
    /// @return assets Amount of USDT deposited
    function mint(
        uint256 shares,
        address receiver
    ) public nonReentrant whenNotPaused returns (uint256 assets) {
        if (shares == 0) revert ZeroAmount();

        assets = convertToAssets(shares);

        // Check deposit caps
        _checkDepositCaps(receiver, assets);

        // Transfer USDT from sender to vault
        usdt.safeTransferFrom(msg.sender, address(this), assets);

        // Track user deposits
        userDeposits[receiver] += assets;

        // Mint share tokens to receiver
        shareToken.mint(receiver, shares);

        // Record deposit history
        _recordDeposit(receiver, assets, shares);

        emit Deposited(receiver, assets, shares);
    }

    // ============ HyperCore Transfer Functions ============

    /// @notice Deposit USDT to HyperCore using native transfer
    /// @dev Transfers USDT to system address, which credits this contract on HyperCore
    /// @param amount Amount of USDT to deposit (6 decimals)
    function depositToHyperCore(uint256 amount) external onlyRole(KEEPER_ROLE) nonReentrant {
        _depositToHyperCore(amount);
    }

    /// @notice Admin: Emergency deposit to HyperCore
    function emergencyDepositToHyperCore(uint256 amount) external onlyRole(ADMIN_ROLE) nonReentrant {
        _depositToHyperCore(amount);
    }

    function _depositToHyperCore(uint256 amount) internal {
        if (amount == 0) revert ZeroAmount();

        uint256 evmBalance = usdt.balanceOf(address(this));
        if (evmBalance < amount) revert InsufficientHyperCoreBalance(evmBalance, amount);

        // Native transfer: send USDT to system address
        // This credits the vault's address on HyperCore
        usdt.safeTransfer(usdtSystemAddress, amount);

        // Track HyperCore balance
        hyperCoreBalance += amount;

        emit DepositedToHyperCore(amount);
    }

    /// @notice Update HyperCore balance from actual L1 state
    /// @dev Called by keeper to sync tracked balance with actual
    function syncHyperCoreBalance() external onlyRole(KEEPER_ROLE) {
        // Query actual spot balance from L1Read
        IL1Read.SpotBalance memory bal = l1Read.spotBalance(address(this), usdtTokenIndex);

        // Convert from 8 decimals to 6 decimals
        // Note: balance can be negative if borrowed, treat as 0
        uint256 actualBalance = bal.balance > 0 ? uint256(uint64(int64(bal.balance))) / 100 : 0;

        hyperCoreBalance = actualBalance;
        emit HyperCoreBalanceUpdated(actualBalance);
    }

    /// @notice Withdraw USDT from HyperCore to EVM
    /// @dev Uses CoreWriter spotSend action (ID 6)
    /// @param amount Amount to withdraw (6 decimals)
    /// @notice Withdraw from HyperCore to msg.sender (Keeper)
    /// @dev Keeper must then transfer tokens back to vault on EVM
    /// @param amount Amount to withdraw (6 decimals)
    function withdrawFromHyperCore(uint256 amount) external onlyRole(KEEPER_ROLE) nonReentrant {
        _withdrawFromHyperCore(amount, msg.sender);
    }

    /// @notice Emergency withdraw from HyperCore (Admin only)
    /// @param amount Amount to withdraw (6 decimals)
    /// @param recipient Address to receive tokens on EVM (cannot be this contract due to self-transfer restriction)
    function emergencyWithdrawFromHyperCore(uint256 amount, address recipient) external onlyRole(ADMIN_ROLE) nonReentrant {
        _withdrawFromHyperCore(amount, recipient);
    }

    /// @notice Withdraw from HyperCore to a specified recipient
    /// @dev HyperCore does not allow self-transfer, so recipient must be different from this contract
    /// @param amount Amount to withdraw (6 decimals)
    /// @param recipient Address to receive tokens on EVM
    function withdrawFromHyperCoreTo(uint256 amount, address recipient) external onlyRole(KEEPER_ROLE) nonReentrant {
        _withdrawFromHyperCore(amount, recipient);
    }

    function _withdrawFromHyperCore(uint256 amount, address recipient) internal {
        if (amount == 0) revert ZeroAmount();
        if (recipient == address(0)) revert ZeroAddress();
        if (recipient == address(this)) revert("Cannot self-transfer on HyperCore");
        if (amount > hyperCoreBalance) revert InsufficientHyperCoreBalance(hyperCoreBalance, amount);

        // Convert from 6 decimals to 8 decimals for HyperCore (safe cast)
        uint64 amountIn8Decimals = (amount * 100).toUint64();

        // spotSend: send tokens from HyperCore to recipient's EVM address
        // Recipient must then transfer back to vault on EVM
        // Token index 268 = USDT0 = 0x10C
        CoreWriterLib.spotSend(recipient, uint64(usdtTokenIndex), amountIn8Decimals);

        // Update tracked balance
        hyperCoreBalance -= amount;

        emit WithdrawnFromHyperCore(amount);
    }

    /// @notice Manually set HyperCore balance (for untracked deposits)
    /// @dev Use when funds were sent directly to vault on HyperCore without going through deposit.
    ///      Change is capped at MAX_BALANCE_CHANGE_BPS (50%) to prevent share price manipulation.
    ///      For larger corrections, call multiple times or use emergencySetHyperCoreBalance.
    /// @param newBalance New HyperCore balance (6 decimals)
    function setHyperCoreBalance(uint256 newBalance) external onlyRole(ADMIN_ROLE) {
        uint256 oldBalance = hyperCoreBalance;
        // Cap change to prevent share price manipulation
        if (oldBalance > 0) {
            uint256 diff = newBalance > oldBalance ? newBalance - oldBalance : oldBalance - newBalance;
            uint256 maxChange = (oldBalance * MAX_BALANCE_CHANGE_BPS) / BPS_DENOMINATOR;
            require(diff <= maxChange, "Change exceeds 50% cap");
        }
        hyperCoreBalance = newBalance;
        emit HyperCoreBalanceUpdated(newBalance);
    }

    /// @notice Emergency uncapped balance set (requires ADMIN_ROLE + paused state)
    function emergencySetHyperCoreBalance(uint256 newBalance) external onlyRole(ADMIN_ROLE) {
        require(paused(), "Must be paused");
        hyperCoreBalance = newBalance;
        emit HyperCoreBalanceUpdated(newBalance);
    }

    /// @notice Withdraw from HyperCore to Vault's EVM balance via system address
    /// @dev Uses spotSend to system address which should credit Vault's EVM balance
    /// @param amount Amount to withdraw (6 decimals)
    function withdrawFromHyperCoreToEVM(uint256 amount) external onlyRole(KEEPER_ROLE) nonReentrant {
        if (amount == 0) revert ZeroAmount();
        if (amount > hyperCoreBalance) revert InsufficientHyperCoreBalance(hyperCoreBalance, amount);

        // Convert from 6 decimals to 8 decimals for HyperCore (safe cast)
        uint64 amountIn8Decimals = (amount * 100).toUint64();

        // spotSend to system address should withdraw from HyperCore to Vault's EVM balance
        // According to docs: "spotSend with system address as destination transfers from HyperCore to HyperEVM"
        CoreWriterLib.spotSend(usdtSystemAddress, uint64(usdtTokenIndex), amountIn8Decimals);

        // Update tracked balance
        hyperCoreBalance -= amount;

        emit WithdrawnFromHyperCore(amount);
    }

    // ============ Withdrawal Functions ============

    /// @notice Request a withdrawal (starts timelock)
    /// @dev Shares are locked (transferred to vault) at request time.
    ///      Assets are calculated at claim time using current price.
    /// @param shares Shares to withdraw
    /// @return requestId Withdrawal request ID
    function requestWithdraw(
        uint256 shares
    ) external nonReentrant whenNotPaused returns (uint256 requestId) {
        if (shares == 0) revert ZeroAmount();

        uint256 userBalance = shareToken.balanceOf(msg.sender);
        if (userBalance < shares) revert InsufficientShares(userBalance, shares);

        // Lock shares: transfer from user to vault without requiring approval
        // Uses vaultTransferFrom (MINTER_ROLE privilege) so users don't need to approve beforehand
        shareToken.vaultTransferFrom(msg.sender, address(this), shares);

        // Enqueue withdrawal (only stores shares, assets calculated at claim time)
        requestId = WithdrawalQueueLib.enqueue(
            withdrawalQueue,
            msg.sender,
            shares
        );

        emit WithdrawRequested(msg.sender, requestId, shares);
    }

    /// @notice Mark withdrawal as ready (Keeper)
    /// @dev Called after Keeper has processed HyperCore -> EVM transfer
    function markWithdrawalReady(uint256 requestId) external onlyRole(KEEPER_ROLE) {
        WithdrawalQueueLib.markReady(withdrawalQueue, requestId);
    }

    /// @notice Mark multiple withdrawals as ready (Keeper)
    /// @dev Batch operation for efficiency
    function batchMarkWithdrawalsReady(uint256[] calldata requestIds) external onlyRole(KEEPER_ROLE) {
        require(requestIds.length <= 50, "Batch too large");
        for (uint256 i = 0; i < requestIds.length; i++) {
            WithdrawalQueueLib.markReady(withdrawalQueue, requestIds[i]);
        }
    }

    /// @notice Claim a ready withdrawal after timelock
    /// @dev Burns shares first, then calculates assets to avoid locked shares inflating totalSupply
    function claimWithdraw(uint256 requestId) external nonReentrant {
        // Process claim (updates state, returns shares)
        uint256 shares = WithdrawalQueueLib.processClaim(
            withdrawalQueue,
            requestId,
            msg.sender,
            false  // Do not skip timelock
        );

        // Calculate assets while locked shares are still in supply (correct ratio)
        uint256 assets = convertToAssets(shares);

        // Burn locked shares after calculation
        shareToken.burn(shares);

        // Transfer USDT to user
        usdt.safeTransfer(msg.sender, assets);

        // Record withdraw history
        _recordWithdraw(msg.sender, assets, shares);

        emit WithdrawClaimed(msg.sender, requestId, shares, assets);
    }

    /// @notice Admin: Emergency claim for a user (bypasses timelock)
    /// @dev Used when funds are ready but user can't wait for timelock
    /// @param requestId Withdrawal request ID
    function emergencyClaimWithdraw(uint256 requestId) external onlyRole(ADMIN_ROLE) nonReentrant {
        // Process emergency claim (bypasses all checks except claimed)
        (address user, uint256 shares) = WithdrawalQueueLib.processEmergencyClaim(
            withdrawalQueue,
            requestId
        );

        // Calculate assets at claim time using current price
        uint256 assets = previewRedeem(shares);

        // Burn locked shares from vault
        shareToken.burn(shares);

        // Transfer USDT to user (not caller)
        usdt.safeTransfer(user, assets);

        // Record withdraw history
        _recordWithdraw(user, assets, shares);

        emit EmergencyWithdrawClaimed(user, requestId, shares, assets);
    }

    /// @notice Cancel a pending withdrawal (before ready)
    /// @dev Returns locked shares to user
    function cancelWithdraw(uint256 requestId) external nonReentrant {
        uint256 shares = WithdrawalQueueLib.cancel(withdrawalQueue, requestId, msg.sender);

        // Transfer locked shares back to user (not mint)
        bool success = shareToken.transfer(msg.sender, shares);
        require(success, "Share transfer failed");

        emit WithdrawCancelled(msg.sender, requestId, shares);
    }

    // ============ Yield Harvesting ============

    /// @notice Harvest yield and collect performance fee
    /// @dev highWaterMark is recalculated AFTER fee mint to prevent repeated extraction
    function harvestYield() external onlyRole(KEEPER_ROLE) nonReentrant {
        uint256 currentAssets = totalAssets();
        uint256 currentSupply = totalSupply();

        if (currentSupply == 0) return;

        uint256 currentPricePerShare = (currentAssets * 1e18) / currentSupply;

        if (currentPricePerShare > highWaterMark) {
            // Calculate yield
            uint256 yieldPerShare = currentPricePerShare - highWaterMark;
            uint256 totalYield = (yieldPerShare * currentSupply) / 1e18;

            // Calculate fee using configurable rate
            uint256 feeAmount = (totalYield * performanceFeeBps) / BPS_DENOMINATOR;
            uint256 feeShares = previewDeposit(feeAmount);

            // Mint fee shares to recipient
            if (feeShares > 0) {
                shareToken.mint(feeRecipient, feeShares);
            }

            // Recalculate highWaterMark AFTER fee mint to reflect diluted price
            // This prevents repeated fee extraction via setHyperCoreBalance manipulation
            uint256 newSupply = totalSupply();
            uint256 newPricePerShare = (currentAssets * 1e18) / newSupply;

            uint256 oldHWM = highWaterMark;
            highWaterMark = newPricePerShare;

            emit YieldHarvested(totalYield, feeShares);
            emit HighWaterMarkUpdated(oldHWM, highWaterMark);
        }
    }

    // ============ Emergency Functions ============

    /// @notice Pause the vault
    function pause() external onlyRole(GUARDIAN_ROLE) {
        _pause();
    }

    /// @notice Unpause the vault
    function unpause() external onlyRole(ADMIN_ROLE) {
        _unpause();
    }

    /// @notice Emergency withdraw any token (requires paused state)
    function emergencyWithdrawToken(
        address token,
        address to,
        uint256 amount
    ) external onlyRole(ADMIN_ROLE) {
        require(paused(), "Must be paused");
        if (to == address(0)) revert ZeroAddress();
        IERC20(token).safeTransfer(to, amount);
    }

    // ============ CoreWriter Functions ============

    /// @notice Transfer USD between Spot and Perp classes on HyperCore
    /// @param amount Amount in USD (6 decimals)
    /// @param toPerp True = Spot → Perp, False = Perp → Spot
    function transferUsdClass(uint64 amount, bool toPerp) external onlyRole(KEEPER_ROLE) {
        require(amount > 0, "Zero amount");
        // Direct CoreWriter call without L1Read verification (precompile may not be available)
        bytes memory action = ActionEncoder.encodeUsdClassTransfer(amount, toPerp);
        ICoreWriter(0x3333333333333333333333333333333333333333).sendRawAction(action);
        emit UsdClassTransferred(amount, toPerp);
    }

    event UsdClassTransferred(uint64 amount, bool toPerp);

    // ============ Admin Functions ============

    /// @notice Register or renew an agent wallet for off-chain operations
    /// @dev API wallets have expiration (validUntil), Admin must renew before expiry
    /// @param wallet Wallet address to authorize
    /// @param name Human-readable name
    function registerAgentWallet(
        address wallet,
        string calldata name
    ) external onlyRole(ADMIN_ROLE) {
        CoreWriterLib.addApiWallet(wallet, name);
        emit AgentWalletRegistered(wallet, name);
    }

    /// @notice Set L1Read adapter address
    /// @param newL1Read New L1ReadAdapter contract address
    function setL1Read(address newL1Read) external onlyRole(ADMIN_ROLE) {
        if (newL1Read == address(0)) revert ZeroAddress();
        l1Read = IL1Read(newL1Read);
        emit L1ReadUpdated(newL1Read);
    }

    event L1ReadUpdated(address newL1Read);

    /// @notice Set fee recipient address
    function setFeeRecipient(address newFeeRecipient) external onlyRole(ADMIN_ROLE) {
        if (newFeeRecipient == address(0)) revert ZeroAddress();
        address oldRecipient = feeRecipient;
        feeRecipient = newFeeRecipient;
        emit FeeRecipientUpdated(oldRecipient, newFeeRecipient);
    }

    /// @notice Set buffer ratio (in BPS)
    /// @param newRatio New buffer ratio (e.g., 1000 = 10%)
    function setBufferRatio(uint256 newRatio) external onlyRole(ADMIN_ROLE) {
        if (newRatio > MAX_BUFFER_RATIO_BPS) revert InvalidParameter();
        uint256 oldRatio = bufferRatioBps;
        bufferRatioBps = newRatio;
        emit BufferRatioUpdated(oldRatio, newRatio);
    }

    /// @notice Set performance fee (in BPS)
    /// @param newFee New performance fee (e.g., 1000 = 10%)
    function setPerformanceFee(uint256 newFee) external onlyRole(ADMIN_ROLE) {
        if (newFee > MAX_PERFORMANCE_FEE_BPS) revert InvalidParameter();
        uint256 oldFee = performanceFeeBps;
        performanceFeeBps = newFee;
        emit PerformanceFeeUpdated(oldFee, newFee);
    }

    /// @notice Set withdrawal timelock duration
    /// @param newDelay New delay in seconds (min 1h, max 7d)
    function setWithdrawalTimelock(uint256 newDelay) external onlyRole(ADMIN_ROLE) {
        uint256 oldDelay = WithdrawalQueueLib.getWithdrawalDelay(withdrawalQueue);
        WithdrawalQueueLib.setWithdrawalDelay(withdrawalQueue, newDelay);
        emit WithdrawalDelayUpdated(oldDelay, newDelay);
    }

    /// @notice Set maximum total deposit
    /// @param newMax New maximum (0 = unlimited)
    function setMaxTotalDeposit(uint256 newMax) external onlyRole(ADMIN_ROLE) {
        uint256 oldMax = maxTotalDeposit;
        maxTotalDeposit = newMax;
        emit MaxTotalDepositUpdated(oldMax, newMax);
    }

    /// @notice Set maximum deposit per user
    /// @param newMax New maximum (0 = unlimited)
    function setMaxUserDeposit(uint256 newMax) external onlyRole(ADMIN_ROLE) {
        uint256 oldMax = maxUserDeposit;
        maxUserDeposit = newMax;
        emit MaxUserDepositUpdated(oldMax, newMax);
    }

    /// @notice Set the share token address (for token migration)
    /// @dev Only callable by admin. Use with extreme caution - requires balance migration.
    function setShareToken(address newShareToken) external onlyRole(ADMIN_ROLE) {
        require(paused(), "Must be paused");
        if (newShareToken == address(0)) revert ZeroAddress();
        shareToken = IDnUsdtToken(newShareToken);
    }

    /// @notice Set the strategy executor contract
    /// @param newStrategy Address of the strategy executor (use address(0) to disable)
    function setStrategy(address newStrategy) external onlyRole(ADMIN_ROLE) {
        // Zero address is allowed to disable strategy
        address oldStrategy = address(strategy);
        strategy = IStrategyExecutor(newStrategy);
        // Auto-disable includePositionValue if strategy is cleared
        if (newStrategy == address(0) && includePositionValue) {
            includePositionValue = false;
            emit IncludePositionValueUpdated(true, false);
        }
        emit StrategyUpdated(oldStrategy, newStrategy);
    }

    /// @notice Toggle whether to include position value in totalAssets
    /// @param include True to include position value, false to exclude
    function setIncludePositionValue(bool include) external onlyRole(ADMIN_ROLE) {
        bool oldValue = includePositionValue;
        includePositionValue = include;
        emit IncludePositionValueUpdated(oldValue, include);
    }

    // ============ View Functions ============

    /// @notice Get EVM USDT balance
    function getEvmBalance() public view returns (uint256) {
        return usdt.balanceOf(address(this));
    }

    /// @notice Get tracked HyperCore balance
    function getHyperCoreBalance() public view returns (uint256) {
        return hyperCoreBalance;
    }

    /// @notice Get pending withdrawal info
    function getWithdrawalRequest(
        uint256 requestId
    ) external view returns (WithdrawalQueueLib.WithdrawalRequest memory) {
        return WithdrawalQueueLib.getRequest(withdrawalQueue, requestId);
    }

    /// @notice Get total locked shares for pending withdrawals
    function getTotalLockedShares() external view returns (uint256) {
        return WithdrawalQueueLib.getTotalLockedShares(withdrawalQueue);
    }

    /// @notice Get total pending withdrawal value in assets (at current price)
    function getTotalPendingWithdrawals() external view returns (uint256) {
        uint256 lockedShares = WithdrawalQueueLib.getTotalLockedShares(withdrawalQueue);
        return previewRedeem(lockedShares);
    }

    /// @notice Get current price per share (scaled by 1e18)
    function getCurrentPricePerShare() external view returns (uint256) {
        uint256 supply = totalSupply();
        if (supply == 0) return 1e18;
        return (totalAssets() * 1e18) / supply;
    }

    /// @notice Get pending withdrawal request IDs for a user
    function getUserWithdrawalRequests(address user) external view returns (uint256[] memory) {
        return WithdrawalQueueLib.getUserRequests(withdrawalQueue, user);
    }

    /// @notice Get total withdrawal request count
    function getWithdrawalCount() external view returns (uint256) {
        return WithdrawalQueueLib.getRequestCount(withdrawalQueue);
    }

    /// @notice Get current withdrawal timelock duration
    function getWithdrawalTimelock() external view returns (uint256) {
        return WithdrawalQueueLib.getWithdrawalDelay(withdrawalQueue);
    }

    /// @notice Check if a withdrawal is claimable
    function isWithdrawalClaimable(uint256 requestId) external view returns (bool) {
        return WithdrawalQueueLib.isClaimable(withdrawalQueue, requestId);
    }

    /// @notice Get time remaining until withdrawal is claimable
    function getTimeUntilClaimable(uint256 requestId) external view returns (uint256) {
        return WithdrawalQueueLib.getTimeUntilClaimable(withdrawalQueue, requestId);
    }

    /// @notice Get buffer ratio in BPS
    function getBufferRatio() external view returns (uint256) {
        return bufferRatioBps;
    }

    /// @notice Get performance fee in BPS
    function getPerformanceFee() external view returns (uint256) {
        return performanceFeeBps;
    }

    /// @notice Get circulating supply (total supply minus locked shares in vault)
    /// @dev Locked shares are held by the vault for pending withdrawals
    function getCirculatingSupply() external view returns (uint256) {
        uint256 lockedShares = shareToken.balanceOf(address(this));
        uint256 total = shareToken.totalSupply();
        return total > lockedShares ? total - lockedShares : 0;
    }

    /// @notice Check if withdrawal timelock has expired (but may not be ready)
    function isTimelockExpired(uint256 requestId) external view returns (bool) {
        return WithdrawalQueueLib.isTimelockExpired(withdrawalQueue, requestId);
    }

    /// @notice Get expected USDT amount for a pending withdrawal
    /// @dev Calculates based on current price, actual amount may differ at claim time
    function getExpectedWithdrawalAssets(uint256 requestId) external view returns (uint256) {
        WithdrawalQueueLib.WithdrawalRequest memory req =
            WithdrawalQueueLib.getRequest(withdrawalQueue, requestId);
        if (req.claimed) return 0;
        return previewRedeem(req.shares);
    }

    /// @notice Get user's total value in USDT (shares + pending withdrawals)
    function getUserTotalValue(address user) external view returns (uint256) {
        // Value of held shares
        uint256 heldShares = shareToken.balanceOf(user);
        uint256 heldValue = previewRedeem(heldShares);

        // Value of pending withdrawals (locked shares)
        uint256[] memory requestIds = WithdrawalQueueLib.getUserRequests(withdrawalQueue, user);
        uint256 pendingValue = 0;
        for (uint256 i = 0; i < requestIds.length; i++) {
            WithdrawalQueueLib.WithdrawalRequest memory req =
                WithdrawalQueueLib.getRequest(withdrawalQueue, requestIds[i]);
            if (!req.claimed) {
                pendingValue += previewRedeem(req.shares);
            }
        }

        return heldValue + pendingValue;
    }

    /// @notice Get available buffer (USDT on EVM available for withdrawals)
    function getAvailableBuffer() external view returns (uint256) {
        return usdt.balanceOf(address(this));
    }

    /// @notice Get target buffer amount based on buffer ratio
    function getTargetBufferAmount() external view returns (uint256) {
        return (totalAssets() * bufferRatioBps) / BPS_DENOMINATOR;
    }

    /// @notice Get maximum deposit amount for a user (considering caps)
    function maxDeposit(address user) external view returns (uint256) {
        // Check if paused
        if (paused()) return 0;

        uint256 maxFromTotal = type(uint256).max;
        uint256 maxFromUser = type(uint256).max;

        // Total cap
        if (maxTotalDeposit > 0) {
            uint256 currentTotal = totalAssets();
            maxFromTotal = currentTotal >= maxTotalDeposit ? 0 : maxTotalDeposit - currentTotal;
        }

        // User cap
        if (maxUserDeposit > 0) {
            uint256 currentUser = userDeposits[user];
            maxFromUser = currentUser >= maxUserDeposit ? 0 : maxUserDeposit - currentUser;
        }

        return maxFromTotal < maxFromUser ? maxFromTotal : maxFromUser;
    }

    /// @notice Get maximum shares user can withdraw
    function maxWithdraw(address user) external view returns (uint256) {
        if (paused()) return 0;
        return shareToken.balanceOf(user);
    }

    /// @notice Get user's active (unclaimed) withdrawal count
    function getUserActiveWithdrawalsCount(address user) external view returns (uint256) {
        uint256[] memory requestIds = WithdrawalQueueLib.getUserRequests(withdrawalQueue, user);
        uint256 count = 0;
        for (uint256 i = 0; i < requestIds.length; i++) {
            WithdrawalQueueLib.WithdrawalRequest memory req =
                WithdrawalQueueLib.getRequest(withdrawalQueue, requestIds[i]);
            if (!req.claimed) {
                count++;
            }
        }
        return count;
    }

    /// @notice Calculate how much USDT needs to be moved from HyperCore to EVM
    /// @dev Used by Keeper to determine withdrawal amount
    /// @return deficit Amount that needs to be transferred (0 if buffer is sufficient)
    function getRequiredTransferToEVM() public view returns (uint256 deficit) {
        uint256 pendingWithdrawals = this.getTotalPendingWithdrawals();
        uint256 targetBuffer = this.getTargetBufferAmount();
        uint256 requiredOnEVM = pendingWithdrawals > targetBuffer ? pendingWithdrawals : targetBuffer;

        uint256 currentEVM = usdt.balanceOf(address(this));
        if (currentEVM >= requiredOnEVM) {
            return 0;
        }
        return requiredOnEVM - currentEVM;
    }

    /// @notice Calculate how much position needs to be reduced for pending withdrawals
    /// @dev Returns the notional value that needs to be unwound
    /// @return notionalToClose Amount of delta-neutral position to close (in USD, 6 decimals)
    function getRequiredPositionReduction() external view returns (uint256 notionalToClose) {
        uint256 deficit = getRequiredTransferToEVM();
        if (deficit == 0) return 0;

        // Add 5% buffer for slippage and fees
        return (deficit * 105) / 100;
    }

    /// @notice Get all ready-to-claim withdrawals
    /// @dev Helps Keeper batch process ready withdrawals
    /// @return requestIds Array of request IDs that are ready to claim
    /// @return totalAssetsNeeded Total USDT needed for these withdrawals
    function getReadyWithdrawals() external view returns (
        uint256[] memory requestIds,
        uint256 totalAssetsNeeded
    ) {
        uint256 count = WithdrawalQueueLib.getRequestCount(withdrawalQueue);
        uint256[] memory tempIds = new uint256[](count);
        uint256 readyCount = 0;
        uint256 total = 0;

        for (uint256 i = 0; i < count; i++) {
            if (WithdrawalQueueLib.isClaimable(withdrawalQueue, i)) {
                WithdrawalQueueLib.WithdrawalRequest memory req =
                    WithdrawalQueueLib.getRequest(withdrawalQueue, i);
                if (!req.claimed) {
                    tempIds[readyCount] = i;
                    total += previewRedeem(req.shares);
                    readyCount++;
                }
            }
        }

        // Copy to correctly sized array
        requestIds = new uint256[](readyCount);
        for (uint256 i = 0; i < readyCount; i++) {
            requestIds[i] = tempIds[i];
        }
        totalAssetsNeeded = total;
    }

    /// @notice Get pending withdrawals that are waiting (not yet ready)
    /// @return requestIds Array of pending request IDs
    /// @return totalAssetsNeeded Total USDT needed for these withdrawals
    function getPendingWithdrawals() external view returns (
        uint256[] memory requestIds,
        uint256 totalAssetsNeeded
    ) {
        uint256 count = WithdrawalQueueLib.getRequestCount(withdrawalQueue);
        uint256[] memory tempIds = new uint256[](count);
        uint256 pendingCount = 0;
        uint256 total = 0;

        for (uint256 i = 0; i < count; i++) {
            WithdrawalQueueLib.WithdrawalRequest memory req =
                WithdrawalQueueLib.getRequest(withdrawalQueue, i);
            if (!req.claimed && !req.ready) {
                tempIds[pendingCount] = i;
                total += previewRedeem(req.shares);
                pendingCount++;
            }
        }

        // Copy to correctly sized array
        requestIds = new uint256[](pendingCount);
        for (uint256 i = 0; i < pendingCount; i++) {
            requestIds[i] = tempIds[i];
        }
        totalAssetsNeeded = total;
    }

    /// @notice Get comprehensive keeper action summary
    /// @dev Single call to get all info needed for Keeper decisions
    /// @return evmBalance Current USDT on EVM
    /// @return coreBalance Tracked USDT on HyperCore
    /// @return pendingWithdrawalAmount Total pending withdrawal value
    /// @return readyWithdrawalAmount Total ready-to-claim value
    /// @return requiredTransfer Amount to transfer from HyperCore
    /// @return targetBuffer Target buffer amount
    function getKeeperActionSummary() external view returns (
        uint256 evmBalance,
        uint256 coreBalance,
        uint256 pendingWithdrawalAmount,
        uint256 readyWithdrawalAmount,
        uint256 requiredTransfer,
        uint256 targetBuffer
    ) {
        evmBalance = usdt.balanceOf(address(this));
        coreBalance = hyperCoreBalance;
        pendingWithdrawalAmount = this.getTotalPendingWithdrawals();

        // Calculate ready amount
        (, readyWithdrawalAmount) = this.getReadyWithdrawals();

        requiredTransfer = getRequiredTransferToEVM();
        targetBuffer = this.getTargetBufferAmount();
    }

    /// @notice Get position value from strategy (if set)
    /// @return Position value in USDT (6 decimals)
    function getPositionValue() public view returns (uint256) {
        if (address(strategy) == address(0)) return 0;
        try strategy.getStrategyValue() returns (uint256 value) {
            return value;
        } catch {
            return 0;
        }
    }

    /// @notice Get detailed position info from strategy
    /// @return Position info struct (or empty if no strategy)
    function getPositionInfo() external view returns (IStrategyExecutor.PositionInfo memory) {
        if (address(strategy) == address(0)) {
            return IStrategyExecutor.PositionInfo({
                shortSize: 0,
                longSize: 0,
                netDelta: 0,
                deltaBps: 0,
                strategyValue: 0,
                hasPendingOrders: false
            });
        }
        try strategy.getPositionInfo() returns (IStrategyExecutor.PositionInfo memory info) {
            return info;
        } catch {
            return IStrategyExecutor.PositionInfo({
                shortSize: 0,
                longSize: 0,
                netDelta: 0,
                deltaBps: 0,
                strategyValue: 0,
                hasPendingOrders: false
            });
        }
    }

    /// @notice Get all key vault stats in one call
    /// @return _totalAssets Total USDT in vault
    /// @return _totalSupply Total dnUSDT shares
    /// @return _pricePerShare Current price (1e18 scaled)
    /// @return _evmBalance USDT on EVM
    /// @return _hyperCoreBalance USDT on HyperCore
    /// @return _lockedShares Shares locked for withdrawals
    /// @return _bufferRatio Current buffer ratio in BPS
    function getVaultStats() external view returns (
        uint256 _totalAssets,
        uint256 _totalSupply,
        uint256 _pricePerShare,
        uint256 _evmBalance,
        uint256 _hyperCoreBalance,
        uint256 _lockedShares,
        uint256 _bufferRatio
    ) {
        _totalAssets = totalAssets();
        _totalSupply = totalSupply();
        _pricePerShare = _totalSupply == 0 ? 1e18 : (_totalAssets * 1e18) / _totalSupply;
        _evmBalance = usdt.balanceOf(address(this));
        _hyperCoreBalance = hyperCoreBalance;
        _lockedShares = shareToken.balanceOf(address(this));
        _bufferRatio = bufferRatioBps;
    }

    /// @notice Get extended vault stats including position info
    /// @return evmBalance USDT on EVM
    /// @return coreBalance Tracked USDT on HyperCore
    /// @return positionValue Strategy position value
    /// @return _totalAssets Total assets (sum of above if includePositionValue)
    /// @return _totalSupply Total dnUSDT shares
    /// @return _pricePerShare Price per share (1e18 scaled)
    /// @return _pendingWithdrawals Total pending withdrawal value
    function getExtendedVaultStats() external view returns (
        uint256 evmBalance,
        uint256 coreBalance,
        uint256 positionValue,
        uint256 _totalAssets,
        uint256 _totalSupply,
        uint256 _pricePerShare,
        uint256 _pendingWithdrawals
    ) {
        evmBalance = usdt.balanceOf(address(this));
        coreBalance = hyperCoreBalance;
        positionValue = getPositionValue();
        _totalAssets = totalAssets();
        _totalSupply = totalSupply();
        _pricePerShare = _totalSupply == 0 ? 1e18 : (_totalAssets * 1e18) / _totalSupply;
        _pendingWithdrawals = this.getTotalPendingWithdrawals();
    }

    // ============ Deposit/Withdraw History ============

    function _recordDeposit(address depositor, uint256 assets, uint256 shares) internal {
        if (!isDepositor[depositor]) {
            isDepositor[depositor] = true;
            _depositors.push(depositor);
        }
        _userDepositIndices[depositor].push(_depositRecords.length);
        _depositRecords.push(DepositRecord({
            depositor: depositor,
            assets: assets,
            shares: shares,
            timestamp: block.timestamp
        }));
    }

    function _recordWithdraw(address user, uint256 assets, uint256 shares) internal {
        _userWithdrawIndices[user].push(_withdrawRecords.length);
        _withdrawRecords.push(WithdrawRecord({
            user: user,
            assets: assets,
            shares: shares,
            timestamp: block.timestamp
        }));
    }

    /// @notice Get total number of unique depositors
    function getDepositorCount() external view returns (uint256) {
        return _depositors.length;
    }

    /// @notice Get depositor addresses (paginated)
    function getDepositors(uint256 offset, uint256 limit) external view returns (address[] memory) {
        uint256 len = _depositors.length;
        if (offset >= len) return new address[](0);
        uint256 end = offset + limit > len ? len : offset + limit;
        address[] memory result = new address[](end - offset);
        for (uint256 i = offset; i < end; i++) {
            result[i - offset] = _depositors[i];
        }
        return result;
    }

    /// @notice Get all deposit records (paginated)
    function getDepositHistory(uint256 offset, uint256 limit) external view returns (DepositRecord[] memory) {
        uint256 len = _depositRecords.length;
        if (offset >= len) return new DepositRecord[](0);
        uint256 end = offset + limit > len ? len : offset + limit;
        DepositRecord[] memory result = new DepositRecord[](end - offset);
        for (uint256 i = offset; i < end; i++) {
            result[i - offset] = _depositRecords[i];
        }
        return result;
    }

    /// @notice Get deposit records for a specific user
    function getDepositHistoryByUser(address user) external view returns (DepositRecord[] memory) {
        uint256[] storage indices = _userDepositIndices[user];
        DepositRecord[] memory result = new DepositRecord[](indices.length);
        for (uint256 i = 0; i < indices.length; i++) {
            result[i] = _depositRecords[indices[i]];
        }
        return result;
    }

    /// @notice Get total deposit record count
    function getDepositRecordCount() external view returns (uint256) {
        return _depositRecords.length;
    }

    /// @notice Get all withdraw records (paginated)
    function getWithdrawHistory(uint256 offset, uint256 limit) external view returns (WithdrawRecord[] memory) {
        uint256 len = _withdrawRecords.length;
        if (offset >= len) return new WithdrawRecord[](0);
        uint256 end = offset + limit > len ? len : offset + limit;
        WithdrawRecord[] memory result = new WithdrawRecord[](end - offset);
        for (uint256 i = offset; i < end; i++) {
            result[i - offset] = _withdrawRecords[i];
        }
        return result;
    }

    /// @notice Get withdraw records for a specific user
    function getWithdrawHistoryByUser(address user) external view returns (WithdrawRecord[] memory) {
        uint256[] storage indices = _userWithdrawIndices[user];
        WithdrawRecord[] memory result = new WithdrawRecord[](indices.length);
        for (uint256 i = 0; i < indices.length; i++) {
            result[i] = _withdrawRecords[indices[i]];
        }
        return result;
    }

    /// @notice Get total withdraw record count
    function getWithdrawRecordCount() external view returns (uint256) {
        return _withdrawRecords.length;
    }

    // ============ UUPS ============

    function _authorizeUpgrade(
        address newImplementation
    ) internal override onlyRole(ADMIN_ROLE) {}

    // ============ Storage Gap ============

    uint256[50] private __gap;
}
