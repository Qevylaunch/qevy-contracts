// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {QevyToken} from "./QevyToken.sol";
import {QevyFlywheelTreasury} from "./QevyFlywheelTreasury.sol";
import {XLayerConstants} from "./XLayerConstants.sol";
import {SafeTransferLib} from "./SafeTransferLib.sol";
import {V4MathLib} from "./V4MathLib.sol";

interface IAaveV3YieldAdapterVault {
    function deposit(address quoteAsset, uint256 amount) external payable returns (uint256 shares);
    function withdrawPrincipal(address quoteAsset, uint256 requestedAmount)
        external
        returns (uint256 returnedPrincipal, uint256 realizedLoss);
    function harvestYield(address quoteAsset) external returns (uint256 yieldAmount);
    function withdrawAll(address quoteAsset)
        external
        returns (uint256 returnedPrincipal, uint256 realizedYield, uint256 realizedLoss);
}

interface IPQVerifier {
    function verifyWithPubKeyHash(
        uint8 scheme,
        bytes32 expectedPubKeyHash,
        bytes32 msgDigest,
        bytes calldata pubKey,
        bytes calldata sig
    ) external view returns (bool);
}

interface IERC20Bal {
    function balanceOf(address account) external view returns (uint256);
}

interface IPermit2 {
    function approve(address token, address spender, uint160 amount, uint48 expiration) external;
}

interface IQevyV4TaxHook {
    function computeV4Math(uint256 a0, uint256 a1)
        external
        pure
        returns (uint160 sqrtPriceX96, uint128 liquidity);
    function computeSingleSidedLaunchMath(uint256 graduationTarget, uint256 totalSupply, bool tokenIsCurrency0)
        external
        pure
        returns (uint160 sqrtPriceX96, int24 tickLower, int24 tickUpper, uint128 liquidity);
    function registerCurvePool(
        bytes32 poolId,
        address vault,
        address quoteAsset,
        address token,
        uint16 taxBps,
        uint8 templateId
    ) external;
    function setGraduating(bytes32 poolId, bool flag) external;
    function markGraduated(bytes32 poolId, uint256 initialPriceE18) external;
    function redeemCurveTokenClaims(bytes32 poolId) external returns (uint256 redeemed);
    function registerGraduatedPool(
        bytes32 poolId,
        address vault,
        address quoteAsset,
        address token,
        uint16 taxBps,
        uint8 templateId,
        uint256 initialPriceE18
    ) external;
}

struct PoolKey {
    address currency0;
    address currency1;
    uint24 fee;
    int24 tickSpacing;
    address hooks;
}

struct SwapParams {
    bool zeroForOne;
    int256 amountSpecified;
    uint160 sqrtPriceLimitX96;
}

interface IUniswapV4PoolManager {
    function initialize(PoolKey memory key, uint160 sqrtPriceX96) external returns (int24 tick);
    function unlock(bytes calldata data) external returns (bytes memory);
    function swap(PoolKey memory key, SwapParams memory params, bytes calldata hookData)
        external
        returns (int256 delta);
    function sync(address currency) external;
    function settle() external payable returns (uint256 paid);
    function take(address currency, address to, uint256 amount) external;
    function extsload(bytes32 slot) external view returns (bytes32 value);
}

interface IUniswapV4PositionManager {
    function nextTokenId() external view returns (uint256);
    function modifyLiquidities(bytes calldata unlockData, uint256 deadline) external payable;
}

/// @title QevyReserveVault
/// @notice EIP-1167 cloneable isolated reserve vault per Qevy pool on X Layer (Chain ID 196):
///         - Exact zero-gap 4/5 bonding curve (80% curve / 20% LP, 16x smooth multiple, 0 upfront LP).
///         - Unified 1%-10% buy/sell tax on curve AND post-graduation Uniswap V4 pool (90% project / 10% flywheel).
///         - Single-principal accounting: R = C + D, shortfallH, N = max(0, G - K - H), 10% protocol hard cap.
///         - Automatic synchronous principal withdrawal from AaveV3YieldAdapter on sells + real yield harvest.
///         - Atomic permissionless graduation into X Layer Uniswap V4 with live QevyV4TaxHook & permanent LP lock.
///         - Action-level Post-Quantum governance (ML-DSA-65 / SLH-DSA) via X Layer native precompiles.
contract QevyReserveVault {
    using SafeTransferLib for address;

    uint16 public constant PROTOCOL_RAKE_BPS = 1000;
    uint16 public constant MAX_PROTOCOL_RAKE_BPS = 1000;
    uint16 private constant BPS_DENOM = 10000;

    uint8 private constant SPLIT_100_0 = 0; // 100% project buyback & burn
    uint8 private constant SPLIT_75_25 = 1; // 75% project buyback / 25% creator tax beneficiary
    uint8 private constant SPLIT_50_50 = 2; // 50% project buyback / 50% creator tax beneficiary
    uint8 private constant SPLIT_0_100 = 3; // 100% creator / app tax beneficiary revenue

    uint8 private constant PQ_SCHEME_ML_DSA_65 = 1;
    uint8 private constant PQ_SCHEME_SLH_DSA = 2;

    uint8 private constant ACTION_POLICY_MIGRATION = 1;
    uint8 private constant ACTION_SET_AMOUNT_CAP = 4;

    uint16 private constant MIN_LIQUID_CASH_BUFFER_BPS = 2000; // 20% minimum liquid cash reserve on Aave deposits
    uint64 private constant TIMELOCK_DELAY = 48 hours;
    bytes32 private constant PQ_ACTION_DOMAIN = keccak256("QEVY_PQ_ACTION_V0_4");

    // Exact zero-gap 4/5 curve: 800M curve sale / 200M LP reserve, r = graduationTarget / 3,
    // Y0 = 1,000M + 200M/3 => 16x multiple, marginal graduation price == Q_grad / 200M (0.00% gap).
    uint256 public constant TOTAL_SUPPLY = 1_000_000_000 * 1e18;
    uint256 public constant CURVE_SALE_SUPPLY = 800_000_000 * 1e18;
    uint256 public constant LP_RESERVE_SUPPLY = 200_000_000 * 1e18;
    uint256 private constant INITIAL_VIRTUAL_TOKEN_RESERVE = 1_066_666_666_666_666_666_666_666_667;

    // Uniswap V4 PositionManager Action IDs (v1.0)
    uint8 private constant V4_ACTION_MINT_POSITION = 0x02;
    uint8 private constant V4_ACTION_SETTLE_PAIR = 0x0d;
    uint8 private constant V4_ACTION_SWEEP = 0x14;

    struct InitParams {
        uint256 poolId;
        address factory;
        address creator;
        address flywheelTreasury;
        address strategyAdapter;
        address pqVerifier;
        address v4TaxHook;
        address quoteAsset;
        uint256 graduationTarget;
        uint16 taxBps;
        bool usesYieldAdapter;
        uint8 templateId;
        uint8 strategyId;
        uint8 splitMode;
        bytes32 policyHash;
        uint8 pqScheme;
        bytes32 pqPubKeyHash;
    }

    struct PQAction {
        uint8 actionType;
        bytes32 oldPolicyHash;
        bytes32 newPolicyHash;
        uint256 amountCap;
        bytes32 pqSigDigest;
        uint8 scheme;
        uint256 nonce;
        uint64 validAfter;
        uint64 deadline;
        bool executed;
    }

    bool private _initialized;
    uint8 public templateId;
    uint8 public strategyId;
    uint8 public splitMode;
    uint16 public taxBps;
    address public v4TaxHook;

    uint256 public poolId;
    address public factory;
    address public creator;
    address public taxBeneficiary;
    QevyFlywheelTreasury public flywheelTreasury;
    address public pqVerifier;
    address public quoteAsset;
    uint256 public graduationTarget;
    uint256 public virtualQuoteReserve;

    QevyToken public token;

    // Curve state
    uint256 public virtualTokenReserve;
    uint256 public curveTokensSold;

    // Graduation state
    bool public graduated;
    bool public usesYieldAdapter;
    uint8 public pqScheme;
    address public strategyAdapter;

    bytes32 public curvePoolId;
    uint160 public openingSqrtPriceX96;
    bytes32 public graduatedPoolId;
    uint256 public graduatedLpTokenId;

    // Single-principal accounting
    uint256 public principalR;
    uint256 public cashC;
    uint256 public deployedD;
    uint256 public shortfallH;

    // Settled yield & unified tax accounting
    uint256 public projectBuybackBudget;
    uint256 public projectStakerAccrued;
    uint256 public creatorTaxPending;
    uint256 public totalCreatorTaxClaimed;
    uint256 public totalProtocolYieldRouted;
    uint256 public settledCostAccrued;
    uint256 public totalProjectBuybackSpent;
    uint256 public totalProjectTokensBurned;
    uint256 public totalTaxCollected;
    uint256 public totalExternalTaxCollected;
    uint256 public epochCount;

    // Governance & PQ policy state
    uint256 public deploymentCap;
    bytes32 public policyHash;
    bytes32 public pqPubKeyHash;
    uint256 public policyVersion;

    uint256 private _locked;

    mapping(uint256 => bool) public usedPQNonces;
    mapping(bytes32 => PQAction) public pqActions;
    mapping(uint256 => uint256) public epochTrancheId;

    event TokenBound(address indexed token);
    event TaxBeneficiaryUpdated(address indexed previousBeneficiary, address indexed newBeneficiary);
    event CreatorTaxClaimed(address indexed beneficiary, uint256 amount);
    event CurveTrade(address indexed trader, bool isBuy, uint256 quoteAmount, uint256 tokenAmount, uint256 principalR);
    event TaxDistributed(
        uint256 taxAmount,
        uint256 projectBuyback,
        uint256 projectStaker,
        uint256 protocolShare,
        bool isExternal
    );
    event AutoLiquidityWithdrawn(uint256 requestedDeficit, uint256 withdrawnPrincipal, uint256 realizedLoss);
    event ReserveDeployed(uint256 amount, uint256 cashAfter, uint256 deployedAfter, uint256 minLiquidBuffer);
    event EpochSettled(
        uint256 indexed epochId,
        uint256 returnedPrincipal,
        uint256 grossYieldG,
        uint256 costK,
        uint256 realizedLoss,
        uint256 netYieldN,
        uint256 projectBuyback,
        uint256 projectStaker,
        uint256 protocolShare,
        uint256 shortfallAfter
    );
    event ProjectBuybackExecuted(
        address indexed caller,
        uint256 quoteSpent,
        uint256 tokensBurned,
        uint256 cumulativeBurned
    );
    event Graduated(bytes32 indexed v4PoolId, uint256 indexed lpTokenId, uint256 quoteMigrated, uint256 tokensMigrated);
    event PQActionProposed(
        bytes32 indexed actionId,
        uint8 actionType,
        bytes32 oldPolicyHash,
        bytes32 newPolicyHash,
        uint256 amountCap,
        bytes32 pqSigDigest,
        uint8 scheme,
        uint256 nonce,
        uint64 validAfter,
        uint64 deadline
    );
    event PQActionExecuted(bytes32 indexed actionId, uint8 actionType, bytes32 newPolicyHash, uint256 policyVersion);

    error AlreadyInitialized();
    error Unauthorized();
    error ZeroAddress();
    error ZeroAmount();
    error TokenAlreadyBound();
    error TokenNotBound();
    error InvalidSplitMode();
    error InvalidTaxBps();
    error InvalidPQScheme();
    error InvalidPQSignatureDigest();
    error InvalidActionType();
    error InvalidGraduationTarget();
    error DeadlineExpired();
    error SlippageExceeded();
    error CurveSupplyExceeded();
    error InsufficientCash();
    error InsufficientPrincipal();
    error AlreadyGraduated();
    error GraduationTargetNotReached();
    error DeployedFundsMustBeReturned();
    error ActiveShortfallBlocksAction();
    error LiquidityFloorBreached();
    error DeploymentCapExceeded();
    error QuoteValueMismatch();
    error UnexpectedNativeValue();
    error YieldAdapterNotConfigured();
    error NoYieldAccrued();
    error PQSignatureVerificationFailed();
    error NonceAlreadyUsed();
    error TimelockTooShort();
    error InvalidDeadline();
    error ActionAlreadyExists();
    error ActionNotFound();
    error ActionAlreadyExecuted();
    error TimelockNotElapsed();
    error ActionExpired();
    error NoBuybackBudget();
    error TransferFailed();
    error Reentrancy();

    modifier nonReentrant() {
        if (_locked != 1) revert Reentrancy();
        _locked = 2;
        _;
        _locked = 1;
    }

    /// @notice Locks the implementation contract so initialize() can only run on EIP-1167 clones.
    constructor() {
        _initialized = true;
    }

    /// @notice Initializes an immutable, zero-privilege EIP-1167 minimal proxy clone of QevyReserveVault.
    function initialize(InitParams calldata p) external {
        if (_initialized) revert AlreadyInitialized();
        if (p.factory == address(0) || p.creator == address(0) || p.flywheelTreasury == address(0)) {
            revert ZeroAddress();
        }
        if (p.splitMode > SPLIT_0_100) revert InvalidSplitMode();
        if (p.taxBps > XLayerConstants.MAX_TAX_BPS) revert InvalidTaxBps();
        if (p.taxBps != 0 && p.taxBps < XLayerConstants.MIN_PUBLIC_TAX_BPS) revert InvalidTaxBps();
        if (p.pqScheme != PQ_SCHEME_ML_DSA_65 && p.pqScheme != PQ_SCHEME_SLH_DSA) revert InvalidPQScheme();
        if (p.pqPubKeyHash == bytes32(0)) revert InvalidPQSignatureDigest();
        if (p.graduationTarget < 3) revert InvalidGraduationTarget();

        _initialized = true;
        _locked = 1;

        poolId = p.poolId;
        factory = p.factory;
        creator = p.creator;
        taxBeneficiary = p.creator;
        flywheelTreasury = QevyFlywheelTreasury(p.flywheelTreasury);
        strategyAdapter = p.strategyAdapter;
        pqVerifier = p.pqVerifier;
        v4TaxHook = p.v4TaxHook;
        quoteAsset = p.quoteAsset;
        graduationTarget = p.graduationTarget;
        virtualQuoteReserve = (p.graduationTarget + 2) / 3;
        virtualTokenReserve = INITIAL_VIRTUAL_TOKEN_RESERVE;
        taxBps = p.taxBps;
        usesYieldAdapter = p.usesYieldAdapter;

        templateId = p.templateId;
        strategyId = p.strategyId;
        splitMode = p.splitMode;

        policyHash = p.policyHash;
        pqScheme = p.pqScheme;
        pqPubKeyHash = p.pqPubKeyHash;
        policyVersion = 1;
    }

    receive() external payable {}

    /// @notice ERC-721 receiver hook so Uniswap V4 PositionManager LP NFTs lock permanently inside this vault.
    function onERC721Received(address, address, uint256, bytes calldata) external pure returns (bytes4) {
        return 0x150b7a02;
    }

    function bindToken(address _token) external {
        if (msg.sender != factory) revert Unauthorized();
        if (address(token) != address(0)) revert TokenAlreadyBound();
        if (_token == address(0)) revert ZeroAddress();
        token = QevyToken(_token);
        emit TokenBound(_token);

        // v3 Block-0 Real Single-Sided Uniswap V4 Pool:
        // Initializes the official Uniswap V4 pool AND permanently mints all 1,000,000,000 tokens as real
        // single-sided concentrated liquidity (0 upfront quote, PoolManager LIQUIDITY > 0 at Block 0!) so
        // Axiom, GMGN, OKX DEX, DexScreener, and UniversalRouter discover, chart, and trade immediately.
        if (v4TaxHook != address(0) && XLayerConstants.UNISWAP_V4_POOL_MANAGER.code.length > 0) {
            PoolKey memory key = _poolKey(v4TaxHook);
            bytes32 v4PoolId = keccak256(abi.encode(key));
            bool tokenIsC0 = (key.currency0 == _token);

            (uint160 initSqrt, int24 tickLower, int24 tickUpper, uint128 liq) =
                IQevyV4TaxHook(v4TaxHook).computeSingleSidedLaunchMath(graduationTarget, TOTAL_SUPPLY, tokenIsC0);

            IQevyV4TaxHook(v4TaxHook).registerCurvePool(
                v4PoolId, address(this), quoteAsset, _token, taxBps, templateId
            );
            IQevyV4TaxHook(v4TaxHook).setGraduating(v4PoolId, true);
            IUniswapV4PoolManager(XLayerConstants.UNISWAP_V4_POOL_MANAGER).initialize(key, initSqrt);

            (uint256 a0, uint256 a1) = tokenIsC0 ? (TOTAL_SUPPLY, uint256(0)) : (uint256(0), TOTAL_SUPPLY);
            uint256 lpId = _mintLockedV4PositionRange(key, tickLower, tickUpper, a0, a1, liq);

            curvePoolId = v4PoolId;
            openingSqrtPriceX96 = initSqrt;
            graduated = true;
            graduatedPoolId = v4PoolId;
            graduatedLpTokenId = lpId;

            uint256 initPriceE18 = V4MathLib.mulDiv(graduationTarget, 1e18, TOTAL_SUPPLY * 3);
            IQevyV4TaxHook(v4TaxHook).markGraduated(v4PoolId, initPriceE18 == 0 ? 1 : initPriceE18);
            emit Graduated(v4PoolId, lpId, 0, TOTAL_SUPPLY);
        }
    }

    /// @notice Returns live curve state in a single call for routers & `QevyV4TaxHook`.
    function getCurveState()
        external
        view
        returns (uint256 vQuote, uint256 vToken, uint256 prinR, uint256 sold, uint16 tax)
    {
        return (virtualQuoteReserve, virtualTokenReserve, principalR, curveTokensSold, taxBps);
    }

    /// @notice Constant-product buy quote after unified `taxBps` deduction.
    function quoteBuy(uint256 quoteIn) public view returns (uint256 tokensOut) {
        if (quoteIn == 0) return 0;
        uint256 netIn = quoteIn - (quoteIn * taxBps) / BPS_DENOM;
        if (netIn == 0) return 0;
        tokensOut = V4MathLib.mulDiv(netIn, virtualTokenReserve, virtualQuoteReserve + principalR + netIn);
    }

    /// @notice Constant-product sell quote returning net quote payout after unified `taxBps` deduction.
    function quoteSell(uint256 tokenIn) public view returns (uint256 netQuoteOut) {
        uint256 grossOut = _quoteSellGross(tokenIn);
        if (grossOut == 0) return 0;
        netQuoteOut = grossOut - (grossOut * taxBps) / BPS_DENOM;
    }

    /// @notice Buy pool tokens: routes directly through the live Uniswap V4 pool (Block-0 v3 mode)
    ///         or offline fallback curve with unified `taxBps` (90% project / 10% flywheel).
    function buy(uint256 quoteIn, uint256 minTokensOut, uint64 deadline)
        external
        payable
        nonReentrant
        returns (uint256 tokensOut)
    {
        uint256 actualIn = _collectQuote(msg.sender, quoteIn);
        if (graduated) {
            return _buyGraduated(msg.sender, actualIn, minTokensOut, deadline, true);
        }
        uint256 refund = 0;
        if (!graduated && address(token) != address(0) && actualIn > 0) {
            uint256 rem = CURVE_SALE_SUPPLY - curveTokensSold;
            if (rem > 0 && quoteBuy(actualIn) > rem) {
                uint256 x = virtualQuoteReserve + principalR;
                uint256 netNeed = V4MathLib.mulDiv(rem, x, virtualTokenReserve - rem) + 1;
                uint256 grossNeed = taxBps > 0
                    ? (netNeed * BPS_DENOM + (BPS_DENOM - taxBps) - 1) / (BPS_DENOM - taxBps)
                    : netNeed;
                if (grossNeed < actualIn) {
                    refund = actualIn - grossNeed;
                    actualIn = grossNeed;
                }
            }
        }
        (tokensOut,) = _buyCore(msg.sender, msg.sender, actualIn, minTokensOut, deadline, true, 0);
        if (refund > 0) {
            _sendQuote(msg.sender, refund);
        }
    }

    /// @notice Buy pool tokens for a designated recipient (Factory first-buy or Treasury flywheel).
    ///         When `graduated == true` and called by `flywheelTreasury`, seamlessly routes the swap
    ///         through the graduated Uniswap V4 pool (tax-exempt) so $QEVY perpetual buyback-and-burn
    ///         never freezes after graduation.
    function buyFor(address recipient, uint256 quoteIn, uint256 minTokensOut, uint64 deadline)
        external
        payable
        nonReentrant
        returns (uint256 tokensOut)
    {
        uint256 actualIn = _collectQuote(msg.sender, quoteIn);
        if (graduated) {
            if (msg.sender != address(flywheelTreasury) && msg.sender != factory) revert AlreadyGraduated();
            return _buyGraduated(recipient, actualIn, minTokensOut, deadline, msg.sender == factory);
        }
        (tokensOut,) = _buyCore(recipient, recipient, actualIn, minTokensOut, deadline, true, 0);
    }

    function _buyGraduated(
        address recipient,
        uint256 actualIn,
        uint256 minTokensOut,
        uint64 deadline,
        bool chargeTax
    ) internal returns (uint256 tokensOut) {
        if (recipient == address(0)) revert ZeroAddress();
        if (block.timestamp > deadline) revert DeadlineExpired();
        if (actualIn == 0) revert ZeroAmount();
        uint256 swapAmt = actualIn;
        if (chargeTax && taxBps > 0) {
            uint256 tax = (actualIn * taxBps) / BPS_DENOM;
            swapAmt = actualIn - tax;
            if (tax > 0) _distributeTax(tax, true);
        }
        bytes memory res = IUniswapV4PoolManager(XLayerConstants.UNISWAP_V4_POOL_MANAGER).unlock(
            abi.encode(uint8(0), swapAmt, minTokensOut)
        );
        tokensOut = abi.decode(res, (uint256));
        if (recipient != address(this)) {
            bool sent = token.transfer(recipient, tokensOut);
            if (!sent) revert TransferFailed();
        }
    }

    /// @notice Sell pool tokens back to the bonding curve with unified `taxBps` and automatic Aave V3 unwind.
    function sell(uint256 tokenIn, uint256 minQuoteOut, uint64 deadline)
        external
        nonReentrant
        returns (uint256 quoteOut)
    {
        return _sellInternal(msg.sender, msg.sender, tokenIn, minQuoteOut, deadline, true);
    }

    function _sellInternal(
        address payer,
        address trader,
        uint256 tokenIn,
        uint256 minQuoteOut,
        uint64 deadline,
        bool pullERC20
    ) internal returns (uint256 quoteOut) {
        if (graduated) revert AlreadyGraduated();
        if (address(token) == address(0)) revert TokenNotBound();
        if (block.timestamp > deadline) revert DeadlineExpired();
        if (tokenIn == 0) revert ZeroAmount();

        uint256 grossOut = _quoteSellGross(tokenIn);
        uint256 tax = (grossOut * taxBps) / BPS_DENOM;
        quoteOut = grossOut - tax;

        if (quoteOut == 0 || quoteOut < minQuoteOut) revert SlippageExceeded();
        if (grossOut > principalR) revert InsufficientPrincipal();

        if (grossOut > cashC && deployedD > 0 && usesYieldAdapter && strategyAdapter != address(0)) {
            uint256 deficit = grossOut - cashC;
            uint256 pullReq = deficit > deployedD ? deployedD : deficit;
            (uint256 withdrawn, uint256 loss) =
                IAaveV3YieldAdapterVault(strategyAdapter).withdrawPrincipal(quoteAsset, pullReq);
            if (withdrawn > 0) {
                uint256 dec = withdrawn > deployedD ? deployedD : withdrawn;
                deployedD -= dec;
                cashC += withdrawn;
            }
            if (loss > 0) {
                uint256 decLoss = loss > deployedD ? deployedD : loss;
                deployedD -= decLoss;
                shortfallH += decLoss;
            }
            emit AutoLiquidityWithdrawn(deficit, withdrawn, loss);
        }

        if (grossOut > cashC) revert InsufficientCash();

        if (pullERC20) {
            bool pulled = token.transferFrom(payer, address(this), tokenIn);
            if (!pulled) revert TransferFailed();
        }

        unchecked {
            principalR -= grossOut;
            cashC -= grossOut;
            virtualTokenReserve += tokenIn;
            curveTokensSold = tokenIn <= curveTokensSold ? curveTokensSold - tokenIn : 0;
        }

        _sendQuote(payer, quoteOut);
        if (tax > 0) {
            _distributeTax(tax, false);
        }

        emit CurveTrade(trader, false, quoteOut, tokenIn, principalR);
    }

    /// @notice Unified post-graduation revenue entrypoint invoked exclusively by `v4TaxHook`:
    ///         - kind == 0: Standard external V4 swap tax (90% project split / 10% flywheel).
    ///         - kind == 1: TideHook Mode A live dump tax (10% flywheel / 90% straight to projectBuybackBudget).
    ///         - kind == 2: TideHook Mode B 24h idle rebate sweep (100% post-rake straight to projectBuybackBudget).
    ///         - kind == 3: TideHook Mode B canonical 10% protocol rake slice (90% stays in hook dipRebatePool).
    function receiveHookRevenue(uint256 amount, uint8 kind, uint256 grossBase) external payable nonReentrant {
        if (v4TaxHook == address(0) || msg.sender != v4TaxHook) revert Unauthorized();
        uint256 actual = _collectQuote(msg.sender, amount);
        if (actual == 0) revert ZeroAmount();
        bool isMotherCoin = (address(this) == flywheelTreasury.platformVault());
        if (kind == 2) {
            // Already-taxed TideHook idle dip-rebate sweep -> 100% into this token's buyback defense
            if (isMotherCoin) {
                _forwardPlatformBuyback(actual);
            } else {
                projectBuybackBudget += actual;
            }
            return;
        }
        totalExternalTaxCollected += actual;
        if (kind == 0) {
            _distributeTax(actual, true);
        } else if (kind == 1) {
            // TideHook anti-dump exit tax: mother coin -> 10% treasury / 90% $QEVY burn;
            // third-party coin -> 10% protocol rake (5% $QEVY burn + 5% treasury) + 90% project buyback defense
            if (isMotherCoin) {
                _distributeTax(actual, true);
            } else {
                totalTaxCollected += actual;
                uint256 proto = (actual * PROTOCOL_RAKE_BPS) / BPS_DENOM;
                projectBuybackBudget += (actual - proto);
                _forwardProtocolRake(proto, actual);
            }
        } else {
            totalTaxCollected += actual;
            _forwardProtocolRake(actual, grossBase);
        }
    }

    /// @notice Allows the current project tax beneficiary (defaults to launcher) to rotate receiving address (e.g. app multisig).
    function setTaxBeneficiary(address newBeneficiary) external {
        if (msg.sender != taxBeneficiary) revert Unauthorized();
        if (newBeneficiary == address(0)) revert ZeroAddress();
        address prev = taxBeneficiary;
        taxBeneficiary = newBeneficiary;
        emit TaxBeneficiaryUpdated(prev, newBeneficiary);
    }

    /// @notice Permissionlessly transfers accrued creator/app tax revenue to `taxBeneficiary` (pull model prevents swap DoS).
    function claimCreatorTax() external nonReentrant returns (uint256 claimed) {
        claimed = creatorTaxPending;
        if (claimed == 0) revert ZeroAmount();
        creatorTaxPending = 0;
        totalCreatorTaxClaimed += claimed;
        _sendQuote(taxBeneficiary, claimed);
        emit CreatorTaxClaimed(taxBeneficiary, claimed);
    }

    function _forwardProtocolRake(uint256 protocolShare, uint256 grossBase) internal {
        if (protocolShare == 0) return;
        totalProtocolYieldRouted += protocolShare;
        if (quoteAsset == address(0)) {
            flywheelTreasury.receiveProtocolYield{value: protocolShare}(grossBase);
        } else {
            quoteAsset.safeApprove(address(flywheelTreasury), protocolShare);
            flywheelTreasury.receiveProtocolYieldERC20(quoteAsset, protocolShare, grossBase);
        }
    }

    function _forwardPlatformOwnFee(uint256 devShare) internal {
        if (devShare == 0) return;
        totalProtocolYieldRouted += devShare;
        if (quoteAsset == address(0)) {
            flywheelTreasury.receivePlatformOwnFee{value: devShare}();
        } else {
            quoteAsset.safeApprove(address(flywheelTreasury), devShare);
            flywheelTreasury.receivePlatformOwnFeeERC20(quoteAsset, devShare);
        }
    }

    function _forwardPlatformBuyback(uint256 buybackAmount) internal {
        if (buybackAmount == 0) return;
        totalProjectBuybackSpent += buybackAmount;
        if (quoteAsset == address(0)) {
            flywheelTreasury.receivePlatformBuyback{value: buybackAmount}();
        } else {
            quoteAsset.safeApprove(address(flywheelTreasury), buybackAmount);
            flywheelTreasury.receivePlatformBuybackERC20(quoteAsset, buybackAmount);
        }
    }

    /// @notice Permissionlessly deploys idle curve cash into the immutable AaveV3YieldAdapter while
    ///         enforcing an on-chain 20% minimum liquid cash reserve buffer (no admin/operator required).
    function deployToStrategy(uint256 amount) external nonReentrant {
        if (graduated) revert AlreadyGraduated();
        if (!usesYieldAdapter || strategyAdapter == address(0)) revert YieldAdapterNotConfigured();
        if (shortfallH > 0) revert ActiveShortfallBlocksAction();
        if (amount == 0) revert ZeroAmount();
        if (amount > cashC) revert InsufficientCash();

        uint256 cashAfter = cashC - amount;
        uint256 deployedAfter = deployedD + amount;
        uint256 minLiquidBuffer = (principalR * MIN_LIQUID_CASH_BUFFER_BPS) / BPS_DENOM;
        if (deploymentCap > 0 && deployedAfter > deploymentCap) revert DeploymentCapExceeded();
        if (cashAfter < minLiquidBuffer) revert LiquidityFloorBreached();

        cashC = cashAfter;
        deployedD = deployedAfter;

        if (quoteAsset == address(0)) {
            IAaveV3YieldAdapterVault(strategyAdapter).deposit{value: amount}(quoteAsset, amount);
        } else {
            quoteAsset.safeApprove(strategyAdapter, amount);
            IAaveV3YieldAdapterVault(strategyAdapter).deposit(quoteAsset, amount);
        }

        emit ReserveDeployed(amount, cashAfter, deployedAfter, minLiquidBuffer);
    }

    /// @notice Permissionlessly harvests real accrued Aave V3 interest from `AaveV3YieldAdapter` into epoch settlement.
    function harvestFromAdapter()
        external
        nonReentrant
        returns (uint256 netYieldN, uint256 projectBuyback, uint256 projectStaker, uint256 protocolShare)
    {
        if (!usesYieldAdapter || strategyAdapter == address(0)) revert YieldAdapterNotConfigured();

        uint256 grossYieldG = IAaveV3YieldAdapterVault(strategyAdapter).harvestYield(quoteAsset);
        if (grossYieldG == 0) revert NoYieldAccrued();

        return _settleEpochAccounting(0, grossYieldG, 0, 0);
    }

    /// @notice Executes project token buyback & permanent burn using settled `projectBuybackBudget`.
    ///         Works BOTH pre-graduation (buying on the bonding curve) AND post-graduation (swapping
    ///         directly through the graduated Uniswap V4 pool via `PoolManager.unlock` + permanent burn).
    function executeProjectBuyback(uint256 maxSpend, uint256 minTokensOut, uint64 deadline)
        external
        nonReentrant
        returns (uint256 tokensBurned)
    {
        if (shortfallH > 0) revert ActiveShortfallBlocksAction();
        if (projectBuybackBudget == 0) revert NoBuybackBudget();
        if (block.timestamp > deadline) revert DeadlineExpired();

        uint256 spend = maxSpend == 0 || maxSpend > projectBuybackBudget ? projectBuybackBudget : maxSpend;
        projectBuybackBudget -= spend;
        totalProjectBuybackSpent += spend;

        if (!graduated) {
            (tokensBurned,) = _buyCore(address(this), address(this), spend, minTokensOut, deadline, false, 0);
        } else {
            bytes memory res = IUniswapV4PoolManager(XLayerConstants.UNISWAP_V4_POOL_MANAGER).unlock(
                abi.encode(uint8(0), spend, minTokensOut)
            );
            tokensBurned = abi.decode(res, (uint256));
        }

        token.burn(tokensBurned);
        totalProjectTokensBurned += tokensBurned;

        emit ProjectBuybackExecuted(msg.sender, spend, tokensBurned, totalProjectTokensBurned);
    }

    /// @notice Uniswap V4 PoolManager unlock callback: swaps quote -> `token` on the live Uniswap V4 pool
    ///         (used for DEV Block-0 first buy, direct vault buys, and automated buyback-and-burn).
    function unlockCallback(bytes calldata raw) external returns (bytes memory) {
        if (msg.sender != XLayerConstants.UNISWAP_V4_POOL_MANAGER || _locked != 2) {
            revert Unauthorized();
        }
        (, uint256 spend, uint256 minTokensOut) = abi.decode(raw, (uint8, uint256, uint256));
        if (!graduated) revert Unauthorized();

        PoolKey memory key = _poolKey(_activeHook());
        bool quoteIsCurrency0 = quoteAsset < address(token);

        // forge-lint: disable-next-line(unsafe-typecast)
        int256 swapDelta = IUniswapV4PoolManager(XLayerConstants.UNISWAP_V4_POOL_MANAGER).swap(
            key,
            SwapParams({
                zeroForOne: quoteIsCurrency0,
                amountSpecified: -int256(spend),
                sqrtPriceLimitX96: quoteIsCurrency0
                    ? XLayerConstants.MIN_SQRT_PRICE_PLUS_ONE
                    : XLayerConstants.MAX_SQRT_PRICE_MINUS_ONE
            }),
            ""
        );

        int128 quoteDelta;
        int128 tokenDelta;
        unchecked {
            // forge-lint: disable-next-line(unsafe-typecast)
            int128 d0 = int128(swapDelta >> 128);
            // forge-lint: disable-next-line(unsafe-typecast)
            int128 d1 = int128(swapDelta);
            quoteDelta = quoteIsCurrency0 ? d0 : d1;
            tokenDelta = quoteIsCurrency0 ? d1 : d0;
        }

        if (quoteDelta < 0) {
            // forge-lint: disable-next-line(unsafe-typecast)
            uint256 owed = uint256(-int256(quoteDelta));
            if (quoteAsset == address(0)) {
                IUniswapV4PoolManager(XLayerConstants.UNISWAP_V4_POOL_MANAGER).settle{value: owed}();
            } else {
                IUniswapV4PoolManager(XLayerConstants.UNISWAP_V4_POOL_MANAGER).sync(quoteAsset);
                quoteAsset.safeTransfer(XLayerConstants.UNISWAP_V4_POOL_MANAGER, owed);
                IUniswapV4PoolManager(XLayerConstants.UNISWAP_V4_POOL_MANAGER).settle();
            }
        }

        if (tokenDelta <= 0) revert SlippageExceeded();
        // forge-lint: disable-next-line(unsafe-typecast)
        uint256 tokensOut = uint256(int256(tokenDelta));
        if (tokensOut < minTokensOut) revert SlippageExceeded();

        IUniswapV4PoolManager(XLayerConstants.UNISWAP_V4_POOL_MANAGER).take(address(token), address(this), tokensOut);
        return abi.encode(tokensOut);
    }

    /// @notice Legacy graduation entrypoint (reverts AlreadyGraduated on X Layer v3 since V4 LP is minted at Block 0).
    function graduate()
        external
        nonReentrant
        returns (bytes32 v4PoolId, uint256 lpTokenId, uint256 quoteMigrated, uint256 tokensMigrated)
    {
        if (graduated) revert AlreadyGraduated();
        if (shortfallH > 0) revert ActiveShortfallBlocksAction();
        if (address(token) == address(0)) revert TokenNotBound();
        if (principalR < graduationTarget) revert GraduationTargetNotReached();
        graduated = true;
        v4PoolId = curvePoolId;
        lpTokenId = 0;
        quoteMigrated = cashC;
        tokensMigrated = token.balanceOf(address(this));
        principalR = 0;
        cashC = 0;
        emit Graduated(v4PoolId, lpTokenId, quoteMigrated, tokensMigrated);
    }

    function _quoteBalance() internal view returns (uint256) {
        return quoteAsset == address(0) ? address(this).balance : IERC20Bal(quoteAsset).balanceOf(address(this));
    }

    function _mintLockedV4PositionRange(
        PoolKey memory key,
        int24 tickLower,
        int24 tickUpper,
        uint256 a0,
        uint256 a1,
        uint128 liquidity
    )
        internal
        returns (uint256 lpTokenId)
    {
        uint48 exp = uint48(block.timestamp + 1 hours);
        if (key.currency0 != address(0) && a0 > 0) {
            key.currency0.safeApprove(XLayerConstants.PERMIT2, a0);
            // forge-lint: disable-next-line(unsafe-typecast)
            IPermit2(XLayerConstants.PERMIT2).approve(key.currency0, XLayerConstants.UNISWAP_V4_POSITION_MANAGER, uint160(a0), exp);
        }
        if (a1 > 0) {
            key.currency1.safeApprove(XLayerConstants.PERMIT2, a1);
            // forge-lint: disable-next-line(unsafe-typecast)
            IPermit2(XLayerConstants.PERMIT2).approve(key.currency1, XLayerConstants.UNISWAP_V4_POSITION_MANAGER, uint160(a1), exp);
        }

        lpTokenId = IUniswapV4PositionManager(XLayerConstants.UNISWAP_V4_POSITION_MANAGER).nextTokenId();

        bool isNative0 = key.currency0 == address(0);
        bool sendNative = isNative0 && a0 > 0;
        bytes[] memory params = new bytes[](sendNative ? 3 : 2);
        params[0] = abi.encode(
            key,
            tickLower,
            tickUpper,
            uint256(liquidity),
            // forge-lint: disable-next-line(unsafe-typecast)
            uint128(a0),
            // forge-lint: disable-next-line(unsafe-typecast)
            uint128(a1),
            address(this),
            bytes("")
        );
        params[1] = abi.encode(key.currency0, key.currency1);
        bytes memory actions;
        if (sendNative) {
            actions = abi.encodePacked(V4_ACTION_MINT_POSITION, V4_ACTION_SETTLE_PAIR, V4_ACTION_SWEEP);
            params[2] = abi.encode(address(0), address(this));
        } else {
            actions = abi.encodePacked(V4_ACTION_MINT_POSITION, V4_ACTION_SETTLE_PAIR);
        }

        IUniswapV4PositionManager(XLayerConstants.UNISWAP_V4_POSITION_MANAGER).modifyLiquidities{
            value: sendNative ? a0 : 0
        }(abi.encode(actions, params), block.timestamp);

        if (!isNative0 && a0 > 0) {
            key.currency0.safeApprove(XLayerConstants.PERMIT2, 0);
        }
        if (a1 > 0) {
            key.currency1.safeApprove(XLayerConstants.PERMIT2, 0);
        }
    }

    /// @notice Queues a post-quantum policy hash or deployment cap update after strict fail-closed
    ///         verification via X Layer native ML-DSA-65 / SLH-DSA precompile. Never moves funds or swaps adapters.
    function proposePQActionWithPrecompile(
        uint8 actionType,
        bytes32 newPolicyHash,
        uint256 amountCap,
        bytes calldata pubKey,
        bytes calldata sig,
        uint8 scheme,
        uint256 nonce,
        uint64 validAfter,
        uint64 deadline
    ) external returns (bytes32 actionId) {
        if (pqVerifier == address(0)) revert ZeroAddress();
        bytes32 msgDigest = keccak256(
            abi.encode(
                PQ_ACTION_DOMAIN,
                block.chainid,
                address(this),
                poolId,
                actionType,
                policyHash,
                newPolicyHash,
                amountCap,
                scheme,
                nonce,
                validAfter,
                deadline
            )
        );

        bool valid = IPQVerifier(pqVerifier).verifyWithPubKeyHash(scheme, pqPubKeyHash, msgDigest, pubKey, sig);
        if (!valid) revert PQSignatureVerificationFailed();

        return _queuePQAction(actionType, newPolicyHash, amountCap, keccak256(sig), scheme, nonce, validAfter, deadline);
    }

    function executePQAction(bytes32 actionId) external {
        PQAction storage action = pqActions[actionId];
        if (action.validAfter == 0) revert ActionNotFound();
        if (action.executed) revert ActionAlreadyExecuted();
        if (block.timestamp < action.validAfter) revert TimelockNotElapsed();
        if (block.timestamp > action.deadline) revert ActionExpired();

        action.executed = true;

        if (action.newPolicyHash != bytes32(0)) {
            policyHash = action.newPolicyHash;
        }
        if (action.actionType == ACTION_SET_AMOUNT_CAP) {
            deploymentCap = action.amountCap;
        }

        policyVersion += 1;

        emit PQActionExecuted(actionId, action.actionType, policyHash, policyVersion);
    }

    function _quoteSellGross(uint256 tokenIn) internal view returns (uint256 grossOut) {
        if (tokenIn == 0 || principalR == 0) return 0;
        uint256 x = virtualQuoteReserve + principalR;
        grossOut = V4MathLib.mulDiv(tokenIn, x, virtualTokenReserve + tokenIn);
        if (grossOut > principalR) {
            grossOut = principalR;
        }
    }

    function _collectQuote(address from, uint256 quoteIn) internal returns (uint256 actualIn) {
        if (quoteAsset == address(0)) {
            if (quoteIn != 0 && quoteIn != msg.value) revert QuoteValueMismatch();
            actualIn = msg.value;
        } else {
            if (msg.value != 0) revert UnexpectedNativeValue();
            if (quoteIn == 0) revert ZeroAmount();
            quoteAsset.safeTransferFrom(from, address(this), quoteIn);
            actualIn = quoteIn;
        }
    }

    function _sendQuote(address to, uint256 amount) internal {
        if (amount == 0) return;
        if (quoteAsset == address(0)) {
            to.safeTransferNative(amount);
        } else {
            quoteAsset.safeTransfer(to, amount);
        }
    }

    function _activeHook() internal view returns (address) {
        return curvePoolId != bytes32(0)
            ? v4TaxHook
            : (v4TaxHook != address(0) && taxBps > 0 ? v4TaxHook : address(0));
    }

    function _poolKey(address hookAddr) internal view returns (PoolKey memory) {
        bool q0 = quoteAsset < address(token);
        return PoolKey({
            currency0: q0 ? quoteAsset : address(token),
            currency1: q0 ? address(token) : quoteAsset,
            fee: XLayerConstants.V4_GRADUATION_FEE,
            tickSpacing: XLayerConstants.V4_TICK_SPACING,
            hooks: hookAddr
        });
    }

    function _redeemHookClaims() internal {
        if (curvePoolId != bytes32(0) && v4TaxHook != address(0)) {
            IUniswapV4PoolManager(XLayerConstants.UNISWAP_V4_POOL_MANAGER).unlock(
                abi.encode(uint8(2), uint256(0), uint256(0))
            );
        }
    }

    function _buyCore(
        address recipient,
        address trader,
        uint256 quoteIn,
        uint256 minTokensOut,
        uint64 deadline,
        bool applyTax,
        uint256 maxClaimUse
    ) internal returns (uint256 tokensOut, uint256 usedClaims) {
        if (graduated) revert AlreadyGraduated();
        if (address(token) == address(0)) revert TokenNotBound();
        if (recipient == address(0)) revert ZeroAddress();
        if (block.timestamp > deadline) revert DeadlineExpired();
        if (quoteIn == 0) revert ZeroAmount();

        uint256 tax = applyTax ? (quoteIn * taxBps) / BPS_DENOM : 0;
        uint256 netQuoteIn = quoteIn - tax;
        if (netQuoteIn == 0) revert ZeroAmount();

        uint256 x = virtualQuoteReserve + principalR;
        tokensOut = V4MathLib.mulDiv(netQuoteIn, virtualTokenReserve, x + netQuoteIn);
        if (tokensOut == 0 || tokensOut < minTokensOut) revert SlippageExceeded();
        if (curveTokensSold + tokensOut > CURVE_SALE_SUPPLY) {
            if (v4TaxHook != address(0) && msg.sender == v4TaxHook) revert CurveSupplyExceeded();
            uint256 rem = CURVE_SALE_SUPPLY - curveTokensSold;
            if (rem == 0 || rem < minTokensOut) revert CurveSupplyExceeded();
            tokensOut = rem;
        }

        principalR += netQuoteIn;
        cashC += netQuoteIn;
        virtualTokenReserve -= tokensOut;
        curveTokensSold += tokensOut;

        usedClaims = tokensOut < maxClaimUse ? tokensOut : maxClaimUse;
        uint256 directNeeded = recipient == address(this) ? tokensOut : (tokensOut - usedClaims);
        if (directNeeded > 0) {
            if (token.balanceOf(address(this)) < directNeeded) {
                _redeemHookClaims();
            }
            if (recipient != address(this)) {
                bool sent = token.transfer(recipient, directNeeded);
                if (!sent) revert TransferFailed();
            }
        }

        if (tax > 0) {
            _distributeTax(tax, false);
        }

        emit CurveTrade(trader, true, netQuoteIn, tokensOut, principalR);
    }

    function _distributeTax(uint256 taxAmount, bool isExternal) internal {
        totalTaxCollected += taxAmount;
        (uint256 projectBuyback, uint256 projectStaker, uint256 protocolShare) =
            _distributeRevenue(taxAmount, epochCount, false);
        emit TaxDistributed(taxAmount, projectBuyback, projectStaker, protocolShare, isExternal);
    }

    function _distributeRevenue(uint256 amount, uint256, bool)
        internal
        returns (uint256 projectBuyback, uint256 projectBeneficiaryShare, uint256 protocolShare)
    {
        // Case A: Platform Mother Coin ($QEVY) -> 10% DEV Treasury + 90% Automated $QEVY Buyback & Permanent Burn
        if (address(this) == flywheelTreasury.platformVault()) {
            protocolShare = (amount * XLayerConstants.PLATFORM_TREASURY_SPLIT_BPS) / BPS_DENOM;
            projectBuyback = amount - protocolShare;
            projectBeneficiaryShare = 0;
            _forwardPlatformBuyback(projectBuyback);
            _forwardPlatformOwnFee(protocolShare);
            return (projectBuyback, projectBeneficiaryShare, protocolShare);
        }

        // Case B: Third-Party Project Token ->
        //   10% Protocol Revenue -> auto-splits 50/50 inside QevyFlywheelTreasury (5% $QEVY burn + 5% DEV treasury)
        //   90% Project Net Tax -> creator-configured split between Project Token Buyback & Project Tax Beneficiary
        protocolShare = (amount * PROTOCOL_RAKE_BPS) / BPS_DENOM;
        uint256 projectNet = amount - protocolShare;

        if (splitMode == SPLIT_100_0) {
            projectBuyback = projectNet;
        } else if (splitMode == SPLIT_75_25) {
            projectBuyback = (projectNet * 7500) / BPS_DENOM;
            projectBeneficiaryShare = projectNet - projectBuyback;
        } else if (splitMode == SPLIT_50_50) {
            projectBuyback = (projectNet * 5000) / BPS_DENOM;
            projectBeneficiaryShare = projectNet - projectBuyback;
        } else {
            // SPLIT_0_100: 100% of project net tax (90% gross) goes to creator/app taxBeneficiary
            projectBuyback = 0;
            projectBeneficiaryShare = projectNet;
        }

        if (projectBuyback > 0) {
            projectBuybackBudget += projectBuyback;
        }
        if (projectBeneficiaryShare > 0) {
            creatorTaxPending += projectBeneficiaryShare;
            projectStakerAccrued += projectBeneficiaryShare;
        }

        _forwardProtocolRake(protocolShare, amount);
    }

    function _settleEpochAccounting(
        uint256 returnedPrincipal,
        uint256 grossYieldG,
        uint256 costK,
        uint256 realizedLoss
    ) internal returns (uint256 netYieldN, uint256 projectBuyback, uint256 projectStaker, uint256 protocolShare) {
        if (returnedPrincipal > 0) {
            deployedD -= returnedPrincipal;
            cashC += returnedPrincipal;
        }

        if (realizedLoss > 0) {
            deployedD -= realizedLoss;
            shortfallH += realizedLoss;
        }

        uint256 totalObligation = costK + shortfallH;
        uint256 costCovered = grossYieldG < costK ? grossYieldG : costK;
        if (costCovered > 0) {
            settledCostAccrued += costCovered;
        }

        uint256 remainingGross = grossYieldG - costCovered;
        uint256 shortfallRecovered = remainingGross < shortfallH ? remainingGross : shortfallH;
        if (shortfallRecovered > 0) {
            uint256 principalDeficit = principalR > (cashC + deployedD) ? (principalR - cashC - deployedD) : 0;
            uint256 toPrincipalCash = shortfallRecovered < principalDeficit ? shortfallRecovered : principalDeficit;
            if (toPrincipalCash > 0) {
                cashC += toPrincipalCash;
            }
            uint256 toCostDebt = shortfallRecovered - toPrincipalCash;
            if (toCostDebt > 0) {
                settledCostAccrued += toCostDebt;
            }
        }

        if (grossYieldG >= totalObligation) {
            netYieldN = grossYieldG - totalObligation;
            shortfallH = 0;
        } else {
            netYieldN = 0;
            shortfallH = totalObligation - grossYieldG;
        }

        epochCount += 1;
        uint256 currentEpoch = epochCount;

        if (netYieldN > 0) {
            (projectBuyback, projectStaker, protocolShare) = _distributeRevenue(netYieldN, currentEpoch, true);
        }

        emit EpochSettled(
            currentEpoch,
            returnedPrincipal,
            grossYieldG,
            costK,
            realizedLoss,
            netYieldN,
            projectBuyback,
            projectStaker,
            protocolShare,
            shortfallH
        );
    }

    function _queuePQAction(
        uint8 actionType,
        bytes32 newPolicyHash,
        uint256 amountCap,
        bytes32 pqSigDigest,
        uint8 scheme,
        uint256 nonce,
        uint64 validAfter,
        uint64 deadline
    ) internal returns (bytes32 actionId) {
        if (actionType != ACTION_POLICY_MIGRATION && actionType != ACTION_SET_AMOUNT_CAP) revert InvalidActionType();
        if (scheme != PQ_SCHEME_ML_DSA_65 && scheme != PQ_SCHEME_SLH_DSA) revert InvalidPQScheme();
        if (pqSigDigest == bytes32(0)) revert InvalidPQSignatureDigest();
        if (usedPQNonces[nonce]) revert NonceAlreadyUsed();
        if (validAfter < uint64(block.timestamp) + TIMELOCK_DELAY) revert TimelockTooShort();
        if (deadline <= validAfter) revert InvalidDeadline();

        usedPQNonces[nonce] = true;

        actionId = keccak256(
            abi.encode(
                PQ_ACTION_DOMAIN,
                block.chainid,
                address(this),
                poolId,
                actionType,
                policyHash,
                newPolicyHash,
                amountCap,
                pqSigDigest,
                scheme,
                nonce,
                validAfter,
                deadline
            )
        );
        if (pqActions[actionId].validAfter != 0) revert ActionAlreadyExists();

        pqActions[actionId] = PQAction({
            actionType: actionType,
            oldPolicyHash: policyHash,
            newPolicyHash: newPolicyHash,
            amountCap: amountCap,
            pqSigDigest: pqSigDigest,
            scheme: scheme,
            nonce: nonce,
            validAfter: validAfter,
            deadline: deadline,
            executed: false
        });

        emit PQActionProposed(
            actionId,
            actionType,
            policyHash,
            newPolicyHash,
            amountCap,
            pqSigDigest,
            scheme,
            nonce,
            validAfter,
            deadline
        );
    }
}
