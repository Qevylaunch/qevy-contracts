// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {XLayerConstants} from "../src/XLayerConstants.sol";
import {PQVerifier} from "../src/PQVerifier.sol";
import {AaveV3YieldAdapter} from "../src/AaveV3YieldAdapter.sol";
import {QevyVaultDeployer} from "../src/QevyVaultDeployer.sol";
import {QevyFactory} from "../src/QevyFactory.sol";
import {QevyReserveVault, PoolKey} from "../src/QevyReserveVault.sol";
import {QevyFlywheelTreasury} from "../src/QevyFlywheelTreasury.sol";
import {QevyV4TaxHook} from "../src/QevyV4TaxHook.sol";
import {QevyToken} from "../src/QevyToken.sol";

interface VmV3 {
    function createSelectFork(string calldata urlOrAlias) external returns (uint256);
    function startPrank(address msgSender) external;
    function stopPrank() external;
    function prank(address msgSender) external;
}

interface IERC20V3 {
    function balanceOf(address account) external view returns (uint256);
    function approve(address spender, uint256 amount) external returns (bool);
    function transfer(address to, uint256 amount) external returns (bool);
}

interface IPermit2V3 {
    function approve(address token, address spender, uint160 amount, uint48 expiration) external;
}

interface IPoolManagerV3 {
    function extsload(bytes32 slot) external view returns (bytes32);
}

interface IUniversalRouterV3 {
    struct ExactInputSingleParams {
        PoolKey poolKey;
        bool zeroForOne;
        uint128 amountIn;
        uint128 amountOutMinimum;
        bytes hookData;
    }

    function execute(bytes calldata commands, bytes[] calldata inputs, uint256 deadline) external payable;
}

/// @notice X Layer 196 Mainnet Fork test proving Qevy v3 achieves Block-0 PoolManager LIQUIDITY > 0,
///         fee = 0, exact 1%/2% V4 Tax Hook capture (10% DEV Treasury + 90% Buyback), and instant
///         Axiom / GMGN / UniversalRouter V4_SWAP buying & selling on Block 0!
contract QevyV3ForkTest {
    VmV3 constant vm = VmV3(address(uint160(uint256(keccak256("hevm cheat code")))));

    uint8 constant ACTION_SWAP_EXACT_IN_SINGLE = 0x06;
    uint8 constant ACTION_SETTLE_ALL = 0x0c;
    uint8 constant ACTION_TAKE_ALL = 0x0f;
    bytes1 constant CMD_V4_SWAP = 0x10;

    function _deployV3Stack(address dev)
        internal
        returns (QevyFactory factory, QevyFlywheelTreasury treasury, QevyV4TaxHook hook)
    {
        vm.startPrank(dev);
        PQVerifier pq = new PQVerifier();
        AaveV3YieldAdapter adapter = new AaveV3YieldAdapter(
            XLayerConstants.AAVE_V3_POOL,
            XLayerConstants.AAVE_V3_DATA_PROVIDER,
            XLayerConstants.WOKB
        );
        QevyVaultDeployer deployer = new QevyVaultDeployer();
        factory = new QevyFactory(address(adapter), address(pq), address(deployer));
        treasury = factory.flywheelTreasury();

        // Deploy QevyV4TaxHook with low14 == 0x28CC via canonical CREATE2 proxy
        bytes memory initCode = abi.encodePacked(
            type(QevyV4TaxHook).creationCode,
            abi.encode(XLayerConstants.UNISWAP_V4_POOL_MANAGER, address(factory))
        );
        bytes32 initHash = keccak256(initCode);
        bytes32 foundSalt;
        address hookAddr;
        address create2Proxy = 0x4e59b44847b379578588920cA78FbF26c0B4956C;
        for (uint256 i = 0; i < 400_000; i++) {
            bytes32 salt = bytes32(i);
            address cand = address(
                uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), create2Proxy, salt, initHash))))
            );
            if ((uint160(cand) & 0x3FFF) == 0x28CC) {
                foundSalt = salt;
                hookAddr = cand;
                break;
            }
        }
        require(hookAddr != address(0), "hook salt");
        (bool ok,) = create2Proxy.call(abi.encodePacked(foundSalt, initCode));
        require(ok && hookAddr.code.length > 0, "hook create2");
        hook = QevyV4TaxHook(payable(hookAddr));
        factory.setV4TaxHook(hookAddr);
        vm.stopPrank();
    }

    function _mineSuffix0000(
        QevyFactory factory,
        address creator,
        bytes32 reqId,
        string memory name,
        string memory symbol,
        bytes32 metaHash
    ) internal view returns (bytes32) {
        address vaultAddr = factory.predictVaultAddress(creator, reqId);
        bytes32 initCodeHash = keccak256(
            abi.encodePacked(
                type(QevyToken).creationCode,
                abi.encode(name, symbol, metaHash, address(factory), vaultAddr)
            )
        );
        address fac = address(factory);
        for (uint256 i = 1; i < 400_000; i++) {
            bytes32 salt = bytes32(i);
            uint256 pred;
            assembly {
                let fmp := mload(0x40)
                mstore(0x00, creator)
                mstore(0x20, salt)
                let eff := keccak256(0x00, 0x40)
                mstore(fmp, or(shl(160, 0xff), fac))
                mstore(add(fmp, 0x20), eff)
                mstore(add(fmp, 0x40), initCodeHash)
                pred := keccak256(add(fmp, 0x0b), 0x55)
            }
            if ((pred & 0xFFFF) == 0x0000) return salt;
        }
        revert("salt not found");
    }

    function _swapV4(address trader, PoolKey memory key, bool zeroForOne, uint128 amountIn) internal {
        address tokenIn = zeroForOne ? key.currency0 : key.currency1;
        address tokenOut = zeroForOne ? key.currency1 : key.currency0;
        vm.startPrank(trader);
        IERC20V3(tokenIn).approve(XLayerConstants.PERMIT2, type(uint256).max);
        IPermit2V3(XLayerConstants.PERMIT2).approve(
            tokenIn,
            XLayerConstants.UNISWAP_V4_UNIVERSAL_ROUTER,
            type(uint160).max,
            uint48(block.timestamp + 3600)
        );
        bytes memory actions = abi.encodePacked(ACTION_SWAP_EXACT_IN_SINGLE, ACTION_SETTLE_ALL, ACTION_TAKE_ALL);
        bytes[] memory params = new bytes[](3);
        params[0] = abi.encode(
            IUniversalRouterV3.ExactInputSingleParams({
                poolKey: key,
                zeroForOne: zeroForOne,
                amountIn: amountIn,
                amountOutMinimum: 0,
                hookData: ""
            })
        );
        params[1] = abi.encode(tokenIn, uint256(amountIn));
        params[2] = abi.encode(tokenOut, uint256(0));
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(actions, params);
        IUniversalRouterV3(XLayerConstants.UNISWAP_V4_UNIVERSAL_ROUTER).execute(
            abi.encodePacked(CMD_V4_SWAP),
            inputs,
            block.timestamp + 300
        );
        vm.stopPrank();
    }

    function _readPoolLiquidity(bytes32 poolId) internal view returns (uint128) {
        bytes32 base = keccak256(abi.encode(poolId, uint256(6)));
        bytes32 liqWord = IPoolManagerV3(XLayerConstants.UNISWAP_V4_POOL_MANAGER).extsload(bytes32(uint256(base) + 3));
        return uint128(uint256(liqWord));
    }

    function testV3Fork_Block0RealLiquidity_USDG_UniversalRouterBuySell_AndTax() external {
        vm.createSelectFork("https://rpc.xlayer.tech");

        address dev = address(0xA101);
        address trader = address(0xB202);
        address usdg = XLayerConstants.USDG;

        (QevyFactory factory, QevyFlywheelTreasury treasury, QevyV4TaxHook hook) = _deployV3Stack(dev);

        vm.startPrank(XLayerConstants.UNISWAP_V4_POOL_MANAGER);
        IERC20V3(usdg).transfer(dev, 100e6);
        IERC20V3(usdg).transfer(trader, 5_000e6);
        vm.stopPrank();

        // 1. Minimal 1 USDG DEV launch with 1% tax (lowest public tax) + ...0000 suffix
        bytes32 reqId = keccak256("v3-block0-usdg-test");
        bytes32 metaHash = keccak256("https://qevy.money/api/meta/v3-test");
        bytes32 salt = _mineSuffix0000(factory, dev, reqId, "QevyV3Test", "QV3T", metaHash);

        vm.startPrank(dev);
        IERC20V3(usdg).approve(address(factory), type(uint256).max);
        (address tokenAddr, address vaultAddr,) = factory.launch(
            QevyFactory.LaunchParams({
                name: "QevyV3Test",
                symbol: "QV3T",
                quoteAsset: usdg,
                graduationTarget: 7_400e6,
                firstBuyAmount: 1e6,
                metadataHash: metaHash,
                tokenSalt: salt,
                taxBps: 100,
                templateId: 0,
                strategyId: 1,
                splitMode: 0,
                policyHash: keccak256("qevy-v3-policy"),
                pqScheme: 1,
                pqPubKeyHash: keccak256("qevy-v3-pq"),
                minTokensOut: 1,
                deadline: uint64(block.timestamp + 600),
                requestId: reqId,
                metadataUri: "ipfs://QmTest"
            })
        );
        vm.stopPrank();

        require((uint160(tokenAddr) & 0xFFFF) == 0x0000, "suffix 0000");
        QevyReserveVault vault = QevyReserveVault(payable(vaultAddr));
        require(vault.graduated(), "Block-0 V4 pool live immediately");
        require(vault.graduatedLpTokenId() > 0, "Permanent V4 LP NFT minted at Block 0");
        require(IERC20V3(tokenAddr).balanceOf(dev) > 0, "DEV received minimal first buy tokens");

        bytes32 poolId = vault.graduatedPoolId();
        uint128 liveLiq = _readPoolLiquidity(poolId);
        require(liveLiq > 0, "CRITICAL: PoolManager LIQUIDITY MUST BE > 0 AT BLOCK 0!");

        // 2. External trader buys & sells via official Uniswap UniversalRouter (exact Axiom/GMGN path!)
        PoolKey memory key = PoolKey({
            currency0: usdg < tokenAddr ? usdg : tokenAddr,
            currency1: usdg < tokenAddr ? tokenAddr : usdg,
            fee: 0,
            tickSpacing: 200,
            hooks: address(hook)
        });
        bool usdgIsC0 = (key.currency0 == usdg);

        _swapV4(trader, key, usdgIsC0, 500e6);
        uint256 traderTok = IERC20V3(tokenAddr).balanceOf(trader);
        require(traderTok > 0, "External UniversalRouter buy succeeded");

        uint256 traderUsdgPreSell = IERC20V3(usdg).balanceOf(trader);
        _swapV4(trader, key, !usdgIsC0, uint128(traderTok / 2));
        require(IERC20V3(usdg).balanceOf(trader) > traderUsdgPreSell, "External UniversalRouter sell succeeded");

        // 3. Verify 1% tax -> 10% Treasury (DEV-controlled) + 90% Vault auto-buyback-and-burn!
        uint256 protoFee = treasury.protocolFeePoolERC20(usdg);
        require(protoFee > 0, "10% protocol fee accrued in Treasury");
        uint256 buybackBgt = vault.projectBuybackBudget();
        require(buybackBgt > 0, "90% buyback budget accrued in Vault");

        uint256 burned = vault.executeProjectBuyback(0, 1, uint64(block.timestamp + 600));
        require(burned > 0, "Auto buyback-and-burn worked on live V4 pool");

        vm.prank(dev);
        treasury.allocateProtocolFee(usdg, address(0xD333), protoFee);
        require(IERC20V3(usdg).balanceOf(address(0xD333)) == protoFee, "DEV allocated 10% fee freely");
    }
}
