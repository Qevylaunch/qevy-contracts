// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {XLayerConstants} from "./XLayerConstants.sol";

/// @title PQVerifier
/// @notice Post-Quantum signature verifier invoking X Layer Mainnet native precompiles (live-verified on Chain 196):
///         - ML-DSA-65 (NIST FIPS 204): 0x786c617965720000000000000000000000000100
///           Input: 1952B pubKey || 3309B sig || 32B msgDigest = 5293 bytes.
///         - SLH-DSA-SHA2-128s (NIST FIPS 205): 0x786c617965720000000000000000000000000101
///           Input: 32B pubKey || 32B msgDigest || 7856B sig = 7920 bytes.
///         Strictly fail-closed on invalid input lengths, staticcall errors, empty returns, or non-1 results.
contract PQVerifier {
    uint8 public constant PQ_SCHEME_ML_DSA_65 = 1;
    uint8 public constant PQ_SCHEME_SLH_DSA = 2;

    uint256 public constant ML_DSA_65_PK_LEN = 1952;
    uint256 public constant ML_DSA_65_SIG_LEN = 3309;
    uint256 public constant ML_DSA_65_INPUT_LEN = 5293;

    uint256 public constant SLH_DSA_PK_LEN = 32;
    uint256 public constant SLH_DSA_SIG_LEN = 7856;
    uint256 public constant SLH_DSA_INPUT_LEN = 7920;

    /// @notice Verifies an ML-DSA-65 signature via X Layer's FIPS 204 native precompile.
    function verifyMLDSA65(bytes calldata pubKey, bytes32 msgDigest, bytes calldata sig)
        public
        view
        returns (bool)
    {
        if (pubKey.length != ML_DSA_65_PK_LEN || sig.length != ML_DSA_65_SIG_LEN) {
            return false;
        }
        bytes memory payload = bytes.concat(pubKey, sig, abi.encodePacked(msgDigest));
        if (payload.length != ML_DSA_65_INPUT_LEN) {
            return false;
        }
        return _callPrecompile(XLayerConstants.PRECOMPILE_ML_DSA_65, payload);
    }

    /// @notice Verifies an SLH-DSA-SHA2-128s signature via X Layer's FIPS 205 native precompile.
    function verifySLHDSA(bytes calldata pubKey, bytes32 msgDigest, bytes calldata sig)
        public
        view
        returns (bool)
    {
        if (pubKey.length != SLH_DSA_PK_LEN || sig.length != SLH_DSA_SIG_LEN) {
            return false;
        }
        bytes memory payload = bytes.concat(pubKey, abi.encodePacked(msgDigest), sig);
        if (payload.length != SLH_DSA_INPUT_LEN) {
            return false;
        }
        return _callPrecompile(XLayerConstants.PRECOMPILE_SLH_DSA, payload);
    }

    /// @notice Dispatches verification by scheme ID (1 = ML-DSA-65, 2 = SLH-DSA).
    function verify(uint8 scheme, bytes calldata pubKey, bytes32 msgDigest, bytes calldata sig)
        public
        view
        returns (bool)
    {
        if (scheme == PQ_SCHEME_ML_DSA_65) {
            return verifyMLDSA65(pubKey, msgDigest, sig);
        }
        if (scheme == PQ_SCHEME_SLH_DSA) {
            return verifySLHDSA(pubKey, msgDigest, sig);
        }
        return false;
    }

    /// @notice Verifies that `keccak256(pubKey) == expectedPubKeyHash` AND that the native
    ///         X Layer PQ precompile accepts `(pubKey, msgDigest, sig)`.
    function verifyWithPubKeyHash(
        uint8 scheme,
        bytes32 expectedPubKeyHash,
        bytes32 msgDigest,
        bytes calldata pubKey,
        bytes calldata sig
    ) external view returns (bool) {
        if (expectedPubKeyHash == bytes32(0)) return false;
        if (keccak256(pubKey) != expectedPubKeyHash) return false;
        return verify(scheme, pubKey, msgDigest, sig);
    }

    function _callPrecompile(address precompile, bytes memory payload) internal view returns (bool) {
        (bool ok, bytes memory ret) = precompile.staticcall(payload);
        if (!ok || ret.length != 32) {
            return false;
        }
        return abi.decode(ret, (uint256)) == 1;
    }
}
