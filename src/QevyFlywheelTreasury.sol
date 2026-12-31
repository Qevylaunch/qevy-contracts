// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {QevyToken} from "./QevyToken.sol";
import {SafeTransferLib} from "./SafeTransferLib.sol";
import {XLayerConstants} from "./XLayerConstants.sol";
import {V4MathLib} from "./V4MathLib.sol";

interface IQevyReserveVaultBuy {
    function buyFor(address recipient, uint256 quoteIn, uint256 minTokensOut, uint64 deadline)
        external
        payable
        returns (uint256 tokensOut);
}

/// @title QevyFlywheelTreasury
/// @notice Non-upgradeable multi-asset protocol treasury & flywheel on X Layer (Chain ID 196).
///         - Hard-caps protocol share at 10% (1000 bps) across native OKB and all ERC-20 quote pools.
///         - The 10% protocol share accumulates transparently inside this contract (`protocolFeePool` /
///           `protocolFeePoolERC20`) and can ONLY be allocated by `treasuryAdmin` to any chosen destination
///           (external recipient address, $QEVY buyback-and-burn pool, or veQEVY staker reward pool).
///         - Strictly isolated from user reserves, holder tranches, and locked veQEVY tokens (zero rescue).
contract QevyFlywheelTreasury {
    using SafeTransferLib for address;

    uint16 public constant MAX_PROTOCOL_RAKE_BPS = 1000; // 10% immutable hard cap
    uint16 public constant KEEPER_REBATE_BPS = 100;      // 1% permissionless caller rebate
    uint16 public constant BPS_DENOM = 10000;
    uint64 public constant HOLDER_TRANCHE_EXPIRY = 30 days;
    uint256 private constant REWARD_SCALE = 1e18;
    uint256 private constant USDG_REWARD_SCALE = 1e30; // Prevents 6-dec USDG / 1e27 QEVY truncation

    struct HolderTranche {
        address pool;
        address asset; // address(0) for native OKB, ERC-20 address otherwise
        uint256 epochId;
        uint256 amount;
        uint256 claimed;
        uint64 createdAt;
        uint64 expiresAt;
        bool swept;
    }

    address public immutable factory;
    address public treasuryAdmin;

    address public platformToken;
    address public platformVault;

    // 10% Protocol Treasury Fee Pools (held in contract; destination decided strictly by treasuryAdmin)
    uint256 public protocolFeePool;
    uint256 public totalProtocolFeeReceived;
    mapping(address => uint256) public protocolFeePoolERC20;
    mapping(address => uint256) public totalProtocolFeeReceivedERC20;

    // Dedicated Flywheel Buyback & veQEVY Staker Pools (funded via treasuryAdmin allocation or 30d sweeps)
    uint256 public pendingBuybackYield;
    uint256 public veQevyRewardsPool;
    uint256 public veQevyRewardsPoolUsdg;
    mapping(address => uint256) public pendingBuybackYieldERC20;

    // Permissionless veQEVY dual-asset (OKB + USDG) reward accrual (Synthetix-style)
    uint256 public accRewardPerLocked;
    uint256 public unallocatedVeQevyRewards;
    uint256 public accUsdgRewardPerLocked;
    uint256 public unallocatedVeQevyRewardsUsdg;
    uint256 public constant MIN_LOCK_AMOUNT = 1_000 ether;

    mapping(address => uint256) public userTotalLocked;
    mapping(address => uint256) public lastLockBlock;
    mapping(address => uint256) public userRewardDebt;
    mapping(address => uint256) public userPendingRewards;
    mapping(address => uint256) public userUsdgRewardDebt;
    mapping(address => uint256) public userPendingUsdgRewards;

    uint256 public totalPlatformBurned;
    uint256 public burnEpochCount;
    uint256 public totalExpiredSwept;
    uint256 public totalGaugeLocked;

    uint256 private _locked = 1;

    HolderTranche[] public holderTranches;
    mapping(address => uint256) public poolBoostWeight;
    mapping(address => mapping(address => uint256)) public userGaugeLock;

    event PlatformTokenBound(address indexed token, address indexed vault);
    event TreasuryAdminTransferred(address indexed previousAdmin, address indexed newAdmin);
    event ProtocolYieldReceived(address indexed pool, uint256 epochNetYield, uint256 protocolAmount);
    event ProtocolYieldReceivedERC20(
        address indexed pool,
        address indexed asset,
        uint256 epochNetYield,
        uint256 protocolAmount
    );
    event PlatformBuybackFunded(address indexed source, address indexed asset, uint256 amount);
    event ProtocolFeeAllocated(address indexed asset, address indexed recipient, uint256 amount);
    event ProtocolFeeAllocatedToBuyback(uint256 amount);
    event ProtocolFeeAllocatedToBuybackERC20(address indexed asset, uint256 amount);
    event ProtocolFeeAllocatedToVeQevy(uint256 amount);
    event ProtocolFeeAllocatedToVeQevyUsdg(uint256 amount);
    event HolderTrancheRegistered(
        uint256 indexed trancheId,
        address indexed pool,
        address indexed asset,
        uint256 epochId,
        uint256 amount,
        uint64 expiresAt
    );
    event HolderTrancheClaimed(uint256 indexed trancheId, address indexed recipient, uint256 amount);
    event ExpiredHolderTrancheSwept(uint256 indexed trancheId, address indexed pool, uint256 amountSwept);
    event PlatformBuybackAndBurnExecuted(
        address indexed keeper,
        uint256 okbSpent,
        uint256 keeperRebate,
        uint256 qevyBurned,
        uint256 cumulativeBurned,
        uint256 burnEpochCount
    );
    event BurnedForYieldBoost(address indexed caller, address indexed pool, uint256 amount, uint256 newPoolWeight);
    event LockedForYieldBoost(address indexed caller, address indexed pool, uint256 amount, uint256 newPoolWeight);
    event UnlockedFromYieldBoost(address indexed caller, address indexed pool, uint256 amount, uint256 newPoolWeight);
    event VeQevyRewardsClaimed(address indexed user, uint256 amount);
    event VeQevyUsdgRewardsClaimed(address indexed user, uint256 amount);
    event ExternalPlatformBurnRecorded(address indexed caller, uint256 qevyBurned, uint256 cumulativeBurned);

    error Unauthorized();
    error ZeroAmount();
    error ZeroAddress();
    error PlatformTokenNotSet();
    error PlatformAlreadyBound();
    error NoPendingBuyback();
    error ProtocolRakeCapExceeded();
    error InsufficientFeeBalance();
    error InsufficientLockedBalance();
    error MinLockAmountNotMet();
    error SameBlockActionBlocked();
    error TrancheNotFound();
    error TrancheNotExpired();
    error TrancheAlreadySwept();
    error TrancheExpired();
    error InsufficientTrancheBalance();
    error TransferFailed();
    error Reentrancy();

    modifier nonReentrant() {
        if (_locked != 1) revert Reentrancy();
        _locked = 2;
        _;
        _locked = 1;
    }

    modifier onlyTreasuryAdmin() {
        if (msg.sender != treasuryAdmin) revert Unauthorized();
        _;
    }

    constructor(address _factory, address _treasuryAdmin) {
        if (_factory == address(0) || _treasuryAdmin == address(0)) revert ZeroAddress();
        factory = _factory;
        treasuryAdmin = _treasuryAdmin;
    }

    /// @notice Transfers protocol-fee allocation authority (e.g. from deployer EOA to multisig).
    function transferTreasuryAdmin(address newAdmin) external onlyTreasuryAdmin {
        if (newAdmin == address(0)) revert ZeroAddress();
        address prev = treasuryAdmin;
        treasuryAdmin = newAdmin;
        emit TreasuryAdminTransferred(prev, newAdmin);
    }

    /// @notice One-time binding of the canonical $QEVY platform token (factory index 0). Callable strictly by factory.
    function bindPlatformToken(address _platformToken, address _platformVault) external {
        if (msg.sender != factory) revert Unauthorized();
        if (platformToken != address(0)) revert PlatformAlreadyBound();
        if (_platformToken == address(0) || _platformVault == address(0)) revert ZeroAddress();
        platformToken = _platformToken;
        platformVault = _platformVault;
        emit PlatformTokenBound(_platformToken, _platformVault);
    }

    /// @notice Receives the 10% protocol share from third-party pools in native OKB and auto-splits 50/50:
    ///         50% -> $QEVY mother-coin buyback & burn (`pendingBuybackYield`), 50% -> DEV treasury (`protocolFeePool`).
    function receiveProtocolYield(uint256 epochNetYield) external payable {
        if (msg.value == 0) revert ZeroAmount();
        if (epochNetYield > 0 && msg.value * BPS_DENOM > epochNetYield * MAX_PROTOCOL_RAKE_BPS) {
            revert ProtocolRakeCapExceeded();
        }

        uint256 burnHalf = msg.value / 2;
        uint256 devHalf = msg.value - burnHalf;
        if (burnHalf > 0) {
            pendingBuybackYield += burnHalf;
            emit PlatformBuybackFunded(msg.sender, address(0), burnHalf);
        }
        protocolFeePool += devHalf;
        totalProtocolFeeReceived += devHalf;

        emit ProtocolYieldReceived(msg.sender, epochNetYield, msg.value);
    }

    /// @notice Receives the 10% protocol share from third-party pools in ERC-20 and auto-splits 50/50:
    ///         50% -> $QEVY mother-coin buyback & burn, 50% -> DEV treasury (`protocolFeePoolERC20`).
    function receiveProtocolYieldERC20(address asset, uint256 amount, uint256 epochNetYield) external nonReentrant {
        if (asset == address(0)) revert ZeroAddress();
        if (amount == 0) revert ZeroAmount();
        if (epochNetYield > 0 && amount * BPS_DENOM > epochNetYield * MAX_PROTOCOL_RAKE_BPS) {
            revert ProtocolRakeCapExceeded();
        }

        asset.safeTransferFrom(msg.sender, address(this), amount);

        uint256 burnHalf = amount / 2;
        uint256 devHalf = amount - burnHalf;
        if (burnHalf > 0) {
            pendingBuybackYieldERC20[asset] += burnHalf;
            emit PlatformBuybackFunded(msg.sender, asset, burnHalf);
        }
        protocolFeePoolERC20[asset] += devHalf;
        totalProtocolFeeReceivedERC20[asset] += devHalf;

        emit ProtocolYieldReceivedERC20(msg.sender, asset, epochNetYield, amount);
    }

    /// @notice Receives the 10% DEV treasury share from the bound $QEVY platform mother coin (native OKB).
    function receivePlatformOwnFee() external payable {
        if (msg.sender != platformVault || platformVault == address(0)) revert Unauthorized();
        if (msg.value == 0) revert ZeroAmount();
        protocolFeePool += msg.value;
        totalProtocolFeeReceived += msg.value;
        emit ProtocolYieldReceived(msg.sender, 0, msg.value);
    }

    /// @notice Receives the 10% DEV treasury share from the bound $QEVY platform mother coin (ERC-20).
    function receivePlatformOwnFeeERC20(address asset, uint256 amount) external nonReentrant {
        if (msg.sender != platformVault || platformVault == address(0)) revert Unauthorized();
        if (asset == address(0)) revert ZeroAddress();
        if (amount == 0) revert ZeroAmount();
        asset.safeTransferFrom(msg.sender, address(this), amount);
        protocolFeePoolERC20[asset] += amount;
        totalProtocolFeeReceivedERC20[asset] += amount;
        emit ProtocolYieldReceivedERC20(msg.sender, asset, 0, amount);
    }

    /// @notice Receives the 90% net tax stream in native OKB dedicated 100% to $QEVY mother-coin buyback & burn.
    function receivePlatformBuyback() external payable {
        if (msg.value == 0) revert ZeroAmount();
        pendingBuybackYield += msg.value;
        emit PlatformBuybackFunded(msg.sender, address(0), msg.value);
    }

    /// @notice Receives the 90% net tax stream in an ERC-20 quote asset dedicated 100% to $QEVY mother-coin buyback & burn.
    function receivePlatformBuybackERC20(address asset, uint256 amount) external nonReentrant {
        if (asset == address(0)) revert ZeroAddress();
        if (amount == 0) revert ZeroAmount();
        asset.safeTransferFrom(msg.sender, address(this), amount);
        pendingBuybackYieldERC20[asset] += amount;
        emit PlatformBuybackFunded(msg.sender, asset, amount);
    }

    /// @notice Allocates accrued 10% protocol fee (OKB or ERC-20) to ANY recipient chosen by treasuryAdmin.
    ///         Strictly bounded to `protocolFeePool` / `protocolFeePoolERC20` — never touches user tranches or veQEVY.
    function allocateProtocolFee(address asset, address recipient, uint256 amount)
        external
        onlyTreasuryAdmin
        nonReentrant
    {
        if (recipient == address(0)) revert ZeroAddress();
        if (amount == 0) revert ZeroAmount();

        if (asset == address(0)) {
            if (amount > protocolFeePool) revert InsufficientFeeBalance();
            protocolFeePool -= amount;
            recipient.safeTransferNative(amount);
        } else {
            if (amount > protocolFeePoolERC20[asset]) revert InsufficientFeeBalance();
            protocolFeePoolERC20[asset] -= amount;
            asset.safeTransfer(recipient, amount);
        }

        emit ProtocolFeeAllocated(asset, recipient, amount);
    }

    /// @notice Routes chosen OKB amount from accrued 10% protocol fee into the $QEVY buyback-and-burn pool.
    function allocateProtocolFeeToBuybackBurn(uint256 amount) external onlyTreasuryAdmin {
        if (amount == 0) revert ZeroAmount();
        if (amount > protocolFeePool) revert InsufficientFeeBalance();
        protocolFeePool -= amount;
        pendingBuybackYield += amount;
        emit ProtocolFeeAllocatedToBuyback(amount);
    }

    /// @notice Routes chosen ERC-20 (e.g. USDG) amount from accrued 10% protocol fee into $QEVY buyback-and-burn pool.
    function allocateProtocolFeeToBuybackBurnERC20(address asset, uint256 amount) external onlyTreasuryAdmin {
        if (asset == address(0)) revert ZeroAddress();
        if (amount == 0) revert ZeroAmount();
        if (amount > protocolFeePoolERC20[asset]) revert InsufficientFeeBalance();
        protocolFeePoolERC20[asset] -= amount;
        pendingBuybackYieldERC20[asset] += amount;
        emit ProtocolFeeAllocatedToBuybackERC20(asset, amount);
    }

    /// @notice Routes chosen OKB amount from accrued 10% protocol fee into veQEVY staker rewards (self-claimable).
    function allocateProtocolFeeToVeQevyRewards(uint256 amount) external onlyTreasuryAdmin {
        if (amount == 0) revert ZeroAmount();
        if (amount > protocolFeePool) revert InsufficientFeeBalance();
        protocolFeePool -= amount;
        veQevyRewardsPool += amount;

        if (totalGaugeLocked > 0) {
            uint256 distributable = amount + unallocatedVeQevyRewards;
            unallocatedVeQevyRewards = 0;
            accRewardPerLocked += (distributable * REWARD_SCALE) / totalGaugeLocked;
        } else {
            unallocatedVeQevyRewards += amount;
        }

        emit ProtocolFeeAllocatedToVeQevy(amount);
    }

    /// @notice Routes chosen USDG amount from accrued 10% protocol fee into veQEVY staker rewards (self-claimable).
    function allocateProtocolFeeToVeQevyRewardsUsdg(uint256 amount) external onlyTreasuryAdmin {
        if (amount == 0) revert ZeroAmount();
        if (amount > protocolFeePoolERC20[XLayerConstants.USDG]) revert InsufficientFeeBalance();
        protocolFeePoolERC20[XLayerConstants.USDG] -= amount;
        veQevyRewardsPoolUsdg += amount;

        if (totalGaugeLocked > 0) {
            uint256 distributable = amount + unallocatedVeQevyRewardsUsdg;
            unallocatedVeQevyRewardsUsdg = 0;
            accUsdgRewardPerLocked += V4MathLib.mulDiv(distributable, USDG_REWARD_SCALE, totalGaugeLocked);
        } else {
            unallocatedVeQevyRewardsUsdg += amount;
        }

        emit ProtocolFeeAllocatedToVeQevyUsdg(amount);
    }

    /// @notice Registers an allocated project staker yield tranche in native OKB with a 30-day claim window.
    function registerHolderTranche(address pool, uint256 epochId) external payable returns (uint256 trancheId) {
        if (msg.value == 0) revert ZeroAmount();
        if (pool == address(0)) revert ZeroAddress();
        if (msg.sender != pool && msg.sender != factory) revert Unauthorized();

        trancheId = _pushTranche(pool, address(0), epochId, msg.value);
    }

    /// @notice Registers an allocated project staker yield tranche in an ERC-20 quote asset with a 30-day claim window.
    function registerHolderTrancheERC20(address pool, address asset, uint256 amount, uint256 epochId)
        external
        nonReentrant
        returns (uint256 trancheId)
    {
        if (asset == address(0) || pool == address(0)) revert ZeroAddress();
        if (amount == 0) revert ZeroAmount();
        if (msg.sender != pool && msg.sender != factory) revert Unauthorized();

        asset.safeTransferFrom(msg.sender, address(this), amount);
        trancheId = _pushTranche(pool, asset, epochId, amount);
    }

    /// @notice Allows the originating pool vault to release claimed holder yield before 30-day expiry.
    function claimHolderTranche(uint256 trancheId, address recipient, uint256 amount) external nonReentrant {
        if (trancheId >= holderTranches.length) revert TrancheNotFound();
        HolderTranche storage tranche = holderTranches[trancheId];
        if (msg.sender != tranche.pool) revert Unauthorized();
        if (recipient == address(0)) revert ZeroAddress();
        if (amount == 0) revert ZeroAmount();
        if (tranche.swept || block.timestamp >= tranche.expiresAt) revert TrancheExpired();

        uint256 remaining = tranche.amount - tranche.claimed;
        if (amount > remaining) revert InsufficientTrancheBalance();

        tranche.claimed += amount;
        if (tranche.asset == address(0)) {
            recipient.safeTransferNative(amount);
        } else {
            tranche.asset.safeTransfer(recipient, amount);
        }

        emit HolderTrancheClaimed(trancheId, recipient, amount);
    }

    /// @notice Permissionlessly sweeps unclaimed holder yield older than 30 days into $QEVY buyback & burn.
    function sweepExpiredHolderTrancheToBurn(uint256 trancheId) external returns (uint256 sweptAmount) {
        if (trancheId >= holderTranches.length) revert TrancheNotFound();
        HolderTranche storage tranche = holderTranches[trancheId];
        if (tranche.swept) revert TrancheAlreadySwept();
        if (block.timestamp < tranche.expiresAt) revert TrancheNotExpired();

        tranche.swept = true;
        sweptAmount = tranche.amount - tranche.claimed;
        if (sweptAmount == 0) revert ZeroAmount();

        if (tranche.asset == address(0)) {
            pendingBuybackYield += sweptAmount;
        } else {
            pendingBuybackYieldERC20[tranche.asset] += sweptAmount;
        }
        totalExpiredSwept += sweptAmount;

        emit ExpiredHolderTrancheSwept(trancheId, tranche.pool, sweptAmount);
    }

    /// @notice Permissionless $QEVY buyback & permanent supply burn (native OKB) with 1% keeper rebate.
    function executePlatformBuybackAndBurn(uint256 minQevyOut) external nonReentrant returns (uint256 qevyBurned) {
        if (platformToken == address(0) || platformVault == address(0)) revert PlatformTokenNotSet();
        uint256 available = pendingBuybackYield;
        if (available == 0) revert NoPendingBuyback();

        pendingBuybackYield = 0;

        uint256 keeperRebate = (available * KEEPER_REBATE_BPS) / BPS_DENOM;
        uint256 buyBudget = available - keeperRebate;

        if (keeperRebate > 0) {
            msg.sender.safeTransferNative(keeperRebate);
        }

        qevyBurned = IQevyReserveVaultBuy(platformVault).buyFor{value: buyBudget}(
            address(this),
            buyBudget,
            minQevyOut,
            uint64(block.timestamp)
        );
        QevyToken(platformToken).burn(qevyBurned);

        totalPlatformBurned += qevyBurned;
        burnEpochCount += 1;

        emit PlatformBuybackAndBurnExecuted(
            msg.sender,
            buyBudget,
            keeperRebate,
            qevyBurned,
            totalPlatformBurned,
            burnEpochCount
        );
    }

    /// @notice Permissionless $QEVY buyback & permanent supply burn (ERC-20 base pool, e.g. USDG) with 1% keeper rebate.
    function executePlatformBuybackAndBurnERC20(address asset, uint256 minQevyOut)
        external
        nonReentrant
        returns (uint256 qevyBurned)
    {
        if (asset == address(0)) revert ZeroAddress();
        if (platformToken == address(0) || platformVault == address(0)) revert PlatformTokenNotSet();
        uint256 available = pendingBuybackYieldERC20[asset];
        if (available == 0) revert NoPendingBuyback();

        pendingBuybackYieldERC20[asset] = 0;

        uint256 keeperRebate = (available * KEEPER_REBATE_BPS) / BPS_DENOM;
        uint256 buyBudget = available - keeperRebate;

        if (keeperRebate > 0) {
            asset.safeTransfer(msg.sender, keeperRebate);
        }

        asset.safeApprove(platformVault, buyBudget);
        qevyBurned = IQevyReserveVaultBuy(platformVault).buyFor(
            address(this),
            buyBudget,
            minQevyOut,
            uint64(block.timestamp)
        );
        QevyToken(platformToken).burn(qevyBurned);

        totalPlatformBurned += qevyBurned;
        burnEpochCount += 1;

        emit PlatformBuybackAndBurnExecuted(
            msg.sender,
            buyBudget,
            keeperRebate,
            qevyBurned,
            totalPlatformBurned,
            burnEpochCount
        );
    }

    /// @notice Permanently burns $QEVY to add 2x Yield-Boost Gauge weight to `pool`.
    function burnForYieldBoost(address pool, uint256 amount) external returns (uint256 newWeight) {
        if (platformToken == address(0)) revert PlatformTokenNotSet();
        if (pool == address(0)) revert ZeroAddress();
        if (amount == 0) revert ZeroAmount();

        QevyToken(platformToken).burnFrom(msg.sender, amount);
        totalPlatformBurned += amount;

        newWeight = poolBoostWeight[pool] + (amount * 2);
        poolBoostWeight[pool] = newWeight;

        emit BurnedForYieldBoost(msg.sender, pool, amount, newWeight);
    }

    /// @notice Locks $QEVY (veQEVY) to add 1x Yield-Boost Gauge weight and accrue permissionless OKB rewards.
    function lockForYieldBoost(address pool, uint256 amount) external nonReentrant returns (uint256 newWeight) {
        if (platformToken == address(0)) revert PlatformTokenNotSet();
        if (pool == address(0)) revert ZeroAddress();
        if (amount == 0) revert ZeroAmount();
        if (userTotalLocked[msg.sender] + amount < MIN_LOCK_AMOUNT) revert MinLockAmountNotMet();

        _checkpointUserRewards(msg.sender);

        bool ok = QevyToken(platformToken).transferFrom(msg.sender, address(this), amount);
        if (!ok) revert TransferFailed();

        lastLockBlock[msg.sender] = block.number;
        userGaugeLock[msg.sender][pool] += amount;
        userTotalLocked[msg.sender] += amount;
        totalGaugeLocked += amount;
        userRewardDebt[msg.sender] = (userTotalLocked[msg.sender] * accRewardPerLocked) / REWARD_SCALE;
        userUsdgRewardDebt[msg.sender] = V4MathLib.mulDiv(userTotalLocked[msg.sender], accUsdgRewardPerLocked, USDG_REWARD_SCALE);

        newWeight = poolBoostWeight[pool] + amount;
        poolBoostWeight[pool] = newWeight;

        emit LockedForYieldBoost(msg.sender, pool, amount, newWeight);
    }

    /// @notice Unlocks previously locked $QEVY (veQEVY) from `pool`'s Yield-Boost Gauge while preserving accrued rewards.
    function unlockFromYieldBoost(address pool, uint256 amount) external nonReentrant returns (uint256 newWeight) {
        if (platformToken == address(0)) revert PlatformTokenNotSet();
        if (pool == address(0)) revert ZeroAddress();
        if (amount == 0) revert ZeroAmount();
        if (block.number <= lastLockBlock[msg.sender]) revert SameBlockActionBlocked();

        uint256 locked = userGaugeLock[msg.sender][pool];
        if (amount > locked) revert InsufficientLockedBalance();

        _checkpointUserRewards(msg.sender);

        unchecked {
            userGaugeLock[msg.sender][pool] = locked - amount;
            userTotalLocked[msg.sender] -= amount;
            totalGaugeLocked -= amount;
            poolBoostWeight[pool] = amount <= poolBoostWeight[pool] ? poolBoostWeight[pool] - amount : 0;
        }
        userRewardDebt[msg.sender] = (userTotalLocked[msg.sender] * accRewardPerLocked) / REWARD_SCALE;
        userUsdgRewardDebt[msg.sender] = V4MathLib.mulDiv(userTotalLocked[msg.sender], accUsdgRewardPerLocked, USDG_REWARD_SCALE);
        newWeight = poolBoostWeight[pool];

        bool ok = QevyToken(platformToken).transfer(msg.sender, amount);
        if (!ok) revert TransferFailed();

        emit UnlockedFromYieldBoost(msg.sender, pool, amount, newWeight);
    }

    /// @notice Permissionlessly claims accrued native OKB & USDG veQEVY staking rewards directly to the locker.
    function claimVeQevyRewards() external nonReentrant returns (uint256 payout) {
        if (block.number <= lastLockBlock[msg.sender]) revert SameBlockActionBlocked();
        _checkpointUserRewards(msg.sender);
        payout = userPendingRewards[msg.sender];
        uint256 usdgPayout = userPendingUsdgRewards[msg.sender];
        if (payout == 0 && usdgPayout == 0) revert ZeroAmount();

        if (payout > 0) {
            if (payout > veQevyRewardsPool) payout = veQevyRewardsPool;
            userPendingRewards[msg.sender] = 0;
            veQevyRewardsPool -= payout;
            msg.sender.safeTransferNative(payout);
            emit VeQevyRewardsClaimed(msg.sender, payout);
        }

        if (usdgPayout > 0) {
            if (usdgPayout > veQevyRewardsPoolUsdg) usdgPayout = veQevyRewardsPoolUsdg;
            userPendingUsdgRewards[msg.sender] = 0;
            veQevyRewardsPoolUsdg -= usdgPayout;
            XLayerConstants.USDG.safeTransfer(msg.sender, usdgPayout);
            emit VeQevyUsdgRewardsClaimed(msg.sender, usdgPayout);
        }
    }

    /// @notice Returns claimable native OKB veQEVY rewards for `user`.
    function pendingVeQevyRewards(address user) external view returns (uint256) {
        uint256 accrued = (userTotalLocked[user] * accRewardPerLocked) / REWARD_SCALE;
        uint256 delta = accrued > userRewardDebt[user] ? accrued - userRewardDebt[user] : 0;
        return userPendingRewards[user] + delta;
    }

    /// @notice Returns claimable USDG veQEVY rewards for `user`.
    function pendingVeQevyRewardsUsdg(address user) external view returns (uint256) {
        uint256 accrued = V4MathLib.mulDiv(userTotalLocked[user], accUsdgRewardPerLocked, USDG_REWARD_SCALE);
        uint256 delta = accrued > userUsdgRewardDebt[user] ? accrued - userUsdgRewardDebt[user] : 0;
        return userPendingUsdgRewards[user] + delta;
    }

    /// @notice Permanently burns `$QEVY` purchased via off-curve/ERC-20 buyback routes and records the burn epoch.
    function burnFromExternalBuyback(uint256 amount) external nonReentrant {
        if (platformToken == address(0)) revert PlatformTokenNotSet();
        if (amount == 0) revert ZeroAmount();

        QevyToken(platformToken).burnFrom(msg.sender, amount);
        totalPlatformBurned += amount;
        burnEpochCount += 1;

        emit ExternalPlatformBurnRecorded(msg.sender, amount, totalPlatformBurned);
    }

    function trancheCount() external view returns (uint256) {
        return holderTranches.length;
    }

    function getHolderTranche(uint256 trancheId) external view returns (HolderTranche memory) {
        if (trancheId >= holderTranches.length) revert TrancheNotFound();
        return holderTranches[trancheId];
    }

    function _checkpointUserRewards(address user) internal {
        uint256 locked = userTotalLocked[user];
        if (locked > 0) {
            uint256 accrued = (locked * accRewardPerLocked) / REWARD_SCALE;
            if (accrued > userRewardDebt[user]) {
                userPendingRewards[user] += (accrued - userRewardDebt[user]);
            }
            uint256 accruedUsdg = V4MathLib.mulDiv(locked, accUsdgRewardPerLocked, USDG_REWARD_SCALE);
            if (accruedUsdg > userUsdgRewardDebt[user]) {
                userPendingUsdgRewards[user] += (accruedUsdg - userUsdgRewardDebt[user]);
            }
        }
        userRewardDebt[user] = (locked * accRewardPerLocked) / REWARD_SCALE;
        userUsdgRewardDebt[user] = V4MathLib.mulDiv(locked, accUsdgRewardPerLocked, USDG_REWARD_SCALE);
    }

    function _pushTranche(address pool, address asset, uint256 epochId, uint256 amount)
        internal
        returns (uint256 trancheId)
    {
        trancheId = holderTranches.length;
        uint64 createdAt = uint64(block.timestamp);
        uint64 expiresAt = createdAt + HOLDER_TRANCHE_EXPIRY;

        holderTranches.push(
            HolderTranche({
                pool: pool,
                asset: asset,
                epochId: epochId,
                amount: amount,
                claimed: 0,
                createdAt: createdAt,
                expiresAt: expiresAt,
                swept: false
            })
        );

        emit HolderTrancheRegistered(trancheId, pool, asset, epochId, amount, expiresAt);
    }
}
