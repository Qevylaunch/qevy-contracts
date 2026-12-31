// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {XLayerConstants} from "../src/XLayerConstants.sol";
import {PQVerifier} from "../src/PQVerifier.sol";
import {AaveV3YieldAdapter} from "../src/AaveV3YieldAdapter.sol";
import {QevyVaultDeployer} from "../src/QevyVaultDeployer.sol";
import {QevyFactory} from "../src/QevyFactory.sol";
import {QevyV4TaxHook} from "../src/QevyV4TaxHook.sol";
import {PQHumanPassport} from "../src/PQHumanPassport.sol";

interface Vm {
    function envUint(string calldata name) external view returns (uint256);
    function envAddress(string calldata name) external view returns (address);
    function envBytes32(string calldata name) external view returns (bytes32);
    function envOr(string calldata name, address defaultValue) external view returns (address);
    function startBroadcast(uint256 privateKey) external;
    function stopBroadcast() external;
}

/// @title DeployQevyV34
/// @notice Zero-dependency reproducible X Layer Mainnet (Chain ID 196) deployment script for Qevy v3.4.
///         Reads DEPLOYER_PRIVATE_KEY, GATE_SIGNER_PRIMARY, GATE_SIGNER_BACKUP, and HOOK_SALT from environment.
contract DeployQevyV34 {
    Vm private constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    function run() external {
        uint256 deployerKey = vm.envUint("DEPLOYER_PRIVATE_KEY");
        address gatePrimary = vm.envAddress("GATE_SIGNER_PRIMARY");
        address gateBackup = vm.envAddress("GATE_SIGNER_BACKUP");
        bytes32 hookSalt = vm.envBytes32("HOOK_SALT");

        address pqVerifierAddr = vm.envOr("EXISTING_PQ_VERIFIER", address(0));
        address yieldAdapterAddr = vm.envOr("EXISTING_YIELD_ADAPTER", address(0));

        vm.startBroadcast(deployerKey);

        if (pqVerifierAddr == address(0)) {
            pqVerifierAddr = address(new PQVerifier());
        }
        if (yieldAdapterAddr == address(0)) {
            yieldAdapterAddr = address(
                new AaveV3YieldAdapter(
                    XLayerConstants.AAVE_V3_POOL,
                    XLayerConstants.AAVE_V3_DATA_PROVIDER,
                    XLayerConstants.WOKB
                )
            );
        }

        // 1. Deploy VaultDeployer (deploys QevyReserveVault implementation in constructor)
        QevyVaultDeployer vaultDeployer = new QevyVaultDeployer();

        // 2. Deploy QevyFactory (deploys QevyFlywheelTreasury in constructor & binds vaultDeployer)
        QevyFactory factory = new QevyFactory(yieldAdapterAddr, pqVerifierAddr, address(vaultDeployer));

        // 3. Deploy QevyV4TaxHook via CREATE2 with pre-mined 0x28CC flag salt
        QevyV4TaxHook hook = new QevyV4TaxHook{salt: hookSalt}(
            XLayerConstants.UNISWAP_V4_POOL_MANAGER,
            address(factory)
        );
        factory.setV4TaxHook(address(hook));

        // 4. Deploy dual-signer immutable PQHumanPassport and bind to Hook (one-time)
        PQHumanPassport passport = new PQHumanPassport(pqVerifierAddr, address(hook), gatePrimary, gateBackup);
        hook.bindPQPassport(address(passport));

        vm.stopBroadcast();
    }
}
