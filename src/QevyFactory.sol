// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {QevyToken} from "./QevyToken.sol";
import {QevyReserveVault} from "./QevyReserveVault.sol";
import {QevyFlywheelTreasury} from "./QevyFlywheelTreasury.sol";
import {QevyVaultDeployer} from "./QevyVaultDeployer.sol";
import {XLayerConstants} from "./XLayerConstants.sol";
import {SafeTransferLib} from "./SafeTransferLib.sol";

interface IYieldAdapterCheck {
    function isYieldSupported(address quoteAsset) external view returns (bool);
    function factory() external view returns (address);
    function bindFactory(address _factory) external;
}

interface IERC20Decimals {
    function decimals() external view returns (uint8);
}

interface IUniswapV3PoolFactoryCheck {
    function factory() external view returns (address);
}

/// @title QevyFactory
/// @notice Official-Quote-Curated Atomic Token + EIP-1167 Isolated Reserve Vault Launchpad Factory on X Layer (Chain ID 196).
///         - Strictly restricts launch quote assets to X Layer Official Mainstream Chain tokens, Official Stablecoins,
///           and Official Wrapped xStock tokens — each bound to its verified Official Uniswap V3 / V4 pool and
///           calibrated USD-equivalent graduation target.
///         - Enforces fixed `...0000` CREATE2 vanity suffix on every deployed QevyToken.
///         - Enforces unified 1%-10% (100-1000 bps) buy/sell tax across curve & post-graduation Uniswap V4 pool
///           (0 bps allowed strictly for owner genesis launch).
///         - Auto-attaches AaveV3YieldAdapter when supported; graduates exclusively to Official X Layer Uniswap V4.
contract QevyFactory {
    using SafeTransferLib for address;

    uint16 public constant PROTOCOL_RAKE_BPS = XLayerConstants.MAX_PROTOCOL_RAKE_BPS;
    uint16 public constant MAX_PROTOCOL_RAKE_BPS = XLayerConstants.MAX_PROTOCOL_RAKE_BPS;

    uint8 public constant PQ_SCHEME_ML_DSA_65 = 1; // NIST FIPS 204
    uint8 public constant PQ_SCHEME_SLH_DSA = 2;   // NIST FIPS 205

    struct OfficialQuoteConfig {
        bool allowed;
        uint8 category;              // 1 = Mainstream Chain, 2 = Official Stablecoin, 3 = Official Stock Token
        address officialPool;        // Verified official Uniswap V3 / V4 pool address on X Layer
        address poolFactory;         // Must be XLayerConstants.UNISWAP_V3_FACTORY or UNISWAP_V4_POOL_MANAGER
        uint256 defaultGraduationTarget; // Calibrated ~$5k-$6k equivalent target for this quote asset
    }

    struct LaunchParams {
        string name;
        string symbol;
        address quoteAsset;
        uint256 graduationTarget;
        uint256 firstBuyAmount;
        bytes32 metadataHash;
        bytes32 tokenSalt;
        uint16 taxBps;
        uint8 templateId;
        uint8 strategyId;
        uint8 splitMode;
        bytes32 policyHash;
        uint8 pqScheme;
        bytes32 pqPubKeyHash;
        uint256 minTokensOut;
        uint64 deadline;
        bytes32 requestId;
        string metadataUri;
    }

    struct LaunchRecord {
        address token;
        address vault;
        address creator;
        address quoteAsset;
        uint256 graduationTarget;
        uint16 taxBps;
        bool yieldSupported;
        bytes32 metadataHash;
        uint8 templateId;
        uint8 strategyId;
        uint8 splitMode;
        bytes32 policyHash;
        uint8 pqScheme;
        bytes32 pqPubKeyHash;
        uint64 createdAt;
    }

    address public owner;
    QevyFlywheelTreasury public immutable flywheelTreasury;
    QevyVaultDeployer public immutable vaultDeployer;

    bool public launchOpen;
    address public platformToken;
    address public yieldAdapter;
    address public pqVerifier;
    address public v4TaxHook;

    mapping(address => OfficialQuoteConfig) public officialQuotes;
    address[] public officialQuoteList;
    mapping(address => bool) private _inQuoteList;

    LaunchRecord[] public launches;
    mapping(address => bool) public isRegisteredToken;
    mapping(address => bool) public isRegisteredVault;
    mapping(address => address) public vaultOf;
    mapping(address => address) public tokenOf;
    mapping(address => string) public metadataUriOf;
    mapping(address => mapping(bytes32 => bool)) public usedRequestId;

    event OwnershipRenounced(address indexed previousOwner);
    event LaunchOpenUpdated(bool open);
    event PlatformCoinBound(address indexed token, address indexed vault);
    event YieldAdapterUpdated(address indexed adapter);
    event PQVerifierUpdated(address indexed verifier);
    event V4TaxHookUpdated(address indexed hook);
    event OfficialQuoteUpdated(
        address indexed quoteAsset,
        bool allowed,
        uint8 category,
        address officialPool,
        address poolFactory,
        uint256 defaultGraduationTarget
    );
    event TokenMetadataURIBound(address indexed token, string metadataUri);
    event LaunchCreated(
        uint256 indexed poolId,
        address indexed token,
        address indexed vault,
        address creator,
        address quoteAsset,
        uint256 graduationTarget,
        uint16 taxBps,
        bool yieldSupported,
        bytes32 metadataHash,
        uint8 templateId,
        uint8 strategyId,
        uint8 splitMode,
        bytes32 policyHash,
        uint8 pqScheme,
        bytes32 pqPubKeyHash,
        uint256 firstBuyAmount
    );

    error Unauthorized();
    error ZeroAddress();
    error LaunchesClosed();
    error PlatformNotBoundYet();
    error LaunchNotOpenYet();
    error PlatformAlreadyBound();
    error InvalidPlatformCoinIndex();
    error UnknownToken();
    error DeadlineExpired();
    error InvalidRequestId();
    error DuplicateRequestId();
    error InvalidMetadataHash();
    error InvalidPolicyHash();
    error InvalidStrategyId();
    error InvalidSplitMode();
    error InvalidTemplateId();
    error InvalidTaxBps();
    error InvalidVanitySuffix(address token);
    error InvalidV4TaxHook(address hook);
    error InvalidPQScheme();
    error InvalidPQCommitment();
    error NonZeroMinTokensOnSkip();
    error QuoteValueMismatch();
    error UnexpectedNativeValue();
    error InvalidGraduationTarget();
    error QuoteNotAllowlisted(address quoteAsset);
    error InvalidOfficialPool();
    error InvalidQuoteCategory();

    modifier onlyOwner() {
        if (owner == address(0) || msg.sender != owner) revert Unauthorized();
        _;
    }

    constructor(address _yieldAdapter, address _pqVerifier, address _vaultDeployer) {
        if (_vaultDeployer == address(0)) revert ZeroAddress();
        owner = msg.sender;
        yieldAdapter = _yieldAdapter;
        pqVerifier = _pqVerifier;
        vaultDeployer = QevyVaultDeployer(_vaultDeployer);
        vaultDeployer.bindFactory(address(this));
        _bindYieldAdapterFactory(_yieldAdapter);
        flywheelTreasury = new QevyFlywheelTreasury(address(this), msg.sender);
        launchOpen = false;

        _registerDefaultOfficialQuotes();
    }

    /// @notice Permanently renounces factory admin ownership after genesis platform coin binding and opening launches.
    ///         Irreversible: sets `owner = address(0)` so protocol rules, allowlist, adapters, and hooks become immutable.
    function renounceOwnership() external onlyOwner {
        if (platformToken == address(0)) revert PlatformNotBoundYet();
        if (!launchOpen) revert LaunchNotOpenYet();
        address prev = owner;
        owner = address(0);
        emit OwnershipRenounced(prev);
    }

    function setLaunchOpen(bool open) external onlyOwner {
        launchOpen = open;
        emit LaunchOpenUpdated(open);
    }

    function setYieldAdapter(address adapter) external onlyOwner {
        yieldAdapter = adapter;
        _bindYieldAdapterFactory(adapter);
        emit YieldAdapterUpdated(adapter);
    }

    function setPQVerifier(address verifier) external onlyOwner {
        pqVerifier = verifier;
        emit PQVerifierUpdated(verifier);
    }

    function setV4TaxHook(address hook) external onlyOwner {
        if (
            hook != address(0)
                && (uint160(hook) & XLayerConstants.V4_TAX_HOOK_FLAG_MASK) != XLayerConstants.V4_TAX_HOOK_FLAGS
        ) {
            revert InvalidV4TaxHook(hook);
        }
        v4TaxHook = hook;
        emit V4TaxHookUpdated(hook);
    }

    /// @notice Adds or updates an official quote asset in the allowlist with its calibrated graduation target.
    function setOfficialQuote(
        address quoteAsset,
        bool allowed,
        uint8 category,
        address officialPool,
        address poolFactory,
        uint256 defaultGraduationTarget
    ) external onlyOwner {
        if (allowed) {
            if (category < 1 || category > 3) revert InvalidQuoteCategory();
            if (officialPool == address(0)) revert InvalidOfficialPool();
            if (
                poolFactory != XLayerConstants.UNISWAP_V3_FACTORY
                    && poolFactory != XLayerConstants.UNISWAP_V4_POOL_MANAGER
            ) {
                revert InvalidOfficialPool();
            }
            if (block.chainid == XLayerConstants.CHAIN_ID && poolFactory == XLayerConstants.UNISWAP_V3_FACTORY) {
                address actualFactory = IUniswapV3PoolFactoryCheck(officialPool).factory();
                if (actualFactory != XLayerConstants.UNISWAP_V3_FACTORY) revert InvalidOfficialPool();
            }
        }
        _setOfficialQuoteUnchecked(quoteAsset, allowed, category, officialPool, poolFactory, defaultGraduationTarget);
    }

    /// @notice Binds canonical $QEVY platform token (one-time immutable binding by owner).
    function bindPlatformCoin(address token) external onlyOwner {
        if (platformToken != address(0)) revert PlatformAlreadyBound();
        if (!isRegisteredToken[token]) revert UnknownToken();

        platformToken = token;
        address vault = vaultOf[token];
        flywheelTreasury.bindPlatformToken(token, vault);
        emit PlatformCoinBound(token, vault);
    }

    /// @notice Atomically creates a `...0000` CREATE2 QevyToken + EIP-1167 isolated QevyReserveVault clone.
    function launch(LaunchParams calldata p)
        external
        payable
        returns (address tokenAddr, address vaultAddr, uint256 poolId)
    {
        if (!launchOpen && msg.sender != owner) revert LaunchesClosed();
        if (block.timestamp > p.deadline) revert DeadlineExpired();
        if (p.requestId == bytes32(0)) revert InvalidRequestId();
        if (usedRequestId[msg.sender][p.requestId]) revert DuplicateRequestId();
        if (!officialQuotes[p.quoteAsset].allowed) revert QuoteNotAllowlisted(p.quoteAsset);
        if (p.metadataHash == bytes32(0)) revert InvalidMetadataHash();
        if (p.policyHash == bytes32(0)) revert InvalidPolicyHash();
        if (p.strategyId > 2) revert InvalidStrategyId();
        if (p.splitMode > 3) revert InvalidSplitMode();
        if (p.templateId > XLayerConstants.TEMPLATE_PQ_PROOF_OF_HUMAN) revert InvalidTemplateId();
        if (p.pqScheme != PQ_SCHEME_ML_DSA_65 && p.pqScheme != PQ_SCHEME_SLH_DSA) revert InvalidPQScheme();
        if (p.pqPubKeyHash == bytes32(0)) revert InvalidPQCommitment();

        if (p.templateId == XLayerConstants.TEMPLATE_PQ_PROOF_OF_HUMAN) {
            // PQ Proof-of-Human mode: `taxBps` sets the Silicon Tax (3%-8%, default 5%); verified ML-DSA Humans pay 0.5%
            if (p.taxBps < XLayerConstants.PQ_SILICON_MIN_TAX_BPS || p.taxBps > XLayerConstants.PQ_SILICON_MAX_TAX_BPS) {
                revert InvalidTaxBps();
            }
        } else if (p.templateId >= XLayerConstants.TEMPLATE_TIDE_BUYBACK) {
            // Optional TideHook mode: `taxBps` configures the max temporary anti-dump exit tax (3%-8%)
            if (p.taxBps < XLayerConstants.TIDE_MIN_EXIT_TAX_BPS || p.taxBps > XLayerConstants.TIDE_MAX_EXIT_TAX_BPS) {
                revert InvalidTaxBps();
            }
        } else if (p.taxBps < XLayerConstants.MIN_PUBLIC_TAX_BPS || p.taxBps > XLayerConstants.MAX_TAX_BPS) {
            revert InvalidTaxBps();
        }

        uint256 effectiveFirstBuy;
        if (p.quoteAsset == address(0)) {
            if (p.firstBuyAmount != 0 && p.firstBuyAmount != msg.value) revert QuoteValueMismatch();
            effectiveFirstBuy = msg.value;
        } else {
            if (msg.value != 0) revert UnexpectedNativeValue();
            effectiveFirstBuy = p.firstBuyAmount;
        }
        if (effectiveFirstBuy == 0 && p.minTokensOut != 0) revert NonZeroMinTokensOnSkip();

        uint256 resolvedTarget = _resolveGraduationTarget(p.quoteAsset, p.graduationTarget);
        if (resolvedTarget < 3) revert InvalidGraduationTarget();
        if (msg.sender != owner && p.graduationTarget > 0) {
            uint256 defTarget = officialQuotes[p.quoteAsset].defaultGraduationTarget;
            if (defTarget > 0 && (resolvedTarget < defTarget / 2 || resolvedTarget > defTarget * 10)) {
                revert InvalidGraduationTarget();
            }
        }

        bool yieldSupported = _checkYieldSupported(p.quoteAsset);
        address resolvedAdapter = yieldSupported ? yieldAdapter : address(0);

        usedRequestId[msg.sender][p.requestId] = true;
        poolId = launches.length;

        bytes32 vaultSalt = keccak256(abi.encode(msg.sender, p.requestId));
        vaultAddr = vaultDeployer.deployVault(
            vaultSalt,
            QevyReserveVault.InitParams({
                poolId: poolId,
                factory: address(this),
                creator: msg.sender,
                flywheelTreasury: address(flywheelTreasury),
                strategyAdapter: resolvedAdapter,
                pqVerifier: pqVerifier,
                v4TaxHook: v4TaxHook,
                quoteAsset: p.quoteAsset,
                graduationTarget: resolvedTarget,
                taxBps: p.taxBps,
                usesYieldAdapter: yieldSupported,
                templateId: p.templateId,
                strategyId: p.strategyId,
                splitMode: p.splitMode,
                policyHash: p.policyHash,
                pqScheme: p.pqScheme,
                pqPubKeyHash: p.pqPubKeyHash
            })
        );

        bytes32 effectiveSalt = keccak256(abi.encode(msg.sender, p.tokenSalt));
        tokenAddr = address(new QevyToken{salt: effectiveSalt}(p.name, p.symbol, p.metadataHash, address(this), vaultAddr));
        if (uint16(uint160(tokenAddr)) != XLayerConstants.VANITY_SUFFIX_0000) {
            revert InvalidVanitySuffix(tokenAddr);
        }
        if (bytes(p.metadataUri).length > 0) {
            QevyToken(tokenAddr).setMetadataURI(p.metadataUri);
            metadataUriOf[tokenAddr] = p.metadataUri;
            emit TokenMetadataURIBound(tokenAddr, p.metadataUri);
        }

        isRegisteredToken[tokenAddr] = true;
        isRegisteredVault[vaultAddr] = true;
        vaultOf[tokenAddr] = vaultAddr;
        tokenOf[vaultAddr] = tokenAddr;

        QevyReserveVault(payable(vaultAddr)).bindToken(tokenAddr);

        launches.push(
            LaunchRecord({
                token: tokenAddr,
                vault: vaultAddr,
                creator: msg.sender,
                quoteAsset: p.quoteAsset,
                graduationTarget: resolvedTarget,
                taxBps: p.taxBps,
                yieldSupported: yieldSupported,
                metadataHash: p.metadataHash,
                templateId: p.templateId,
                strategyId: p.strategyId,
                splitMode: p.splitMode,
                policyHash: p.policyHash,
                pqScheme: p.pqScheme,
                pqPubKeyHash: p.pqPubKeyHash,
                createdAt: uint64(block.timestamp)
            })
        );

        if (effectiveFirstBuy > 0) {
            if (p.quoteAsset == address(0)) {
                QevyReserveVault(payable(vaultAddr)).buyFor{value: effectiveFirstBuy}(
                    msg.sender, effectiveFirstBuy, p.minTokensOut, p.deadline
                );
            } else {
                p.quoteAsset.safeTransferFrom(msg.sender, address(this), effectiveFirstBuy);
                p.quoteAsset.safeApprove(vaultAddr, effectiveFirstBuy);
                QevyReserveVault(payable(vaultAddr)).buyFor(msg.sender, effectiveFirstBuy, p.minTokensOut, p.deadline);
            }
        }

        emit LaunchCreated(
            poolId,
            tokenAddr,
            vaultAddr,
            msg.sender,
            p.quoteAsset,
            resolvedTarget,
            p.taxBps,
            yieldSupported,
            p.metadataHash,
            p.templateId,
            p.strategyId,
            p.splitMode,
            p.policyHash,
            p.pqScheme,
            p.pqPubKeyHash,
            effectiveFirstBuy
        );
    }

    /// @notice Deterministically predicts the EIP-1167 vault address for `(creator, requestId)`.
    ///         Independent of `launches.length`, eliminating same-block concurrency collisions.
    function predictVaultAddress(address creator, bytes32 requestId) external view returns (address) {
        return vaultDeployer.predictVaultAddress(keccak256(abi.encode(creator, requestId)));
    }

    /// @notice Deterministically predicts the CREATE2 `QevyToken` address for off-chain `...0000` salt mining.
    ///         Independent of `launches.length` so concurrent same-block launches never collide.
    function predictTokenAddress(
        address creator,
        bytes32 requestId,
        bytes32 tokenSalt,
        string calldata name,
        string calldata symbol,
        bytes32 metadataHash
    ) external view returns (address) {
        address vaultAddr = vaultDeployer.predictVaultAddress(keccak256(abi.encode(creator, requestId)));
        bytes32 effectiveSalt = keccak256(abi.encode(creator, tokenSalt));
        bytes32 initCodeHash = keccak256(
            abi.encodePacked(
                type(QevyToken).creationCode,
                abi.encode(name, symbol, metadataHash, address(this), vaultAddr)
            )
        );
        return address(
            uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), address(this), effectiveSalt, initCodeHash))))
        );
    }

    function isOfficialQuote(address quoteAsset) external view returns (bool) {
        return officialQuotes[quoteAsset].allowed;
    }

    function officialQuoteCount() external view returns (uint256) {
        return officialQuoteList.length;
    }

    function coinCount() external view returns (uint256) {
        return launches.length;
    }

    function totalVaults() external view returns (uint256) {
        return launches.length;
    }

    function protocolRakeBps() external pure returns (uint16) {
        return PROTOCOL_RAKE_BPS;
    }

    function getLaunch(uint256 poolId) external view returns (LaunchRecord memory) {
        return launches[poolId];
    }

    function _registerDefaultOfficialQuotes() internal {
        address v3f = XLayerConstants.UNISWAP_V3_FACTORY;
        uint8 chainCat = XLayerConstants.QUOTE_CATEGORY_MAINSTREAM;
        uint8 stableCat = XLayerConstants.QUOTE_CATEGORY_STABLECOIN;
        uint8 stockCat = XLayerConstants.QUOTE_CATEGORY_OFFICIAL_STOCK;

        // 1. Official Mainstream Public Chain & Stablecoins (8 entries, calibrated ~$5k-$6k equivalent)
        _setOfficialQuoteUnchecked(
            address(0), true, chainCat, XLayerConstants.POOL_WOKB_OFFICIAL, v3f, XLayerConstants.DEFAULT_OKB_GRADUATION_TARGET
        );
        _setOfficialQuoteUnchecked(
            XLayerConstants.WOKB, true, chainCat, XLayerConstants.POOL_WOKB_OFFICIAL, v3f, XLayerConstants.DEFAULT_OKB_GRADUATION_TARGET
        );
        _setOfficialQuoteUnchecked(
            XLayerConstants.XBTC, true, chainCat, XLayerConstants.POOL_XBTC_USDG_OFFICIAL, v3f, XLayerConstants.DEFAULT_XBTC_GRADUATION_TARGET
        );
        _setOfficialQuoteUnchecked(
            XLayerConstants.XETH, true, chainCat, XLayerConstants.POOL_XETH_USDG_OFFICIAL, v3f, XLayerConstants.DEFAULT_XETH_GRADUATION_TARGET
        );
        _setOfficialQuoteUnchecked(
            XLayerConstants.XSOL, true, chainCat, XLayerConstants.POOL_XSOL_USDG_OFFICIAL, v3f, XLayerConstants.DEFAULT_XSOL_GRADUATION_TARGET
        );
        _setOfficialQuoteUnchecked(
            XLayerConstants.USDG, true, stableCat, XLayerConstants.POOL_USDG_USDC_OFFICIAL, v3f, XLayerConstants.DEFAULT_STABLE_GRADUATION_TARGET
        );
        _setOfficialQuoteUnchecked(
            XLayerConstants.USDC, true, stableCat, XLayerConstants.POOL_USDG_USDC_OFFICIAL, v3f, XLayerConstants.DEFAULT_STABLE_GRADUATION_TARGET
        );
        _setOfficialQuoteUnchecked(
            XLayerConstants.USDT0, true, stableCat, XLayerConstants.POOL_USDG_USDT0_OFFICIAL, v3f, XLayerConstants.DEFAULT_STABLE_GRADUATION_TARGET
        );

        // 2. Official X Layer Stock Tokens (14 verified Wrapped xStocks, calibrated ~$5k-$6k equivalent)
        _setOfficialQuoteUnchecked(
            XLayerConstants.WSPYX, true, stockCat, XLayerConstants.POOL_WSPYX_OFFICIAL, v3f, XLayerConstants.DEFAULT_WSPYX_GRADUATION_TARGET
        );
        _setOfficialQuoteUnchecked(
            XLayerConstants.WQQQX, true, stockCat, XLayerConstants.POOL_WQQQX_OFFICIAL, v3f, XLayerConstants.DEFAULT_WQQQX_GRADUATION_TARGET
        );
        _setOfficialQuoteUnchecked(
            XLayerConstants.WTSLAX, true, stockCat, XLayerConstants.POOL_WTSLAX_OFFICIAL, v3f, XLayerConstants.DEFAULT_WTSLAX_GRADUATION_TARGET
        );
        _setOfficialQuoteUnchecked(
            XLayerConstants.WSPCXX, true, stockCat, XLayerConstants.POOL_WSPCXX_OFFICIAL, v3f, XLayerConstants.DEFAULT_WSPCXX_GRADUATION_TARGET
        );
        _setOfficialQuoteUnchecked(
            XLayerConstants.WNVDAX, true, stockCat, XLayerConstants.POOL_WNVDAX_OFFICIAL, v3f, XLayerConstants.DEFAULT_WNVDAX_GRADUATION_TARGET
        );
        _setOfficialQuoteUnchecked(
            XLayerConstants.WCRCLX, true, stockCat, XLayerConstants.POOL_WCRCLX_OFFICIAL, v3f, XLayerConstants.DEFAULT_WCRCLX_GRADUATION_TARGET
        );
        _setOfficialQuoteUnchecked(
            XLayerConstants.WGOOGLX, true, stockCat, XLayerConstants.POOL_WGOOGLX_OFFICIAL, v3f, XLayerConstants.DEFAULT_WGOOGLX_GRADUATION_TARGET
        );
        _setOfficialQuoteUnchecked(
            XLayerConstants.WMSFTX, true, stockCat, XLayerConstants.POOL_WMSFTX_OFFICIAL, v3f, XLayerConstants.DEFAULT_WMSFTX_GRADUATION_TARGET
        );
        _setOfficialQuoteUnchecked(
            XLayerConstants.WMSTRX, true, stockCat, XLayerConstants.POOL_WMSTRX_OFFICIAL, v3f, XLayerConstants.DEFAULT_WMSTRX_GRADUATION_TARGET
        );
        _setOfficialQuoteUnchecked(
            XLayerConstants.WMETAX, true, stockCat, XLayerConstants.POOL_WMETAX_OFFICIAL, v3f, XLayerConstants.DEFAULT_WMETAX_GRADUATION_TARGET
        );
        _setOfficialQuoteUnchecked(
            XLayerConstants.WTCENTX, true, stockCat, XLayerConstants.POOL_WTCENTX_OFFICIAL, v3f, XLayerConstants.DEFAULT_WTCENTX_GRADUATION_TARGET
        );
        _setOfficialQuoteUnchecked(
            XLayerConstants.WBRKBX, true, stockCat, XLayerConstants.POOL_WBRKBX_OFFICIAL, v3f, XLayerConstants.DEFAULT_WBRKBX_GRADUATION_TARGET
        );
        _setOfficialQuoteUnchecked(
            XLayerConstants.WANTX, true, stockCat, XLayerConstants.POOL_WANTX_OFFICIAL, v3f, XLayerConstants.DEFAULT_WANTX_GRADUATION_TARGET
        );
        _setOfficialQuoteUnchecked(
            XLayerConstants.WBABAX, true, stockCat, XLayerConstants.POOL_WBABAX_OFFICIAL, v3f, XLayerConstants.DEFAULT_WBABAX_GRADUATION_TARGET
        );
    }

    function _setOfficialQuoteUnchecked(
        address quoteAsset,
        bool allowed,
        uint8 category,
        address officialPool,
        address poolFactory,
        uint256 defaultGraduationTarget
    ) internal {
        officialQuotes[quoteAsset] = OfficialQuoteConfig({
            allowed: allowed,
            category: category,
            officialPool: officialPool,
            poolFactory: poolFactory,
            defaultGraduationTarget: defaultGraduationTarget
        });
        if (!_inQuoteList[quoteAsset]) {
            _inQuoteList[quoteAsset] = true;
            officialQuoteList.push(quoteAsset);
        }
        emit OfficialQuoteUpdated(quoteAsset, allowed, category, officialPool, poolFactory, defaultGraduationTarget);
    }

    function _bindYieldAdapterFactory(address adapter) internal {
        if (adapter == address(0)) return;
        try IYieldAdapterCheck(adapter).factory() returns (address bound) {
            if (bound == address(0)) {
                IYieldAdapterCheck(adapter).bindFactory(address(this));
            }
        } catch {}
    }

    function _checkYieldSupported(address quoteAsset) internal view returns (bool) {
        if (yieldAdapter == address(0)) return false;
        try IYieldAdapterCheck(yieldAdapter).isYieldSupported(quoteAsset) returns (bool supported) {
            return supported;
        } catch {
            return false;
        }
    }

    function _resolveGraduationTarget(address quoteAsset, uint256 requestedTarget) internal view returns (uint256) {
        if (requestedTarget > 0) return requestedTarget;
        uint256 configured = officialQuotes[quoteAsset].defaultGraduationTarget;
        if (configured > 0) return configured;
        if (quoteAsset == address(0)) return XLayerConstants.DEFAULT_OKB_GRADUATION_TARGET;
        if (officialQuotes[quoteAsset].category == XLayerConstants.QUOTE_CATEGORY_OFFICIAL_STOCK) {
            return XLayerConstants.DEFAULT_STOCK_GRADUATION_TARGET;
        }
        uint8 dec = 18;
        try IERC20Decimals(quoteAsset).decimals() returns (uint8 d) {
            if (d <= 36) dec = d;
        } catch {}
        return 1_000 * (10 ** uint256(dec));
    }
}
