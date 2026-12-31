// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {QevyReserveVault} from "./QevyReserveVault.sol";

/// @title QevyVaultDeployer
/// @notice Deploys ONE QevyReserveVault implementation in constructor and creates deterministic
///         EIP-1167 minimal proxy clones via CREATE2 (keyed by per-creator `vaultSalt` so concurrent
///         same-block launches never collide on sequential poolId).
contract QevyVaultDeployer {
    address public immutable implementation;
    address public factory;

    error ZeroAddress();
    error Unauthorized();
    error FactoryAlreadyBound();
    error CloneDeploymentFailed();

    constructor() {
        implementation = address(new QevyReserveVault());
    }

    /// @notice One-time factory binding called by QevyFactory constructor to prevent CREATE2 salt squatting.
    function bindFactory(address _factory) external {
        if (factory != address(0)) revert FactoryAlreadyBound();
        if (_factory == address(0)) revert ZeroAddress();
        factory = _factory;
    }

    /// @notice Deploys a deterministic EIP-1167 minimal clone of `implementation` for `vaultSalt` and initializes it.
    function deployVault(bytes32 vaultSalt, QevyReserveVault.InitParams calldata params) external returns (address vault) {
        if (factory == address(0) || msg.sender != factory) revert Unauthorized();
        address impl = implementation;
        assembly {
            let ptr := mload(0x40)
            mstore(ptr, 0x3d602d80600a3d3981f3363d3d373d3d3d363d73000000000000000000000000)
            mstore(add(ptr, 0x14), shl(0x60, impl))
            mstore(add(ptr, 0x28), 0x5af43d82803e903d91602b57fd5bf30000000000000000000000000000000000)
            vault := create2(0, ptr, 0x37, vaultSalt)
        }
        if (vault == address(0)) revert CloneDeploymentFailed();
        QevyReserveVault(payable(vault)).initialize(params);
    }

    /// @notice Deterministically predicts the EIP-1167 clone address for any `vaultSalt`.
    function predictVaultAddress(bytes32 vaultSalt) external view returns (address predicted) {
        address impl = implementation;
        bytes32 initCodeHash;
        assembly {
            let ptr := mload(0x40)
            mstore(ptr, 0x3d602d80600a3d3981f3363d3d373d3d3d363d73000000000000000000000000)
            mstore(add(ptr, 0x14), shl(0x60, impl))
            mstore(add(ptr, 0x28), 0x5af43d82803e903d91602b57fd5bf30000000000000000000000000000000000)
            initCodeHash := keccak256(ptr, 0x37)
        }
        predicted = address(
            uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), address(this), vaultSalt, initCodeHash))))
        );
    }
}
