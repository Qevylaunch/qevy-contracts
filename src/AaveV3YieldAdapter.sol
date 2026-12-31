// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {XLayerConstants} from "./XLayerConstants.sol";
import {SafeTransferLib} from "./SafeTransferLib.sol";
import {V4MathLib} from "./V4MathLib.sol";

interface IQevyFactoryVaultAuth {
    function isRegisteredVault(address vault) external view returns (bool);
}

interface IAaveV3Pool {
    function supply(address asset, uint256 amount, address onBehalfOf, uint16 referralCode) external;
    function withdraw(address asset, uint256 amount, address to) external returns (uint256);
}

interface IAaveProtocolDataProvider {
    function getReserveTokensAddresses(address asset)
        external
        view
        returns (address aTokenAddress, address stableDebtTokenAddress, address variableDebtTokenAddress);

    function getReserveConfigurationData(address asset)
        external
        view
        returns (
            uint256 decimals,
            uint256 ltv,
            uint256 liquidationThreshold,
            uint256 liquidationBonus,
            uint256 reserveFactor,
            bool usageAsCollateralEnabled,
            bool borrowingEnabled,
            bool stableBorrowRateEnabled,
            bool isActive,
            bool isFrozen
        );
}

interface IWOKB {
    function deposit() external payable;
    function withdraw(uint256 wad) external;
}

interface IERC20Balance {
    function balanceOf(address account) external view returns (uint256);
}

/// @title AaveV3YieldAdapter
/// @notice Non-custodial, per-vault share-isolated Aave V3 yield adapter on X Layer Mainnet (Chain ID 196).
///         Supports native OKB (auto-wrapped via WOKB) and any active, unfrozen Aave V3 ERC-20 reserve
///         (USDG, USDC, USDT0, xBTC, xETH, xSOL, etc.).
///         Strictly isolates principal and yield across vaults using proportional aToken shares.
contract AaveV3YieldAdapter {
    using SafeTransferLib for address;

    uint256 private constant VIRTUAL_SHARES = 1e6;

    address public immutable aavePool;
    address public immutable dataProvider;
    address public immutable wokb;
    address public factory;

    uint256 private _locked = 1;

    // vault => underlying => proportional aToken share units
    mapping(address => mapping(address => uint256)) public vaultShares;
    // underlying => total proportional share units
    mapping(address => uint256) public totalShares;
    // vault => underlying => tracked principal deposited
    mapping(address => mapping(address => uint256)) public vaultPrincipal;

    event Supplied(address indexed vault, address indexed quoteAsset, address indexed underlying, uint256 amount, uint256 shares);
    event PrincipalWithdrawn(
        address indexed vault,
        address indexed quoteAsset,
        uint256 requestedAmount,
        uint256 returnedPrincipal,
        uint256 realizedLoss
    );
    event YieldHarvested(address indexed vault, address indexed quoteAsset, uint256 yieldAmount);
    event AllWithdrawn(
        address indexed vault,
        address indexed quoteAsset,
        uint256 returnedPrincipal,
        uint256 realizedYield,
        uint256 realizedLoss
    );

    error ZeroAddress();
    error ZeroAmount();
    error UnsupportedAsset();
    error ValueMismatch();
    error Reentrancy();
    error Unauthorized();
    error FactoryAlreadyBound();

    modifier nonReentrant() {
        if (_locked != 1) revert Reentrancy();
        _locked = 2;
        _;
        _locked = 1;
    }

    modifier onlyRegisteredVault() {
        if (factory != address(0) && !IQevyFactoryVaultAuth(factory).isRegisteredVault(msg.sender)) {
            revert Unauthorized();
        }
        _;
    }

    constructor(address _aavePool, address _dataProvider, address _wokb) {
        aavePool = _aavePool == address(0) ? XLayerConstants.AAVE_V3_POOL : _aavePool;
        dataProvider = _dataProvider == address(0) ? XLayerConstants.AAVE_V3_DATA_PROVIDER : _dataProvider;
        wokb = _wokb == address(0) ? XLayerConstants.WOKB : _wokb;
        if (aavePool == address(0) || dataProvider == address(0) || wokb == address(0)) revert ZeroAddress();
    }

    /// @notice One-time factory binding so only legitimate factory-registered QevyReserveVault clones can
    ///         deposit/withdraw/harvest, preventing external ERC-4626 first-depositor inflation attacks.
    function bindFactory(address _factory) external {
        if (factory != address(0)) revert FactoryAlreadyBound();
        if (_factory == address(0)) revert ZeroAddress();
        factory = _factory;
    }

    receive() external payable {}

    /// @notice Resolves native OKB (`address(0)`) to WOKB; passes ERC-20 addresses through unchanged.
    function resolveUnderlying(address quoteAsset) public view returns (address) {
        return quoteAsset == address(0) ? wokb : quoteAsset;
    }

    /// @notice Queries live Aave V3 DataProvider to determine whether `quoteAsset` is an active, unfrozen reserve.
    function isYieldSupported(address quoteAsset) public view returns (bool) {
        address underlying = resolveUnderlying(quoteAsset);
        if (underlying == address(0)) return false;
        try IAaveProtocolDataProvider(dataProvider).getReserveTokensAddresses(underlying) returns (
            address aToken,
            address,
            address
        ) {
            if (aToken == address(0)) return false;
            try IAaveProtocolDataProvider(dataProvider).getReserveConfigurationData(underlying) returns (
                uint256,
                uint256,
                uint256,
                uint256,
                uint256,
                bool,
                bool,
                bool,
                bool isActive,
                bool isFrozen
            ) {
                return isActive && !isFrozen;
            } catch {
                return true;
            }
        } catch {
            return false;
        }
    }

    /// @notice Returns the aToken address for `quoteAsset` (or address(0) if unsupported).
    function getAToken(address quoteAsset) public view returns (address aToken) {
        address underlying = resolveUnderlying(quoteAsset);
        try IAaveProtocolDataProvider(dataProvider).getReserveTokensAddresses(underlying) returns (
            address a,
            address,
            address
        ) {
            return a;
        } catch {
            return address(0);
        }
    }

    /// @notice Returns the total live Aave V3 value (principal + accrued interest) attributable to `vault`.
    function vaultTotalValue(address vault, address quoteAsset) public view returns (uint256) {
        address underlying = resolveUnderlying(quoteAsset);
        uint256 shares = vaultShares[vault][underlying];
        uint256 supplyShares = totalShares[underlying];
        if (shares == 0 || supplyShares == 0) return 0;

        address aToken = getAToken(quoteAsset);
        if (aToken == address(0)) return 0;

        uint256 totalAssets = IERC20Balance(aToken).balanceOf(address(this));
        return shares == supplyShares ? totalAssets : V4MathLib.mulDiv(shares, totalAssets, supplyShares);
    }

    /// @notice Returns unrealized Aave V3 interest currently accrued for `vault` above its deposited principal.
    function accruedYield(address vault, address quoteAsset) external view returns (uint256) {
        address underlying = resolveUnderlying(quoteAsset);
        uint256 totalVal = vaultTotalValue(vault, quoteAsset);
        uint256 principal = vaultPrincipal[vault][underlying];
        return totalVal > principal ? totalVal - principal : 0;
    }

    /// @notice Supplies `amount` of `quoteAsset` into X Layer Aave V3 on behalf of `msg.sender` vault.
    function deposit(address quoteAsset, uint256 amount)
        external
        payable
        onlyRegisteredVault
        nonReentrant
        returns (uint256 shares)
    {
        if (amount == 0) revert ZeroAmount();
        if (!isYieldSupported(quoteAsset)) revert UnsupportedAsset();

        address underlying = resolveUnderlying(quoteAsset);
        address aToken = getAToken(quoteAsset);
        if (aToken == address(0)) revert UnsupportedAsset();

        if (quoteAsset == address(0)) {
            if (msg.value != amount) revert ValueMismatch();
            IWOKB(wokb).deposit{value: amount}();
        } else {
            if (msg.value != 0) revert ValueMismatch();
            quoteAsset.safeTransferFrom(msg.sender, address(this), amount);
        }

        uint256 totalAssetsBefore = IERC20Balance(aToken).balanceOf(address(this));
        uint256 supplySharesBefore = totalShares[underlying];

        if (supplySharesBefore == 0 || totalAssetsBefore == 0) {
            // Virtual shares multiplier neutralizes aToken donation inflation attacks even on first deposit.
            shares = amount * VIRTUAL_SHARES;
        } else {
            shares = V4MathLib.mulDiv(amount, supplySharesBefore, totalAssetsBefore);
            if (shares == 0) revert ZeroAmount();
        }

        underlying.safeApprove(aavePool, amount);
        IAaveV3Pool(aavePool).supply(underlying, amount, address(this), 0);

        vaultShares[msg.sender][underlying] += shares;
        totalShares[underlying] = supplySharesBefore + shares;
        vaultPrincipal[msg.sender][underlying] += amount;

        emit Supplied(msg.sender, quoteAsset, underlying, amount, shares);
    }

    /// @notice Withdraws up to `requestedAmount` of principal back to `msg.sender` vault (preserving accrued yield shares).
    function withdrawPrincipal(address quoteAsset, uint256 requestedAmount)
        external
        onlyRegisteredVault
        nonReentrant
        returns (uint256 returnedPrincipal, uint256 realizedLoss)
    {
        if (requestedAmount == 0) return (0, 0);

        address underlying = resolveUnderlying(quoteAsset);
        uint256 vShares = vaultShares[msg.sender][underlying];
        uint256 supplyShares = totalShares[underlying];
        uint256 principal = vaultPrincipal[msg.sender][underlying];
        if (vShares == 0 || supplyShares == 0 || principal == 0) return (0, 0);

        address aToken = getAToken(quoteAsset);
        if (aToken == address(0)) revert UnsupportedAsset();

        uint256 totalAssets = IERC20Balance(aToken).balanceOf(address(this));
        uint256 vValue = vShares == supplyShares ? totalAssets : V4MathLib.mulDiv(vShares, totalAssets, supplyShares);
        uint256 target = requestedAmount > principal ? principal : requestedAmount;

        uint256 sharesToBurn;
        uint256 withdrawTarget;

        if (vValue >= target) {
            // Normal case: enough value to return full requested principal without touching accrued yield.
            sharesToBurn = V4MathLib.mulDiv(target, supplyShares, totalAssets);
            if (V4MathLib.mulDiv(sharesToBurn, totalAssets, supplyShares) < target) {
                sharesToBurn += 1;
            }
            if (sharesToBurn > vShares) sharesToBurn = vShares;
            withdrawTarget = target;
        } else {
            // Deficit case: return proportional share of available value and report realized loss.
            if (target == principal) {
                sharesToBurn = vShares;
                withdrawTarget = vValue;
            } else {
                sharesToBurn = V4MathLib.mulDiv(vShares, target, principal);
                withdrawTarget = V4MathLib.mulDiv(sharesToBurn, totalAssets, supplyShares);
            }
        }

        vaultShares[msg.sender][underlying] = vShares - sharesToBurn;
        totalShares[underlying] = supplyShares - sharesToBurn;
        vaultPrincipal[msg.sender][underlying] = principal - target;

        uint256 received;
        if (withdrawTarget > 0) {
            uint256 withdrawArg = (totalShares[underlying] == 0 && sharesToBurn == vShares && vValue <= target)
                ? type(uint256).max
                : (withdrawTarget > totalAssets ? totalAssets : withdrawTarget);
            received = IAaveV3Pool(aavePool).withdraw(underlying, withdrawArg, address(this));
            _deliver(quoteAsset, msg.sender, received);
        }

        if (received >= target) {
            returnedPrincipal = target;
            realizedLoss = 0;
        } else {
            returnedPrincipal = received;
            realizedLoss = target - received;
        }

        emit PrincipalWithdrawn(msg.sender, quoteAsset, requestedAmount, returnedPrincipal, realizedLoss);
    }

    /// @notice Harvests ONLY realized Aave V3 interest above `msg.sender` vault's principal; principal remains deposited.
    function harvestYield(address quoteAsset) external onlyRegisteredVault nonReentrant returns (uint256 yieldAmount) {
        address underlying = resolveUnderlying(quoteAsset);
        uint256 vShares = vaultShares[msg.sender][underlying];
        uint256 supplyShares = totalShares[underlying];
        uint256 principal = vaultPrincipal[msg.sender][underlying];
        if (vShares == 0 || supplyShares == 0) return 0;

        address aToken = getAToken(quoteAsset);
        if (aToken == address(0)) revert UnsupportedAsset();

        uint256 totalAssets = IERC20Balance(aToken).balanceOf(address(this));
        uint256 vValue = vShares == supplyShares ? totalAssets : V4MathLib.mulDiv(vShares, totalAssets, supplyShares);
        if (vValue <= principal) return 0;

        uint256 grossYield = vValue - principal;
        uint256 sharesToBurn = V4MathLib.mulDiv(grossYield, supplyShares, totalAssets);
        if (sharesToBurn == 0) return 0;
        if (sharesToBurn >= vShares) {
            sharesToBurn = principal > 0 ? vShares - 1 : vShares;
        }

        vaultShares[msg.sender][underlying] = vShares - sharesToBurn;
        totalShares[underlying] = supplyShares - sharesToBurn;

        uint256 withdrawReq = grossYield > totalAssets ? totalAssets : grossYield;
        yieldAmount = IAaveV3Pool(aavePool).withdraw(underlying, withdrawReq, address(this));
        _deliver(quoteAsset, msg.sender, yieldAmount);

        emit YieldHarvested(msg.sender, quoteAsset, yieldAmount);
    }

    /// @notice Atomically withdraws 100% of `msg.sender` vault's Aave V3 position, cleanly separating
    ///         returned principal from realized interest (used by graduation and full unwinds).
    function withdrawAll(address quoteAsset)
        external
        onlyRegisteredVault
        nonReentrant
        returns (uint256 returnedPrincipal, uint256 realizedYield, uint256 realizedLoss)
    {
        address underlying = resolveUnderlying(quoteAsset);
        uint256 vShares = vaultShares[msg.sender][underlying];
        uint256 supplyShares = totalShares[underlying];
        uint256 principal = vaultPrincipal[msg.sender][underlying];
        if (vShares == 0 || supplyShares == 0) return (0, 0, principal);

        address aToken = getAToken(quoteAsset);
        if (aToken == address(0)) revert UnsupportedAsset();

        uint256 totalAssets = IERC20Balance(aToken).balanceOf(address(this));
        uint256 entitlement = vShares == supplyShares ? totalAssets : V4MathLib.mulDiv(vShares, totalAssets, supplyShares);

        vaultShares[msg.sender][underlying] = 0;
        totalShares[underlying] = supplyShares - vShares;
        vaultPrincipal[msg.sender][underlying] = 0;

        uint256 received;
        if (entitlement > 0 || totalShares[underlying] == 0) {
            uint256 withdrawArg = totalShares[underlying] == 0 ? type(uint256).max : entitlement;
            received = IAaveV3Pool(aavePool).withdraw(underlying, withdrawArg, address(this));
            _deliver(quoteAsset, msg.sender, received);
        }

        if (received >= principal) {
            returnedPrincipal = principal;
            realizedYield = received - principal;
            realizedLoss = 0;
        } else {
            returnedPrincipal = received;
            realizedYield = 0;
            realizedLoss = principal - received;
        }

        emit AllWithdrawn(msg.sender, quoteAsset, returnedPrincipal, realizedYield, realizedLoss);
    }

    function _deliver(address quoteAsset, address recipient, uint256 amount) internal {
        if (amount == 0) return;
        if (quoteAsset == address(0)) {
            IWOKB(wokb).withdraw(amount);
            recipient.safeTransferNative(amount);
        } else {
            quoteAsset.safeTransfer(recipient, amount);
        }
    }
}
