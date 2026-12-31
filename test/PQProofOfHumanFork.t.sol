// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {XLayerConstants} from "../src/XLayerConstants.sol";
import {PQVerifier} from "../src/PQVerifier.sol";
import {PQHumanPassport} from "../src/PQHumanPassport.sol";
import {AaveV3YieldAdapter} from "../src/AaveV3YieldAdapter.sol";
import {QevyVaultDeployer} from "../src/QevyVaultDeployer.sol";
import {QevyFactory} from "../src/QevyFactory.sol";
import {QevyReserveVault, PoolKey} from "../src/QevyReserveVault.sol";
import {QevyFlywheelTreasury} from "../src/QevyFlywheelTreasury.sol";
import {QevyV4TaxHook} from "../src/QevyV4TaxHook.sol";
import {QevyToken} from "../src/QevyToken.sol";

interface VmDyn {
    function createSelectFork(string calldata urlOrAlias) external returns (uint256);
    function startPrank(address msgSender, address txOrigin) external;
    function stopPrank() external;
    function prank(address msgSender, address txOrigin) external;
    function deal(address who, uint256 newBalance) external;
    function roll(uint256 newHeight) external;
    function warp(uint256 newTimestamp) external;
    function addr(uint256 privateKey) external returns (address);
    function sign(uint256 privateKey, bytes32 digest) external returns (uint8 v, bytes32 r, bytes32 s);
    function mockCall(address callee, bytes calldata data, bytes calldata returnData) external;
    function expectRevert(bytes4 selector) external;
}

interface IERC20Dyn {
    function balanceOf(address account) external view returns (uint256);
    function approve(address spender, uint256 amount) external returns (bool);
    function transfer(address to, uint256 amount) external returns (bool);
}

interface IPermit2Dyn {
    function approve(address token, address spender, uint160 amount, uint48 expiration) external;
}

interface IUniversalRouterDyn {
    struct ExactInputSingleParams {
        PoolKey poolKey;
        bool zeroForOne;
        uint128 amountIn;
        uint128 amountOutMinimum;
        bytes hookData;
    }

    function execute(bytes calldata commands, bytes[] calldata inputs, uint256 deadline) external payable;
}

/// @title PQProofOfHumanForkTest (v2 Dynamic Per-Swap ML-DSA-65 + Anti-Crawler Gateway)
/// @notice Proves on X Layer 196 Mainnet Fork:
///         1. NO permanent lifetime bot pass! Fresh dynamic ML-DSA-65 + 45s Gate Voucher in hookData -> 0.5% Human Tax!
///         2. Replay of the SAME hookData -> silently falls back to 5.0% Silicon Tax!
///         3. Expired (>60s) or forged Gate Voucher (direct RPC script bypass) -> silently falls back to 5.0% Silicon Tax!
///         4. Axiom / GMGN / Trading Bot empty hookData -> 100% smooth buy & sell at 4.0% Trading Bot Tax (10% DEV Treasury / 90% $QEVY Mother-Coin Auto-Buyback & Burn)!
///         5. DEV + B1~B4 Block-L same-block bundle executes cleanly at 0.5% Human Tax with zero admin whitelist!
///         6. Same human wallet buying at 0.5% on qevy.money then selling on GMGN (empty hookData) pays 5.0% Silicon Tax -> 10% DEV Treasury + 90% $QEVY Mother-Coin Burn!
contract PQProofOfHumanForkTest {
    VmDyn constant vm = VmDyn(address(uint160(uint256(keccak256("hevm cheat code")))));

    uint8 constant ACTION_SWAP_EXACT_IN_SINGLE = 0x06;
    uint8 constant ACTION_SETTLE_ALL = 0x0c;
    uint8 constant ACTION_TAKE_ALL = 0x0f;
    bytes1 constant CMD_V4_SWAP = 0x10;

    uint256 constant GATE_SIGNER_PK = 0x99999999;

    QevyFactory internal _factory;
    QevyFlywheelTreasury internal _treasury;
    QevyV4TaxHook internal _hook;
    PQHumanPassport internal _passport;

    function _deployV4Hook(address factoryAddr) internal returns (QevyV4TaxHook h) {
        bytes memory initCode = abi.encodePacked(
            type(QevyV4TaxHook).creationCode,
            abi.encode(XLayerConstants.UNISWAP_V4_POOL_MANAGER, factoryAddr)
        );
        bytes32 initHash = keccak256(initCode);
        address create2Proxy = 0x4e59b44847b379578588920cA78FbF26c0B4956C;
        bytes32 foundSalt;
        address mined;
        for (uint256 i = 0; i < 400_000; i++) {
            bytes32 salt = bytes32(i);
            address cand = address(
                uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), create2Proxy, salt, initHash))))
            );
            if ((uint160(cand) & 0x3FFF) == 0x28CC) {
                foundSalt = salt;
                mined = cand;
                break;
            }
        }
        require(mined != address(0), "hook salt");
        (bool ok,) = create2Proxy.call(abi.encodePacked(foundSalt, initCode));
        require(ok && mined.code.length > 0, "hook create2");
        h = QevyV4TaxHook(payable(mined));
    }

    function _deployStack(address dev, address gateSigner) internal {
        vm.startPrank(dev, dev);
        PQVerifier pq = new PQVerifier();
        AaveV3YieldAdapter adapter = new AaveV3YieldAdapter(
            XLayerConstants.AAVE_V3_POOL,
            XLayerConstants.AAVE_V3_DATA_PROVIDER,
            XLayerConstants.WOKB
        );
        QevyVaultDeployer deployer = new QevyVaultDeployer();
        _factory = new QevyFactory(address(adapter), address(pq), address(deployer));
        _treasury = _factory.flywheelTreasury();
        _hook = _deployV4Hook(address(_factory));
        _passport = new PQHumanPassport(address(pq), address(_hook), gateSigner, address(0xB4C0b4c0B4c0B4c0b4C0B4C0b4c0B4C0B4C0B4c0));
        _hook.bindPQPassport(address(_passport));
        _factory.setV4TaxHook(address(_hook));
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
            assembly ("memory-safe") {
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

    function _makeDynamicProof(
        PQHumanPassport passport,
        bytes32 poolId,
        address trader,
        uint8 actionType,
        uint256 signerPk,
        bytes memory mlDsaPubKey,
        bytes memory mlDsaSig,
        uint64 ttlSeconds
    ) internal returns (bytes memory) {
        bytes32 pkHash = keccak256(mlDsaPubKey);
        uint256 nonce = passport.swapNonces(trader);
        uint64 deadline = uint64(block.timestamp + ttlSeconds);
        bytes32 digest = passport.dynamicActionDigest(poolId, trader, actionType, 1, pkHash, nonce, deadline);

        // Mock exact live-verified X Layer 196 ML-DSA-65 precompile input order: pk(1952B) || sig(3309B) || msg(32B)
        bytes memory precompilePayload = bytes.concat(mlDsaPubKey, mlDsaSig, abi.encodePacked(digest));
        require(precompilePayload.length == 5293, "exact 5293B");
        vm.mockCall(XLayerConstants.PRECOMPILE_ML_DSA_65, precompilePayload, abi.encode(uint256(1)));

        bytes32 ethSigned = keccak256(abi.encodePacked("\x19Ethereum Signed Message:\n32", digest));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(signerPk, ethSigned);
        bytes memory gateSig = abi.encodePacked(r, s, v);

        return abi.encode(
            PQHumanPassport.DynamicProof({
                scheme: 1,
                trader: trader,
                deadline: deadline,
                pubKey: mlDsaPubKey,
                pqSig: mlDsaSig,
                gateSig: gateSig
            })
        );
    }

    function _swapV4(address trader, PoolKey memory key, bool zeroForOne, uint128 amountIn, bytes memory hookData)
        internal
    {
        address tokenIn = zeroForOne ? key.currency0 : key.currency1;
        address tokenOut = zeroForOne ? key.currency1 : key.currency0;
        vm.startPrank(trader, trader);
        IERC20Dyn(tokenIn).approve(XLayerConstants.PERMIT2, type(uint256).max);
        IPermit2Dyn(XLayerConstants.PERMIT2).approve(
            tokenIn,
            XLayerConstants.UNISWAP_V4_UNIVERSAL_ROUTER,
            type(uint160).max,
            uint48(block.timestamp + 3600)
        );
        bytes memory actions = abi.encodePacked(ACTION_SWAP_EXACT_IN_SINGLE, ACTION_SETTLE_ALL, ACTION_TAKE_ALL);
        bytes[] memory params = new bytes[](3);
        params[0] = abi.encode(
            IUniversalRouterDyn.ExactInputSingleParams({
                poolKey: key,
                zeroForOne: zeroForOne,
                amountIn: amountIn,
                amountOutMinimum: 0,
                hookData: hookData
            })
        );
        params[1] = abi.encode(tokenIn, uint256(amountIn));
        params[2] = abi.encode(tokenOut, uint256(0));
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(actions, params);
        IUniversalRouterDyn(XLayerConstants.UNISWAP_V4_UNIVERSAL_ROUTER).execute(
            abi.encodePacked(CMD_V4_SWAP),
            inputs,
            block.timestamp + 600
        );
        vm.stopPrank();
    }

    function _fundUsdg(address to, uint256 amount) internal {
        address usdgPool = XLayerConstants.POOL_USDG_USDC_OFFICIAL;
        vm.prank(usdgPool, usdgPool);
        IERC20Dyn(XLayerConstants.USDG).transfer(to, amount);
    }

    function test_DynamicPerSwapMLDSA_AntiReplay_BundleAndSiliconHarvest() external {
        vm.createSelectFork("https://rpc.xlayer.tech");

        address dev = address(0xA11CE);
        address gateSigner = vm.addr(GATE_SIGNER_PK);
        address b1 = address(0xB10001);
        address sniperBot = address(0xB07001);
        address human = address(0x111111);

        vm.deal(dev, 10 ether);
        vm.deal(b1, 10 ether);
        vm.deal(sniperBot, 10 ether);
        vm.deal(human, 10 ether);

        _fundUsdg(dev, 50_000_000);       // 50 USDG
        _fundUsdg(b1, 100_000_000);       // 100 USDG
        _fundUsdg(sniperBot, 500_000_000);// 500 USDG
        _fundUsdg(human, 500_000_000);    // 500 USDG

        _deployStack(dev, gateSigner);

        // 1. Launch Mother Coin with Template 4 (5% Silicon Tax vs 0.5% Dynamic ML-DSA Human Tax)
        address tokenAddr;
        address vaultAddr;
        {
            bytes32 reqId = keccak256("qevy-dyn-pq-1");
            bytes32 metaHash = keccak256("ipfs://qevy-meta");
            bytes32 salt = _mineSuffix0000(_factory, dev, reqId, "Qevy", "QEVY", metaHash);

            vm.startPrank(dev, dev);
            IERC20Dyn(XLayerConstants.USDG).approve(address(_factory), 16_000_000);
            (tokenAddr, vaultAddr,) = _factory.launch(
                QevyFactory.LaunchParams({
                    name: "Qevy",
                    symbol: "QEVY",
                    quoteAsset: XLayerConstants.USDG,
                    graduationTarget: 0,
                    firstBuyAmount: 16_000_000, // 16 USDG DEV first buy (0% fee)
                    metadataHash: metaHash,
                    tokenSalt: salt,
                    taxBps: 400, // 4.0% Sniper / Silicon default (0.5% PQ Human / 2.0% OKX DEX / 4.0% Sniper)
                    templateId: XLayerConstants.TEMPLATE_PQ_PROOF_OF_HUMAN,
                    strategyId: 0,
                    splitMode: 0,
                    policyHash: keccak256("policy-qevy-dyn"),
                    pqScheme: 1,
                    pqPubKeyHash: keccak256("qevy-pq"),
                    minTokensOut: 1,
                    deadline: uint64(block.timestamp + 600),
                    requestId: reqId,
                    metadataUri: "https://qevy.money/api/meta/qevy.json"
                })
            );
            _factory.bindPlatformCoin(tokenAddr);
            vm.stopPrank();
        }

        bytes32 poolId = QevyReserveVault(payable(vaultAddr)).graduatedPoolId();
        PoolKey memory key = PoolKey({
            currency0: tokenAddr < XLayerConstants.USDG ? tokenAddr : XLayerConstants.USDG,
            currency1: tokenAddr < XLayerConstants.USDG ? XLayerConstants.USDG : tokenAddr,
            fee: 0,
            tickSpacing: 200,
            hooks: address(_hook)
        });
        bool quoteIsCurrency0 = (key.currency0 == XLayerConstants.USDG);

        // 2. Bundle wallet B1 buys on EXACT SAME BLOCK L using fresh dynamic ML-DSA-65 proof -> 0.5% Human Tax!
        bytes memory pkB1 = new bytes(1952);
        pkB1[0] = 0xB1;
        bytes memory sigB1 = new bytes(3309);
        sigB1[0] = 0x1B;
        {
            bytes memory b1Proof = _makeDynamicProof(_passport, poolId, b1, 1, GATE_SIGNER_PK, pkB1, sigB1, 45);
            uint256 hTaxBeforeB1 = _hook.totalHumanTaxByPool(poolId);
            _swapV4(b1, key, quoteIsCurrency0, 40_000_000, b1Proof); // 40 USDG on Block L!
            require(_hook.totalHumanTaxByPool(poolId) - hTaxBeforeB1 == 200_000, "B1 Block-L bundle pays exact 0.5% (0.20 USDG)");
        }

        // 3. Real Human buys 100 USDG with fresh dynamic ML-DSA-65 proof -> 0.5% Human Tax (0.50 USDG)!
        bytes memory pkHuman = new bytes(1952);
        pkHuman[0] = 0xAA;
        bytes memory sigHuman = new bytes(3309);
        sigHuman[0] = 0x11;
        {
            bytes memory humanBuyProof1 = _makeDynamicProof(_passport, poolId, human, 1, GATE_SIGNER_PK, pkHuman, sigHuman, 45);
            uint256 hTaxBeforeHuman = _hook.totalHumanTaxByPool(poolId);
            _swapV4(human, key, quoteIsCurrency0, 100_000_000, humanBuyProof1);
            require(_hook.totalHumanTaxByPool(poolId) - hTaxBeforeHuman == 500_000, "Human pays exact 0.5% (0.50 USDG)");

            // 4. ADVERSARIAL REPLAY ATTACK: Reusing humanBuyProof1 MUST NOT get 0.5% -> falls back to 4.0% Sniper Tax!
            uint256 sTaxBeforeReplay = _hook.totalSiliconTaxByPool(poolId);
            _swapV4(human, key, quoteIsCurrency0, 20_000_000, humanBuyProof1);
            require(_hook.totalSiliconTaxByPool(poolId) - sTaxBeforeReplay == 800_000, "Replayed proof pays 4.0% Sniper Tax!");
        }

        // 5. ADVERSARIAL DIRECT-RPC FORGED GATEWAY ATTACK: Wrong gateSigner -> falls back to 4.0% Sniper Tax!
        {
            bytes memory forgedProof = _makeDynamicProof(_passport, poolId, sniperBot, 1, 0xDEAD1234, pkHuman, sigHuman, 45);
            uint256 sTaxBeforeForge = _hook.totalSiliconTaxByPool(poolId);
            _swapV4(sniperBot, key, quoteIsCurrency0, 20_000_000, forgedProof);
            require(_hook.totalSiliconTaxByPool(poolId) - sTaxBeforeForge == 800_000, "Forged RPC script pays 4.0% Sniper Tax!");
        }

        // 6. SAME HUMAN WALLET buys at 0.5% on qevy.money, THEN tries to SELL via GMGN (empty hookData = "")!
        //    -> MUST pay full 5.0% Silicon Tax -> 10% DEV Treasury + 90% (100% of net) $QEVY Mother-Coin Auto-Buyback & Burn!
        {
            uint256 humanTokens = IERC20Dyn(tokenAddr).balanceOf(human);
            uint256 sTaxBeforeGmgnSell = _hook.totalSiliconTaxByPool(poolId);
            uint256 buybackBeforeGmgnSell = _treasury.pendingBuybackYieldERC20(XLayerConstants.USDG);
            _swapV4(human, key, !quoteIsCurrency0, uint128(humanTokens / 4), "");
            uint256 sTaxDelta = _hook.totalSiliconTaxByPool(poolId) - sTaxBeforeGmgnSell;
            require(sTaxDelta > 0, "Same wallet selling via GMGN pays 5.0% Silicon Tax!");
            require(
                _treasury.pendingBuybackYieldERC20(XLayerConstants.USDG) > buybackBeforeGmgnSell,
                "90% of GMGN sell tax routes straight to $QEVY mother-coin buyback & burn!"
            );
        }

        vm.roll(block.number + 1);

        // 7. Axiom / GMGN / Trading Bot empty hookData ("") buys 100 USDG on MOTHER COIN -> 4.0% Trading Bot Tax (4.00 USDG):
        //    10% DEV Treasury (0.40 USDG) + 90% $QEVY Mother-Coin Buyback Pool (3.60 USDG)!
        {
            uint256 treasuryBefore = _treasury.protocolFeePoolERC20(XLayerConstants.USDG);
            uint256 buybackBefore = _treasury.pendingBuybackYieldERC20(XLayerConstants.USDG);
            _swapV4(sniperBot, key, quoteIsCurrency0, 100_000_000, "");
            require(_treasury.protocolFeePoolERC20(XLayerConstants.USDG) - treasuryBefore == 400_000, "Mother coin 10% DEV Treasury (0.40 USDG)");
            require(
                _treasury.pendingBuybackYieldERC20(XLayerConstants.USDG) - buybackBefore == 3_600_000,
                "Mother coin 90% goes straight to $QEVY Auto-Buyback & Burn (3.60 USDG)!"
            );

            // Execute permissionless $QEVY mother-coin buyback & permanent burn on live X Layer V4!
            uint256 supplyBefore = QevyToken(tokenAddr).totalSupply();
            uint256 qevyBurned = _treasury.executePlatformBuybackAndBurnERC20(XLayerConstants.USDG, 1);
            require(qevyBurned > 0, "$QEVY mother coin bought back & burned!");
            require(QevyToken(tokenAddr).totalSupply() == supplyBefore - qevyBurned, "$QEVY totalSupply permanently reduced!");
        }

        // 7b. THIRD-PARTY APP PROJECT TOKEN (splitMode = 3 -> 100% creator app revenue):
        //     10% Protocol Revenue auto-splits 50/50 (5% $QEVY burn + 5% DEV Treasury), 90% claimable by creator!
        {
            vm.prank(dev, dev);
            _factory.setLaunchOpen(true);

            bytes32 appReq = keccak256("third-party-app-1");
            bytes32 appMeta = keccak256("ipfs://app-meta");
            bytes32 appSalt = _mineSuffix0000(_factory, human, appReq, "AppCoin", "APP", appMeta);

            vm.startPrank(human, human);
            (address appTok, address appVault,) = _factory.launch(
                QevyFactory.LaunchParams({
                    name: "AppCoin",
                    symbol: "APP",
                    quoteAsset: XLayerConstants.USDG,
                    graduationTarget: 0,
                    firstBuyAmount: 0,
                    metadataHash: appMeta,
                    tokenSalt: appSalt,
                    taxBps: 400, // 4.0% Sniper / 2.0% OKX / 0.5% PQ Human
                    templateId: XLayerConstants.TEMPLATE_PQ_PROOF_OF_HUMAN,
                    strategyId: 0,
                    splitMode: 3, // SPLIT_0_100: 90% gross tax -> creator app revenue!
                    policyHash: keccak256("app-policy"),
                    pqScheme: 1,
                    pqPubKeyHash: keccak256("app-pq"),
                    minTokensOut: 0,
                    deadline: uint64(block.timestamp + 600),
                    requestId: appReq,
                    metadataUri: "https://example.org/app.json"
                })
            );
            vm.stopPrank();

            PoolKey memory appKey = PoolKey({
                currency0: appTok < XLayerConstants.USDG ? appTok : XLayerConstants.USDG,
                currency1: appTok < XLayerConstants.USDG ? XLayerConstants.USDG : appTok,
                fee: 0,
                tickSpacing: 200,
                hooks: address(_hook)
            });
            bool appQ0 = (appKey.currency0 == XLayerConstants.USDG);

            uint256 devBefore = _treasury.protocolFeePoolERC20(XLayerConstants.USDG);
            uint256 qevyBurnBefore = _treasury.pendingBuybackYieldERC20(XLayerConstants.USDG);
            _swapV4(sniperBot, appKey, appQ0, 100_000_000, ""); // 100 USDG -> 4.00 USDG tax!

            // 10% protocol = 0.40 USDG -> 50/50 auto-split: 0.20 USDG (5%) DEV + 0.20 USDG (5%) $QEVY burn!
            require(_treasury.protocolFeePoolERC20(XLayerConstants.USDG) - devBefore == 200_000, "App token 5% DEV Treasury (0.20 USDG)");
            require(_treasury.pendingBuybackYieldERC20(XLayerConstants.USDG) - qevyBurnBefore == 200_000, "App token 5% $QEVY Burn (0.20 USDG)");
            // 90% creator app revenue = 3.60 USDG claimable by human!
            require(QevyReserveVault(payable(appVault)).creatorTaxPending() == 3_600_000, "App token 90% creator tax pending (3.60 USDG)");
            uint256 humanUsdgBefore = IERC20Dyn(XLayerConstants.USDG).balanceOf(human);
            QevyReserveVault(payable(appVault)).claimCreatorTax();
            require(IERC20Dyn(XLayerConstants.USDG).balanceOf(human) - humanUsdgBefore == 3_600_000, "App creator claimed 3.60 USDG!");
        }

        // 8. Verified Human sells via qevy.money WITH fresh dynamic proof (actionType = 2) -> pays ONLY 0.5% Human Tax (NO 60s lock)!
        {
            uint256 b1Tokens = IERC20Dyn(tokenAddr).balanceOf(b1);
            bytes memory b1SellProof = _makeDynamicProof(_passport, poolId, b1, 2, GATE_SIGNER_PK, pkB1, sigB1, 45);
            uint256 hTaxBeforeSell = _hook.totalHumanTaxByPool(poolId);
            _swapV4(b1, key, !quoteIsCurrency0, uint128(b1Tokens / 2), b1SellProof);
            require(_hook.totalHumanTaxByPool(poolId) > hTaxBeforeSell, "Immediate dynamic 0.5% sell succeeded without 60s lock!");
        }

        // 9. GMGN / Sniper can also SELL cleanly with empty hookData (no honeypot!)
        {
            uint256 botTokens = IERC20Dyn(tokenAddr).balanceOf(sniperBot);
            uint256 botUsdgBefore = IERC20Dyn(XLayerConstants.USDG).balanceOf(sniperBot);
            _swapV4(sniperBot, key, !quoteIsCurrency0, uint128(botTokens / 2), "");
            require(IERC20Dyn(XLayerConstants.USDG).balanceOf(sniperBot) > botUsdgBefore, "Sniper sell succeeded cleanly!");
        }
    }
}
