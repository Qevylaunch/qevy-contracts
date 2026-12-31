// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {XLayerConstants} from "./XLayerConstants.sol";
import {SafeTransferLib} from "./SafeTransferLib.sol";
import {V4MathLib} from "./V4MathLib.sol";

interface IQevyFactoryVaultCheck {
    function isRegisteredVault(address vault) external view returns (bool);
}

interface IQevyVaultHookBridge {
    function getCurveState()
        external
        view
        returns (uint256 vQuote, uint256 vToken, uint256 prinR, uint256 sold, uint16 tax);
    function hookCurveBuy(uint256 quoteIn, address trader, uint256 maxClaimUse)
        external
        payable
        returns (uint256 tokensOut, uint256 usedClaims);
    function hookCurveSell(uint256 tokenIn, address trader) external returns (uint256 quoteOut);
    function receiveHookRevenue(uint256 amount, uint8 kind, uint256 grossBase) external payable;
}

interface IPQHumanPassport {
    function verifyAndConsumeSwapProof(
        bytes32 poolId,
        address token,
        address quoteAsset,
        address expectedOrigin,
        bool isBuy,
        bytes calldata hookData
    ) external returns (bool valid);
}

interface IQevyTokenBurn {
    function burn(uint256 amount) external;
}

interface IV4PoolManagerSettlement {
    function take(address currency, address to, uint256 amount) external;
    function sync(address currency) external;
    function settle() external payable returns (uint256 paid);
    function mint(address to, uint256 id, uint256 amount) external;
    function burn(address from, uint256 id, uint256 amount) external;
    function balanceOf(address owner, uint256 id) external view returns (uint256);
}

/// @title QevyV4TaxHook
/// @notice Unified Same-Pool Uniswap V4 Curve & Post-Graduation Tax/TideHook on X Layer (Chain ID 196):
///         - Phase 1 (Pre-Graduation Inner Curve): Runs the exact 16x 80/20 bonding curve inside `beforeSwap`
///           via Uniswap V4 `BEFORE_SWAP_RETURNS_DELTA` (custom accounting), routing quote inflows directly into
///           the pool's isolated `QevyReserveVault` (so 73% of USDG/stablecoin/OKB reserves earn live Aave V3 yield
///           while Axiom, GMGN, OKX DEX, and UniversalRouter can route inner-curve buys & sells from Block 0!).
///         - Phase 2 (Same-Pool Graduation -> Permanent Locked V4 LP): Blocks unauthorized LP additions before
///           graduation via `beforeAddLiquidity`, then seamlessly transitions the EXACT SAME pool to locked V4 LP
///           at 0.00% price gap with either Standard 1%-10% Tax OR Optional TideHook Anti-Dump Tax (0.5% / 3%-8%).
///         Must be deployed via CREATE2 at an address whose low 14 bits equal 0x28CC:
///         BEFORE_INITIALIZE (1<<13) | BEFORE_ADD_LIQUIDITY (1<<11) | BEFORE_SWAP (1<<7) |
///         AFTER_SWAP (1<<6) | BEFORE_SWAP_RETURNS_DELTA (1<<3) | AFTER_SWAP_RETURNS_DELTA (1<<2).
contract QevyV4TaxHook {
    using SafeTransferLib for address;

    uint16 public constant TIDE_DROP_TIER1_BPS = 300;   // >= 3% 5m drop (or >= 3 consecutive sells) -> 3%
    uint16 public constant TIDE_DROP_TIER2_BPS = 800;   // >= 8% 5m drop (or >= 5 consecutive sells) -> 5%
    uint16 public constant TIDE_DROP_TIER3_BPS = 1500;  // >= 15% 5m drop (or >= 7 consecutive sells) -> up to 8%
    uint16 public constant DIP_REBATE_POOL_SLICE_BPS = 2500; // Up to 25% of rebate pool per dip buy
    uint16 public constant DIP_REBATE_BUY_CAP_BPS = 400;     // Capped at 4% of buy size (prevents self-dump arb)
    uint64 public constant IDLE_REBATE_SWEEP_DELAY = 24 hours;
    uint8 public constant MAX_HUMAN_SWAPS_PER_BLOCK = 2;     // Anti-HFT cap: >2 swaps/block pay full Silicon Tax

    struct PoolKey {
        address currency0;
        address currency1;
        uint24 fee;
        int24 tickSpacing;
        address hooks;
    }

    struct ModifyLiquidityParams {
        int24 tickLower;
        int24 tickUpper;
        int256 liquidityDelta;
        bytes32 salt;
    }

    struct SwapParams {
        bool zeroForOne;
        int256 amountSpecified;
        uint160 sqrtPriceLimitX96;
    }

    struct PoolTaxConfig {
        address vault;
        address quoteAsset;
        address token;
        uint16 taxBps;
        uint8 tideMode; // 0 = OFF (standard fixed tax), 2 = Reserve Buyback, 3 = Dip-Buyer Rebate
        bool graduated;
        bool graduating;
    }

    struct TideState {
        uint16 maxExitTaxBps;
        uint64 windowStart;
        uint64 lastDumpAt;
        uint16 consecutiveSells;
        uint256 windowAnchorPriceE18;
        uint256 lastPriceE18;
        uint256 dipRebatePool;
        uint256 totalTideTaxCollected;
        uint256 totalDipRebatesPaid;
    }

    address public immutable poolManager;
    address public immutable factory;
    address public immutable deployer;
    address public pqPassport;

    mapping(bytes32 => PoolTaxConfig) public pools;
    mapping(bytes32 => TideState) public tideStates;
    mapping(bytes32 => mapping(address => mapping(uint256 => uint8))) public humanSwapsInBlock;
    mapping(bytes32 => uint256) public totalSiliconTaxByPool;
    mapping(bytes32 => uint256) public totalHumanTaxByPool;
    mapping(bytes32 => uint256) public totalOkxDexTaxByPool;

    event PQPassportBound(address indexed passport);
    event PQHumanSwapDiscounted(
        bytes32 indexed poolId,
        address indexed human,
        bool isBuy,
        uint256 taxAmount,
        uint256 savedAmount
    );
    event OkxDexSwapDiscounted(
        bytes32 indexed poolId,
        address indexed routerSender,
        bool isBuy,
        uint256 taxAmount
    );
    event SiliconTaxHarvested(
        bytes32 indexed poolId,
        address indexed origin,
        bool isBuy,
        uint256 grossTax,
        uint256 protocolCut,
        uint256 platformBuybackCut
    );

    event CurvePoolRegistered(
        bytes32 indexed poolId,
        address indexed vault,
        address indexed quoteAsset,
        address token,
        uint16 taxBps,
        uint8 tideMode
    );
    event GraduatedPoolRegistered(
        bytes32 indexed poolId,
        address indexed vault,
        address indexed quoteAsset,
        address token,
        uint16 taxBps,
        uint8 tideMode
    );
    event V4SwapTaxCollected(
        bytes32 indexed poolId,
        address indexed vault,
        bool isBuy,
        uint256 taxAmount
    );
    event TideExitTaxApplied(
        bytes32 indexed poolId,
        address indexed vault,
        uint16 exitTaxBps,
        uint16 dropBps,
        uint16 consecutiveSells,
        uint256 taxAmount,
        uint8 tideMode
    );
    event TideDipRebateApplied(
        bytes32 indexed poolId,
        uint256 rebateAmount,
        uint256 remainingDipRebatePool
    );
    event IdleDipRebateSweptToBuyback(
        bytes32 indexed poolId,
        address indexed vault,
        uint256 amount
    );

    error ZeroAddress();
    error InvalidHookAddress(address hook);
    error OnlyPoolManager();
    error Unauthorized();
    error PoolAlreadyRegistered();
    error PoolNotRegistered();
    error PoolNotGraduatedYet();
    error InvalidTaxBps();
    error InvalidTideMode();
    error NothingToSweep();
    error SweepDelayNotElapsed();
    error CurveSwapZeroOutput();
    error AmountOverflow();

    constructor(address _poolManager, address _factory) {
        if (_poolManager == address(0) || _factory == address(0)) revert ZeroAddress();
        if ((uint160(address(this)) & XLayerConstants.V4_TAX_HOOK_FLAG_MASK) != XLayerConstants.V4_TAX_HOOK_FLAGS) {
            revert InvalidHookAddress(address(this));
        }
        poolManager = _poolManager;
        factory = _factory;
        deployer = tx.origin;
    }

    /// @notice One-time immutable binding of `PQHumanPassport` (zero ongoing admin control once bound).
    function bindPQPassport(address _passport) external {
        if (_passport == address(0)) revert ZeroAddress();
        if (pqPassport != address(0)) revert PoolAlreadyRegistered();
        if (msg.sender != factory && msg.sender != deployer) revert Unauthorized();
        pqPassport = _passport;
        emit PQPassportBound(_passport);
    }

    receive() external payable {}

    /// @notice Registers a brand-new Qevy bonding-curve pool at launch (Block 0) so Axiom / GMGN / OKX DEX
    ///         can route inner-curve swaps through Uniswap V4 PoolManager immediately from launch.
    function registerCurvePool(
        bytes32 poolId,
        address vault,
        address quoteAsset,
        address token,
        uint16 taxBps,
        uint8 templateId
    ) external {
        if (msg.sender != vault || !IQevyFactoryVaultCheck(factory).isRegisteredVault(msg.sender)) {
            revert Unauthorized();
        }
        if (pools[poolId].vault != address(0)) revert PoolAlreadyRegistered();
        if (taxBps > XLayerConstants.MAX_TAX_BPS) revert InvalidTaxBps();

        uint8 tideMode = _resolveTideMode(templateId, taxBps);

        pools[poolId] = PoolTaxConfig({
            vault: vault,
            quoteAsset: quoteAsset,
            token: token,
            taxBps: taxBps,
            tideMode: tideMode,
            graduated: false,
            graduating: false
        });

        emit CurvePoolRegistered(poolId, vault, quoteAsset, token, taxBps, tideMode);
    }

    /// @notice Temporarily unlocks `beforeAddLiquidity` strictly during the vault's atomic graduation LP mint.
    function setGraduating(bytes32 poolId, bool flag) external {
        PoolTaxConfig storage cfg = pools[poolId];
        if (cfg.vault == address(0)) revert PoolNotRegistered();
        if (msg.sender != cfg.vault) revert Unauthorized();
        cfg.graduating = flag;
    }

    /// @notice Transitions an already-registered same-pool curve to permanent graduated Uniswap V4 mode.
    function markGraduated(bytes32 poolId, uint256 initialPriceE18) external {
        PoolTaxConfig storage cfg = pools[poolId];
        if (cfg.vault == address(0)) revert PoolNotRegistered();
        if (msg.sender != cfg.vault) revert Unauthorized();

        cfg.graduated = true;
        cfg.graduating = false;

        if (cfg.tideMode == XLayerConstants.TEMPLATE_TIDE_BUYBACK || cfg.tideMode == XLayerConstants.TEMPLATE_TIDE_DIP_REBATE) {
            tideStates[poolId] = TideState({
                maxExitTaxBps: cfg.taxBps,
                windowStart: uint64(block.timestamp),
                lastDumpAt: 0,
                consecutiveSells: 0,
                windowAnchorPriceE18: initialPriceE18,
                lastPriceE18: initialPriceE18,
                dipRebatePool: 0,
                totalTideTaxCollected: 0,
                totalDipRebatesPaid: 0
            });
        }

        emit GraduatedPoolRegistered(poolId, cfg.vault, cfg.quoteAsset, cfg.token, cfg.taxBps, cfg.tideMode);
    }

    /// @notice Registers a newly graduated Qevy pool directly (fallback when pool was not initialized at launch).
    function registerGraduatedPool(
        bytes32 poolId,
        address vault,
        address quoteAsset,
        address token,
        uint16 taxBps,
        uint8 templateId,
        uint256 initialPriceE18
    ) external {
        if (msg.sender != vault || !IQevyFactoryVaultCheck(factory).isRegisteredVault(msg.sender)) {
            revert Unauthorized();
        }
        if (pools[poolId].vault != address(0)) revert PoolAlreadyRegistered();
        if (taxBps > XLayerConstants.MAX_TAX_BPS) revert InvalidTaxBps();

        uint8 tideMode = _resolveTideMode(templateId, taxBps);
        if (tideMode == XLayerConstants.TEMPLATE_TIDE_BUYBACK || tideMode == XLayerConstants.TEMPLATE_TIDE_DIP_REBATE) {
            tideStates[poolId] = TideState({
                maxExitTaxBps: taxBps,
                windowStart: uint64(block.timestamp),
                lastDumpAt: 0,
                consecutiveSells: 0,
                windowAnchorPriceE18: initialPriceE18,
                lastPriceE18: initialPriceE18,
                dipRebatePool: 0,
                totalTideTaxCollected: 0,
                totalDipRebatesPaid: 0
            });
        }

        pools[poolId] = PoolTaxConfig({
            vault: vault,
            quoteAsset: quoteAsset,
            token: token,
            taxBps: taxBps,
            tideMode: tideMode,
            graduated: true,
            graduating: false
        });

        emit GraduatedPoolRegistered(poolId, vault, quoteAsset, token, taxBps, tideMode);
    }

    /// @notice Pure Uniswap V4 full-range graduation math helper (keeps QevyReserveVault well under EIP-170).
    function computeV4Math(uint256 a0, uint256 a1)
        external
        pure
        returns (uint160 sqrtPriceX96, uint128 liquidity)
    {
        sqrtPriceX96 = V4MathLib.encodeSqrtPriceX96(a1, a0);
        liquidity = V4MathLib.getFullRangeLiquidity(sqrtPriceX96, a0, a1);
    }

    /// @notice Pure Uniswap V4 Block-0 single-sided launch liquidity helper (0 quote required, real V4 LIQUIDITY > 0).
    function computeSingleSidedLaunchMath(uint256 graduationTarget, uint256 totalSupply, bool tokenIsCurrency0)
        external
        pure
        returns (uint160 sqrtPriceX96, int24 tickLower, int24 tickUpper, uint128 liquidity)
    {
        return V4MathLib.computeSingleSidedLaunchMath(graduationTarget, totalSupply, tokenIsCurrency0);
    }

    /// @notice Redeems any ERC-6909 curve token claims held by this hook on PoolManager back into `cfg.vault`
    ///         as real ERC-20 tokens (invoked by `cfg.vault` inside `PoolManager.unlock` before graduation or buy).
    function redeemCurveTokenClaims(bytes32 poolId) external returns (uint256 redeemed) {
        PoolTaxConfig memory cfg = pools[poolId];
        if (cfg.vault == address(0) || msg.sender != cfg.vault) revert Unauthorized();
        uint256 tokenId = uint256(uint160(cfg.token));
        redeemed = IV4PoolManagerSettlement(poolManager).balanceOf(address(this), tokenId);
        if (redeemed > 0) {
            IV4PoolManagerSettlement(poolManager).burn(address(this), tokenId, redeemed);
            IV4PoolManagerSettlement(poolManager).take(cfg.token, cfg.vault, redeemed);
        }
    }

    /// @notice Blocks unauthorized third-party pool initialization / front-run pool squatting on this hook.
    ///         Only pools pre-registered by a legitimate QevyFactory-deployed vault can initialize.
    function beforeInitialize(address, PoolKey calldata key, uint160) external view returns (bytes4) {
        if (msg.sender != poolManager) revert OnlyPoolManager();
        bytes32 poolId = keccak256(abi.encode(key));
        if (pools[poolId].vault == address(0)) revert PoolNotRegistered();
        return this.beforeInitialize.selector;
    }

    /// @notice Prevents unauthorized third-party liquidity additions before graduation so the inner bonding curve
    ///         remains 100% pure until the vault atomically graduates and locks full-range V4 liquidity.
    function beforeAddLiquidity(address, PoolKey calldata key, ModifyLiquidityParams calldata, bytes calldata)
        external
        view
        returns (bytes4)
    {
        if (msg.sender != poolManager) revert OnlyPoolManager();
        bytes32 poolId = keccak256(abi.encode(key));
        PoolTaxConfig memory cfg = pools[poolId];
        if (cfg.vault != address(0) && !cfg.graduated && !cfg.graduating) {
            revert PoolNotGraduatedYet();
        }
        return this.beforeAddLiquidity.selector;
    }

    /// @notice Permissionlessly sweeps unused dip-buyer rebate funds into the pool's reserve buyback budget
    ///         if no dump has occurred for 24 hours, ensuring zero stranded funds.
    function sweepIdleDipRebateToBuyback(bytes32 poolId) external returns (uint256 amount) {
        PoolTaxConfig memory cfg = pools[poolId];
        if (cfg.vault == address(0) || cfg.tideMode != XLayerConstants.TEMPLATE_TIDE_DIP_REBATE) {
            revert NothingToSweep();
        }
        TideState storage ts = tideStates[poolId];
        amount = ts.dipRebatePool;
        if (amount == 0) revert NothingToSweep();
        if (block.timestamp < uint256(ts.lastDumpAt) + IDLE_REBATE_SWEEP_DELAY) {
            revert SweepDelayNotElapsed();
        }
        ts.dipRebatePool = 0;
        _forwardTideBuyback(cfg, amount, true);
        emit IdleDipRebateSweptToBuyback(poolId, cfg.vault, amount);
    }

    /// @notice Live view telemetry for frontend & indexer dashboards.
    function getTideStatus(bytes32 poolId)
        external
        view
        returns (
            bool enabled,
            uint8 mode,
            uint16 maxExitTaxBps,
            uint16 buyTaxBps,
            uint16 currentSellTaxBps,
            uint16 currentDropBps,
            uint16 consecutiveSells,
            uint64 windowRemainingSec,
            uint256 dipRebatePool,
            uint256 totalTideTaxCollected,
            uint256 totalDipRebatesPaid
        )
    {
        PoolTaxConfig memory cfg = pools[poolId];
        if (
            cfg.vault == address(0) ||
            (cfg.tideMode != XLayerConstants.TEMPLATE_TIDE_BUYBACK && cfg.tideMode != XLayerConstants.TEMPLATE_TIDE_DIP_REBATE) ||
            !cfg.graduated
        ) {
            return (false, 0, 0, cfg.taxBps, cfg.taxBps, 0, 0, 0, 0, 0, 0);
        }
        TideState memory ts = tideStates[poolId];
        bool expired = block.timestamp >= uint256(ts.windowStart) + XLayerConstants.TIDE_WINDOW_SECONDS;
        uint16 effSells = expired ? 0 : ts.consecutiveSells;
        uint16 dropBps = expired ? 0 : _calcDropBps(ts.windowAnchorPriceE18, ts.lastPriceE18);
        uint16 sellBps = _tierTaxBps(dropBps, effSells + 1, ts.maxExitTaxBps);
        uint64 rem = expired
            ? 0
            : uint64(uint256(ts.windowStart) + XLayerConstants.TIDE_WINDOW_SECONDS - block.timestamp);

        return (
            true,
            cfg.tideMode,
            ts.maxExitTaxBps,
            XLayerConstants.TIDE_UPTREND_TAX_BPS,
            sellBps,
            dropBps,
            effSells,
            rem,
            ts.dipRebatePool,
            ts.totalTideTaxCollected,
            ts.totalDipRebatesPaid
        );
    }

    /// @notice Uniswap V4 beforeSwap hook:
    ///         - Pre-graduation (`!cfg.graduated`): executes the exact 16x 80/20 bonding curve via V4 custom
    ///           accounting (`BEFORE_SWAP_RETURNS_DELTA`) while keeping all reserves in `QevyReserveVault` for Aave V3 yield.
    ///         - Post-graduation (`cfg.graduated`): applies Standard 1%-10% Tax OR Optional TideHook.
    ///         - Exempts `sender == cfg.vault` (graduation price sync + tax-exempt buyback-and-burn swaps).
    function beforeSwap(address sender, PoolKey calldata key, SwapParams calldata params, bytes calldata hookData)
        external
        returns (bytes4, int256, uint24)
    {
        if (msg.sender != poolManager) revert OnlyPoolManager();

        bytes32 poolId = keccak256(abi.encode(key));
        PoolTaxConfig memory cfg = pools[poolId];
        if (cfg.vault == address(0) || sender == cfg.vault) {
            return (this.beforeSwap.selector, 0, 0);
        }

        bool quoteIsCurrency0 = (key.currency0 == cfg.quoteAsset);
        bool isBuy = (params.zeroForOne == quoteIsCurrency0);

        // =========================================================================
        // PHASE 1: PRE-GRADUATION SAME-POOL BONDING CURVE (Axiom / GMGN / V4 Native)
        // =========================================================================
        if (!cfg.graduated) {
            uint256 tokenId = uint256(uint160(cfg.token));
            if (isBuy && params.amountSpecified < 0) {
                // Exact-Input BUY: user sends `quoteIn` -> receives `tokensOut` from curve vault
                uint256 quoteIn = uint256(-params.amountSpecified);
                IV4PoolManagerSettlement(poolManager).take(cfg.quoteAsset, address(this), quoteIn);
                uint256 claims = IV4PoolManagerSettlement(poolManager).balanceOf(address(this), tokenId);
                (uint256 tokensOut, uint256 usedClaims) = _callVaultCurveBuy(cfg, quoteIn, sender, claims);
                if (tokensOut == 0) revert CurveSwapZeroOutput();
                if (usedClaims > 0) {
                    IV4PoolManagerSettlement(poolManager).burn(address(this), tokenId, usedClaims);
                }
                if (tokensOut > usedClaims) {
                    _settleToPoolManager(cfg.token, tokensOut - usedClaims);
                }
                return (
                    this.beforeSwap.selector,
                    _toBeforeSwapDelta(_safeInt128(quoteIn), -_safeInt128(tokensOut)),
                    0
                );
            }

            if (!isBuy && params.amountSpecified < 0) {
                // Exact-Input SELL: mint ERC-6909 claim for `tokenIn` (works even when PM holds 0 of new token!)
                // while Router settles real `tokenIn` right after swap(), then settle `quoteOut` from curve vault.
                uint256 tokenIn = uint256(-params.amountSpecified);
                IV4PoolManagerSettlement(poolManager).mint(address(this), tokenId, tokenIn);
                uint256 quoteOut = IQevyVaultHookBridge(cfg.vault).hookCurveSell(tokenIn, sender);
                if (quoteOut == 0) revert CurveSwapZeroOutput();
                _settleToPoolManager(cfg.quoteAsset, quoteOut);
                return (
                    this.beforeSwap.selector,
                    _toBeforeSwapDelta(_safeInt128(tokenIn), -_safeInt128(quoteOut)),
                    0
                );
            }

            if (isBuy && params.amountSpecified > 0) {
                // Exact-Output BUY: user wants exact `tokensWanted`
                uint256 tokensWanted = uint256(params.amountSpecified);
                uint256 quoteNeeded = _quoteBuyExactOut(cfg.vault, tokensWanted);
                if (quoteNeeded == 0) revert CurveSwapZeroOutput();
                IV4PoolManagerSettlement(poolManager).take(cfg.quoteAsset, address(this), quoteNeeded);
                uint256 claims = IV4PoolManagerSettlement(poolManager).balanceOf(address(this), tokenId);
                uint256 capClaims = claims > tokensWanted ? tokensWanted : claims;
                (uint256 tokensOut, uint256 usedClaims) = _callVaultCurveBuy(cfg, quoteNeeded, sender, capClaims);
                if (tokensOut < tokensWanted) revert CurveSwapZeroOutput();
                if (usedClaims > 0) {
                    IV4PoolManagerSettlement(poolManager).burn(address(this), tokenId, usedClaims);
                }
                if (tokensWanted > usedClaims) {
                    _settleToPoolManager(cfg.token, tokensWanted - usedClaims);
                }
                if (tokensOut > tokensWanted) {
                    // Burn microscopic rounding surplus so zero tokens ever strand inside hook.
                    IQevyTokenBurn(cfg.token).burn(tokensOut - tokensWanted);
                }
                return (
                    this.beforeSwap.selector,
                    _toBeforeSwapDelta(-_safeInt128(tokensWanted), _safeInt128(quoteNeeded)),
                    0
                );
            }

            // Exact-Output SELL: user wants exact `quoteWanted`
            uint256 quoteWanted = uint256(params.amountSpecified);
            uint256 tokensNeeded = _quoteSellExactOut(cfg.vault, quoteWanted);
            if (tokensNeeded == 0) revert CurveSwapZeroOutput();
            IV4PoolManagerSettlement(poolManager).mint(address(this), tokenId, tokensNeeded);
            uint256 quoteOutExact = IQevyVaultHookBridge(cfg.vault).hookCurveSell(tokensNeeded, sender);
            if (quoteOutExact < quoteWanted) revert CurveSwapZeroOutput();
            _settleToPoolManager(cfg.quoteAsset, quoteWanted);
            if (quoteOutExact > quoteWanted) {
                // Forward microscopic rounding surplus into vault buyback budget (zero stranded quote dust).
                _sendVaultRevenue(cfg, quoteOutExact - quoteWanted, 2, 0);
            }
            return (
                this.beforeSwap.selector,
                _toBeforeSwapDelta(-_safeInt128(quoteWanted), _safeInt128(tokensNeeded)),
                0
            );
        }

        // =========================================================================
        // PHASE 2: POST-GRADUATION LOCKED UNISWAP V4 TAX / TIDEHOOK
        // =========================================================================
        if (cfg.taxBps == 0) {
            return (this.beforeSwap.selector, 0, 0);
        }

        if (cfg.tideMode == 0) {
            // Standard fixed-tax mode
            if ((isBuy && params.amountSpecified < 0) || (!isBuy && params.amountSpecified > 0)) {
                uint256 absSpecified = params.amountSpecified < 0
                    ? uint256(-params.amountSpecified)
                    : uint256(params.amountSpecified);
                uint256 tax = (absSpecified * cfg.taxBps) / XLayerConstants.BPS_DENOM;
                if (tax > 0) {
                    _takeAndForwardTax(poolId, cfg, isBuy, tax);
                    return (this.beforeSwap.selector, _toBeforeSwapDelta(_safeInt128(tax), 0), 0);
                }
            }
            return (this.beforeSwap.selector, 0, 0);
        }

        if (cfg.tideMode == XLayerConstants.TEMPLATE_PQ_PROOF_OF_HUMAN) {
            // Dynamic Per-Swap PQ Proof-of-Human: fresh ML-DSA-65 + Gateway proof -> 0.5%; GMGN/Bots -> 5% Silicon Tax
            if ((isBuy && params.amountSpecified < 0) || (!isBuy && params.amountSpecified > 0)) {
                uint256 absSpecified = params.amountSpecified < 0
                    ? uint256(-params.amountSpecified)
                    : uint256(params.amountSpecified);
                uint256 tax = _collectPQHumanOrSiliconTax(poolId, cfg, sender, isBuy, absSpecified, hookData);
                if (tax > 0) {
                    return (this.beforeSwap.selector, _toBeforeSwapDelta(_safeInt128(tax), 0), 0);
                }
            }
            return (this.beforeSwap.selector, 0, 0);
        }

        // Optional TideHook mode
        if (isBuy && params.amountSpecified < 0) {
            uint256 quoteIn = uint256(-params.amountSpecified);
            uint256 buyTax = (quoteIn * XLayerConstants.TIDE_UPTREND_TAX_BPS) / XLayerConstants.BPS_DENOM;
            uint256 rebate = 0;

            if (cfg.tideMode == XLayerConstants.TEMPLATE_TIDE_DIP_REBATE) {
                TideState storage ts = tideStates[poolId];
                if (ts.dipRebatePool > 0) {
                    uint256 poolSlice = (ts.dipRebatePool * DIP_REBATE_POOL_SLICE_BPS) / XLayerConstants.BPS_DENOM;
                    uint256 buyCap = (quoteIn * DIP_REBATE_BUY_CAP_BPS) / XLayerConstants.BPS_DENOM;
                    rebate = poolSlice < buyCap ? poolSlice : buyCap;
                    if (rebate == 0 && ts.dipRebatePool <= buyCap) {
                        rebate = ts.dipRebatePool;
                    }
                    if (rebate > ts.dipRebatePool) rebate = ts.dipRebatePool;
                    if (rebate > 0) {
                        ts.dipRebatePool -= rebate;
                        ts.totalDipRebatesPaid += rebate;
                        emit TideDipRebateApplied(poolId, rebate, ts.dipRebatePool);
                    }
                }
            }

            if (rebate > buyTax) {
                uint256 netSubsidy = rebate - buyTax;
                if (buyTax > 0) {
                    _forwardNormalTaxFromHookBalance(poolId, cfg, true, buyTax);
                }
                _settleToPoolManager(cfg.quoteAsset, netSubsidy);
                return (this.beforeSwap.selector, _toBeforeSwapDelta(-_safeInt128(netSubsidy), 0), 0);
            } else {
                uint256 netTake = buyTax - rebate;
                if (netTake > 0) {
                    IV4PoolManagerSettlement(poolManager).take(cfg.quoteAsset, address(this), netTake);
                }
                if (buyTax > 0) {
                    _forwardNormalTaxFromHookBalance(poolId, cfg, true, buyTax);
                }
                if (netTake > 0) {
                    return (this.beforeSwap.selector, _toBeforeSwapDelta(_safeInt128(netTake), 0), 0);
                }
            }
            return (this.beforeSwap.selector, 0, 0);
        }

        if (!isBuy && params.amountSpecified > 0) {
            TideState storage ts = tideStates[poolId];
            _rollWindowIfExpired(ts, ts.lastPriceE18);
            uint16 dropBps = _calcDropBps(ts.windowAnchorPriceE18, ts.lastPriceE18);
            uint16 sellBps = _tierTaxBps(dropBps, ts.consecutiveSells + 1, ts.maxExitTaxBps);
            uint256 quoteOutWanted = uint256(params.amountSpecified);
            uint256 tax = (quoteOutWanted * sellBps) / XLayerConstants.BPS_DENOM;
            if (tax > 0) {
                _collectAndRouteTideSellTax(poolId, cfg, ts, sellBps, dropBps, ts.consecutiveSells + 1, tax);
                return (this.beforeSwap.selector, _toBeforeSwapDelta(_safeInt128(tax), 0), 0);
            }
        }

        return (this.beforeSwap.selector, 0, 0);
    }

    /// @notice Uniswap V4 afterSwap hook (post-graduation only; pre-graduation settles completely in beforeSwap).
    function afterSwap(
        address sender,
        PoolKey calldata key,
        SwapParams calldata params,
        int256 delta,
        bytes calldata hookData
    ) external returns (bytes4, int128)
    {
        if (msg.sender != poolManager) revert OnlyPoolManager();

        bytes32 poolId = keccak256(abi.encode(key));
        PoolTaxConfig memory cfg = pools[poolId];
        if (cfg.vault == address(0) || !cfg.graduated || cfg.taxBps == 0 || sender == cfg.vault) {
            return (this.afterSwap.selector, 0);
        }

        bool quoteIsCurrency0 = (key.currency0 == cfg.quoteAsset);
        bool isBuy = (params.zeroForOne == quoteIsCurrency0);

        int128 quoteDelta = quoteIsCurrency0 ? _amount0(delta) : _amount1(delta);
        int128 tokenDelta = quoteIsCurrency0 ? _amount1(delta) : _amount0(delta);

        if (cfg.tideMode == 0) {
            if ((!isBuy && params.amountSpecified < 0) || (isBuy && params.amountSpecified > 0)) {
                uint256 quoteMagnitude = _extractQuoteMagnitude(isBuy, quoteDelta);
                if (quoteMagnitude > 0) {
                    uint256 tax = (quoteMagnitude * cfg.taxBps) / XLayerConstants.BPS_DENOM;
                    if (tax > 0) {
                        _takeAndForwardTax(poolId, cfg, isBuy, tax);
                        return (this.afterSwap.selector, _safeInt128(tax));
                    }
                }
            }
            return (this.afterSwap.selector, 0);
        }

        if (cfg.tideMode == XLayerConstants.TEMPLATE_PQ_PROOF_OF_HUMAN) {
            if ((!isBuy && params.amountSpecified < 0) || (isBuy && params.amountSpecified > 0)) {
                uint256 quoteMagnitude = _extractQuoteMagnitude(isBuy, quoteDelta);
                if (quoteMagnitude > 0) {
                    uint256 tax = _collectPQHumanOrSiliconTax(poolId, cfg, sender, isBuy, quoteMagnitude, hookData);
                    if (tax > 0) {
                        return (this.afterSwap.selector, _safeInt128(tax));
                    }
                }
            }
            return (this.afterSwap.selector, 0);
        }

        TideState storage ts = tideStates[poolId];
        uint256 absQ = quoteDelta < 0 ? uint256(-int256(quoteDelta)) : uint256(int256(quoteDelta));
        uint256 absT = tokenDelta < 0 ? uint256(-int256(tokenDelta)) : uint256(int256(tokenDelta));
        uint256 execPriceE18 = (absQ > 0 && absT > 0) ? (absQ * 1e18) / absT : ts.lastPriceE18;

        _rollWindowIfExpired(ts, execPriceE18);

        if (isBuy) {
            ts.consecutiveSells = 0;
            if (execPriceE18 > 0) {
                ts.lastPriceE18 = execPriceE18;
                if (execPriceE18 > ts.windowAnchorPriceE18) {
                    ts.windowAnchorPriceE18 = execPriceE18;
                }
            }
            if (params.amountSpecified > 0) {
                uint256 quoteMag = _extractQuoteMagnitude(true, quoteDelta);
                uint256 tax = (quoteMag * XLayerConstants.TIDE_UPTREND_TAX_BPS) / XLayerConstants.BPS_DENOM;
                if (tax > 0) {
                    _takeAndForwardTax(poolId, cfg, true, tax);
                    return (this.afterSwap.selector, _safeInt128(tax));
                }
            }
            return (this.afterSwap.selector, 0);
        }

        ts.consecutiveSells += 1;
        if (execPriceE18 > 0) {
            ts.lastPriceE18 = execPriceE18;
        }
        uint16 dropBps = _calcDropBps(ts.windowAnchorPriceE18, ts.lastPriceE18);
        uint16 sellBps = _tierTaxBps(dropBps, ts.consecutiveSells, ts.maxExitTaxBps);

        if (params.amountSpecified < 0) {
            uint256 quoteMag = _extractQuoteMagnitude(false, quoteDelta);
            if (quoteMag > 0) {
                uint256 tax = (quoteMag * sellBps) / XLayerConstants.BPS_DENOM;
                if (tax > 0) {
                    _collectAndRouteTideSellTax(poolId, cfg, ts, sellBps, dropBps, ts.consecutiveSells, tax);
                    return (this.afterSwap.selector, _safeInt128(tax));
                }
            }
        }

        return (this.afterSwap.selector, 0);
    }

    function _resolveTideMode(uint8 templateId, uint16 taxBps) internal pure returns (uint8 tideMode) {
        if (templateId == XLayerConstants.TEMPLATE_PQ_PROOF_OF_HUMAN) {
            if (taxBps < XLayerConstants.PQ_SILICON_MIN_TAX_BPS || taxBps > XLayerConstants.PQ_SILICON_MAX_TAX_BPS) {
                revert InvalidTaxBps();
            }
            return templateId;
        }
        if (templateId == XLayerConstants.TEMPLATE_TIDE_BUYBACK || templateId == XLayerConstants.TEMPLATE_TIDE_DIP_REBATE)
        {
            if (taxBps < XLayerConstants.TIDE_MIN_EXIT_TAX_BPS || taxBps > XLayerConstants.TIDE_MAX_EXIT_TAX_BPS) {
                revert InvalidTaxBps();
            }
            return templateId;
        }
        if (templateId > XLayerConstants.TEMPLATE_STANDARD_MAX) revert InvalidTideMode();
        return 0;
    }

    function _collectPQHumanOrSiliconTax(
        bytes32 poolId,
        PoolTaxConfig memory cfg,
        address routerSender,
        bool isBuy,
        uint256 quoteAmount,
        bytes calldata hookData
    ) internal returns (uint256 tax) {
        // Only canonical UniversalRouter (not custom MEV bot wrapper contracts!) + fresh single-use dynamic
        // X Layer ML-DSA-65 + Anti-Crawler Gateway proof in hookData + <= 2 swaps/block earns 0.5% Human Tax!
        address origin = tx.origin;
        bool isHuman = false;
        if (
            pqPassport != address(0) &&
            hookData.length >= 256 &&
            routerSender == XLayerConstants.UNISWAP_V4_UNIVERSAL_ROUTER
        ) {
            uint8 used = humanSwapsInBlock[poolId][origin][block.number];
            if (
                used < MAX_HUMAN_SWAPS_PER_BLOCK &&
                IPQHumanPassport(pqPassport).verifyAndConsumeSwapProof(
                    poolId, cfg.token, cfg.quoteAsset, origin, isBuy, hookData
                )
            ) {
                isHuman = true;
                humanSwapsInBlock[poolId][origin][block.number] = used + 1;
            }
        }

        if (isHuman) {
            tax = (quoteAmount * XLayerConstants.PQ_HUMAN_TAX_BPS) / XLayerConstants.BPS_DENOM;
            uint256 siliconTax = (quoteAmount * cfg.taxBps) / XLayerConstants.BPS_DENOM;
            uint256 saved = siliconTax > tax ? siliconTax - tax : 0;
            if (tax > 0) {
                totalHumanTaxByPool[poolId] += tax;
                _takeAndForwardTax(poolId, cfg, isBuy, tax);
            }
            emit PQHumanSwapDiscounted(poolId, origin, isBuy, tax, saved);
            return tax;
        }

        // Verified X Layer 196 Official OKX Wallet / OKX DEX Uniswap V4 Adapter & Routers -> 2.0% friendly rate (PQ_OKX_DEX_TAX_BPS = 200)
        if (_isOfficialOkxDexSender(routerSender)) {
            uint16 okxBps = cfg.taxBps < XLayerConstants.PQ_OKX_DEX_TAX_BPS
                ? cfg.taxBps
                : XLayerConstants.PQ_OKX_DEX_TAX_BPS;
            tax = (quoteAmount * okxBps) / XLayerConstants.BPS_DENOM;
            if (tax > 0) {
                totalOkxDexTaxByPool[poolId] += tax;
                _takeAndForwardTax(poolId, cfg, isBuy, tax);
            }
            emit OkxDexSwapDiscounted(poolId, routerSender, isBuy, tax);
            return tax;
        }

        // Trading Bot (Axiom / GMGN direct / MEV bot / custom script): 4.0% default Trading Bot Tax (3%-8%)
        // Routed via vault._distributeTax(): mother coin ($QEVY) = 10% treasury + 90% $QEVY burn;
        // third-party coin = 10% protocol share (5% $QEVY burn + 5% treasury) + 90% creator splitMode.
        tax = (quoteAmount * cfg.taxBps) / XLayerConstants.BPS_DENOM;
        if (tax == 0) return 0;

        totalSiliconTaxByPool[poolId] += tax;
        IV4PoolManagerSettlement(poolManager).take(cfg.quoteAsset, address(this), tax);

        uint256 protoCut = (tax * XLayerConstants.MAX_PROTOCOL_RAKE_BPS) / XLayerConstants.BPS_DENOM;
        uint256 buybackCut = tax - protoCut;

        // Forward full tax to vault (vault canonically splits 10% DEV treasury + 90% $QEVY mother-coin buyback & burn)
        _sendVaultRevenue(cfg, tax, 0, tax);

        emit SiliconTaxHarvested(poolId, origin, isBuy, tax, protoCut, buybackCut);
    }

    function _isOfficialOkxDexSender(address routerSender) internal pure returns (bool) {
        return routerSender == XLayerConstants.OKX_DEX_V4_ADAPTER
            || routerSender == XLayerConstants.OKX_DEX_ROUTER_V1
            || routerSender == XLayerConstants.OKX_DEX_ROUTER_V2;
    }

    function _callVaultCurveBuy(PoolTaxConfig memory cfg, uint256 quoteIn, address trader, uint256 maxClaimUse)
        internal
        returns (uint256 tokensOut, uint256 usedClaims)
    {
        if (cfg.quoteAsset == address(0)) {
            return IQevyVaultHookBridge(cfg.vault).hookCurveBuy{value: quoteIn}(quoteIn, trader, maxClaimUse);
        }
        cfg.quoteAsset.safeApprove(cfg.vault, quoteIn);
        return IQevyVaultHookBridge(cfg.vault).hookCurveBuy(quoteIn, trader, maxClaimUse);
    }

    function _rollWindowIfExpired(TideState storage ts, uint256 fallbackPriceE18) internal {
        if (block.timestamp >= uint256(ts.windowStart) + XLayerConstants.TIDE_WINDOW_SECONDS) {
            uint256 newAnchor = ts.lastPriceE18 > 0 ? ts.lastPriceE18 : fallbackPriceE18;
            ts.windowStart = uint64(block.timestamp);
            ts.windowAnchorPriceE18 = newAnchor;
            ts.consecutiveSells = 0;
        } else if (ts.windowAnchorPriceE18 == 0 && fallbackPriceE18 > 0) {
            ts.windowAnchorPriceE18 = fallbackPriceE18;
        }
    }

    function _calcDropBps(uint256 anchorPriceE18, uint256 currentPriceE18) internal pure returns (uint16) {
        if (anchorPriceE18 == 0 || currentPriceE18 >= anchorPriceE18) return 0;
        uint256 drop = ((anchorPriceE18 - currentPriceE18) * XLayerConstants.BPS_DENOM) / anchorPriceE18;
        return drop > XLayerConstants.BPS_DENOM ? XLayerConstants.BPS_DENOM : uint16(drop);
    }

    function _tierTaxBps(uint16 dropBps, uint16 sellStreak, uint16 maxExitBps) internal pure returns (uint16) {
        uint16 raw;
        if (dropBps >= TIDE_DROP_TIER3_BPS || sellStreak >= 7) {
            raw = maxExitBps;
        } else if (dropBps >= TIDE_DROP_TIER2_BPS || sellStreak >= 5) {
            raw = XLayerConstants.TIDE_MID_EXIT_TAX_BPS;
        } else if (dropBps >= TIDE_DROP_TIER1_BPS || sellStreak >= 3) {
            raw = XLayerConstants.TIDE_MIN_EXIT_TAX_BPS;
        } else {
            return XLayerConstants.TIDE_UPTREND_TAX_BPS;
        }
        return raw > maxExitBps ? maxExitBps : raw;
    }

    function _collectAndRouteTideSellTax(
        bytes32 poolId,
        PoolTaxConfig memory cfg,
        TideState storage ts,
        uint16 sellBps,
        uint16 dropBps,
        uint16 sellStreak,
        uint256 tax
    ) internal {
        if (sellBps >= XLayerConstants.TIDE_MIN_EXIT_TAX_BPS) {
            IV4PoolManagerSettlement(poolManager).take(cfg.quoteAsset, address(this), tax);
            ts.totalTideTaxCollected += tax;
            ts.lastDumpAt = uint64(block.timestamp);

            if (cfg.tideMode == XLayerConstants.TEMPLATE_TIDE_BUYBACK) {
                _forwardTideBuyback(cfg, tax, false);
            } else {
                uint256 protoCut = (tax * XLayerConstants.MAX_PROTOCOL_RAKE_BPS) / XLayerConstants.BPS_DENOM;
                if (protoCut > 0) {
                    _forwardTideProtocolRake(cfg, protoCut, tax);
                }
                ts.dipRebatePool += (tax - protoCut);
            }
            emit TideExitTaxApplied(poolId, cfg.vault, sellBps, dropBps, sellStreak, tax, cfg.tideMode);
        } else {
            _takeAndForwardTax(poolId, cfg, false, tax);
        }
    }

    function _takeAndForwardTax(bytes32 poolId, PoolTaxConfig memory cfg, bool isBuy, uint256 tax) internal {
        IV4PoolManagerSettlement(poolManager).take(cfg.quoteAsset, address(this), tax);
        _forwardNormalTaxFromHookBalance(poolId, cfg, isBuy, tax);
    }

    function _quoteBuyExactOut(address vault, uint256 tokensWanted) internal view returns (uint256) {
        (uint256 vQuote, uint256 vToken, uint256 prinR, uint256 sold, uint16 tax) =
            IQevyVaultHookBridge(vault).getCurveState();
        if (tokensWanted == 0 || tokensWanted >= vToken || sold + tokensWanted > 800_000_000 * 1e18) return 0;
        uint256 netIn = V4MathLib.mulDiv(tokensWanted, vQuote + prinR, vToken - tokensWanted) + 1;
        uint256 netFactor = XLayerConstants.BPS_DENOM - tax;
        return (netIn * XLayerConstants.BPS_DENOM + netFactor - 1) / netFactor;
    }

    function _quoteSellExactOut(address vault, uint256 netQuoteWanted) internal view returns (uint256) {
        (uint256 vQuote, uint256 vToken, uint256 prinR,, uint16 tax) = IQevyVaultHookBridge(vault).getCurveState();
        if (netQuoteWanted == 0 || prinR == 0) return 0;
        uint256 netFactor = XLayerConstants.BPS_DENOM - tax;
        uint256 grossWanted = (netQuoteWanted * XLayerConstants.BPS_DENOM + netFactor - 1) / netFactor;
        uint256 x = vQuote + prinR;
        if (grossWanted >= prinR || grossWanted >= x) return 0;
        return V4MathLib.mulDiv(grossWanted, vToken, x - grossWanted) + 1;
    }

    function _forwardNormalTaxFromHookBalance(bytes32 poolId, PoolTaxConfig memory cfg, bool isBuy, uint256 tax)
        internal
    {
        _sendVaultRevenue(cfg, tax, 0, tax);
        emit V4SwapTaxCollected(poolId, cfg.vault, isBuy, tax);
    }

    function _forwardTideBuyback(PoolTaxConfig memory cfg, uint256 amount, bool alreadyTaxed) internal {
        _sendVaultRevenue(cfg, amount, alreadyTaxed ? 2 : 1, amount);
    }

    function _forwardTideProtocolRake(PoolTaxConfig memory cfg, uint256 rakeAmount, uint256 grossTaxBase) internal {
        _sendVaultRevenue(cfg, rakeAmount, 3, grossTaxBase);
    }

    function _sendVaultRevenue(PoolTaxConfig memory cfg, uint256 amount, uint8 kind, uint256 grossBase) internal {
        if (cfg.quoteAsset == address(0)) {
            IQevyVaultHookBridge(cfg.vault).receiveHookRevenue{value: amount}(amount, kind, grossBase);
        } else {
            cfg.quoteAsset.safeApprove(cfg.vault, amount);
            IQevyVaultHookBridge(cfg.vault).receiveHookRevenue(amount, kind, grossBase);
        }
    }

    function _settleToPoolManager(address currency, uint256 amount) internal {
        if (currency == address(0)) {
            IV4PoolManagerSettlement(poolManager).settle{value: amount}();
        } else {
            IV4PoolManagerSettlement(poolManager).sync(currency);
            currency.safeTransfer(poolManager, amount);
            IV4PoolManagerSettlement(poolManager).settle();
        }
    }

    function _extractQuoteMagnitude(bool isBuy, int128 quoteDelta) internal pure returns (uint256) {
        if (!isBuy && quoteDelta > 0) return uint256(int256(quoteDelta));
        if (isBuy && quoteDelta < 0) return uint256(-int256(quoteDelta));
        return 0;
    }

    function _safeInt128(uint256 v) internal pure returns (int128) {
        if (v > uint128(type(int128).max)) revert AmountOverflow();
        // forge-lint: disable-next-line(unsafe-typecast)
        return int128(int256(v));
    }

    function _toBeforeSwapDelta(int128 deltaSpecified, int128 deltaUnspecified) internal pure returns (int256 res) {
        assembly {
            res := or(shl(128, deltaSpecified), and(sub(shl(128, 1), 1), deltaUnspecified))
        }
    }

    function _amount0(int256 delta) internal pure returns (int128) {
        return int128(delta >> 128);
    }

    function _amount1(int256 delta) internal pure returns (int128) {
        return int128(delta);
    }
}
