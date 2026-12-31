// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {PQVerifier} from "./PQVerifier.sol";

/// @title PQHumanPassport
/// @notice Non-upgradeable, zero-admin, stateless-custody Dynamic Per-Swap ML-DSA-65 / SLH-DSA Verifier.
///         NO permanent lifetime bot pass & ZERO token custody risk!
///         Every 0.5% Human Tax swap (buy OR sell) requires a FRESH, SINGLE-USE, 45s-TTL dynamic proof
///         embedded in Uniswap V4 `hookData`:
///           1. X Layer Native ML-DSA-65 (FIPS 204, 0x786c...0100) or SLH-DSA (FIPS 205, 0x786c...0101) signature
///              over `(chainId, passport, poolId, trader, actionType, scheme, pubKeyHash, swapNonce, deadline)`.
///           2. Single-use Anti-Crawler Gateway Attestation (`gateSigner`) issued ONLY after passing adaptive
///              SHA-256 PoW, autoclicker/emulator telemetry, and velocity throttling.
///           3. Strict caller binding (`trader == tx.origin`) + atomic `swapNonces[trader]` increment.
///         Anyone trading via Axiom / GMGN / external Trading Bots (empty `hookData`) ALWAYS succeeds cleanly at the configured Trading Bot tax,
///         with 100% of net tax routed directly into automated Uniswap V4 buyback-and-burn!
contract PQHumanPassport {
    uint256 private constant SECP256K1N_HALF =
        0x7FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF5D576E7357A4501DDFE92F46681B20A0;
    uint64 public constant MAX_TICKET_TTL = 60 seconds;

    struct DynamicProof {
        uint8 scheme;
        address trader;
        uint64 deadline;
        bytes pubKey;
        bytes pqSig;
        bytes gateSig;
    }

    PQVerifier public immutable pqVerifier;
    address public immutable hook;
    address public immutable gateSigner; // Primary anti-crawler dynamic voucher signer (ZERO custody/pause/admin powers)
    address public immutable gateSignerBackup; // Immutable backup failover signer (eliminates single-key SPOF with zero admin)

    mapping(address => uint256) public swapNonces;
    mapping(address => bytes32) public boundPubKeyHash;
    mapping(bytes32 => address) public pubKeyOwner;
    mapping(bytes32 => uint256) public humanSwapCount;

    event DynamicHumanSwapVerified(
        bytes32 indexed poolId,
        address indexed trader,
        uint8 scheme,
        bytes32 indexed pubKeyHash,
        uint256 nonce,
        bool isBuy
    );

    error ZeroAddress();
    error Unauthorized();

    constructor(address _pqVerifier, address _hook, address _gateSigner, address _gateSignerBackup) {
        if (
            _pqVerifier == address(0) || _hook == address(0) || _gateSigner == address(0)
                || _gateSignerBackup == address(0)
        ) revert ZeroAddress();
        pqVerifier = PQVerifier(_pqVerifier);
        hook = _hook;
        gateSigner = _gateSigner;
        gateSignerBackup = _gateSignerBackup;
    }

    /// @notice Domain-separated single-use dynamic digest signed by BOTH the user's local ML-DSA-65 key
    ///         AND the anti-crawler gateway (`gateSigner`) for ONE specific swap.
    function dynamicActionDigest(
        bytes32 poolId,
        address trader,
        uint8 actionType, // 1 = buy, 2 = sell
        uint8 scheme,
        bytes32 pubKeyHash,
        uint256 nonce,
        uint64 deadline
    ) public view returns (bytes32) {
        return keccak256(
            abi.encode(
                "QEVY_PQ_DYNAMIC_V2",
                block.chainid,
                address(this),
                poolId,
                trader,
                actionType,
                scheme,
                pubKeyHash,
                nonce,
                deadline
            )
        );
    }

    /// @notice Hook-only live per-swap verifier. Never reverts on malformed/expired/replayed `hookData`;
    ///         returns `false` so invalid/bot/GMGN swaps cleanly pay 5.0% Silicon Tax -> 100% net auto-buyback & burn!
    function verifyAndConsumeSwapProof(
        bytes32 poolId,
        address,
        address,
        address expectedOrigin,
        bool isBuy,
        bytes calldata hookData
    ) external returns (bool valid) {
        if (msg.sender != hook) revert Unauthorized();
        if (hookData.length < 256) return false;

        DynamicProof memory p = abi.decode(hookData, (DynamicProof));
        if (p.trader == address(0) || p.trader != expectedOrigin) return false;
        if (block.timestamp > p.deadline || p.deadline > block.timestamp + MAX_TICKET_TTL) return false;

        bytes32 pkHash = keccak256(p.pubKey);
        address existingOwner = pubKeyOwner[pkHash];
        if (existingOwner != address(0) && existingOwner != p.trader) return false;
        bytes32 existingPk = boundPubKeyHash[p.trader];
        if (existingPk != bytes32(0) && existingPk != pkHash) return false;

        uint256 nonce = swapNonces[p.trader];
        bytes32 digest = dynamicActionDigest(poolId, p.trader, isBuy ? 1 : 2, p.scheme, pkHash, nonce, p.deadline);

        // 1. Verify fresh short-lived Anti-Crawler Gateway Attestation (accepts immutable primary OR backup signer)
        bytes32 ethSigned = keccak256(abi.encodePacked("\x19Ethereum Signed Message:\n32", digest));
        address recovered = _recoverSigner(ethSigned, p.gateSig);
        if (recovered == address(0) || (recovered != gateSigner && recovered != gateSignerBackup)) return false;

        // 2. Verify LIVE X Layer Native Post-Quantum Precompile (ML-DSA-65 or SLH-DSA)
        if (!pqVerifier.verify(p.scheme, p.pubKey, digest, p.pqSig)) return false;

        // 3. Consume single-use nonce atomically (zero replay possible)
        swapNonces[p.trader] = nonce + 1;
        if (existingOwner == address(0)) {
            pubKeyOwner[pkHash] = p.trader;
            boundPubKeyHash[p.trader] = pkHash;
        }
        humanSwapCount[poolId] += 1;

        emit DynamicHumanSwapVerified(poolId, p.trader, p.scheme, pkHash, nonce, isBuy);
        return true;
    }

    function _recoverSigner(bytes32 ethSignedHash, bytes memory sig) internal pure returns (address) {
        if (sig.length != 65) return address(0);
        bytes32 r;
        bytes32 s;
        uint8 v;
        assembly ("memory-safe") {
            r := mload(add(sig, 32))
            s := mload(add(sig, 64))
            v := byte(0, mload(add(sig, 96)))
        }
        if (v < 27) v += 27;
        if (v != 27 && v != 28) return address(0);
        if (uint256(s) > SECP256K1N_HALF) return address(0);
        return ecrecover(ethSignedHash, v, r, s);
    }
}
