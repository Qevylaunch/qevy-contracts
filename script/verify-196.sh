#!/usr/bin/env bash
set -euo pipefail

# Reproducible Sourcify v2 + OKLink source verification for Qevy v3.4 on X Layer Mainnet (196)
CHAIN_ID=196
OKLINK_URL="https://www.oklink.com/api/v5/explorer/contract/verify-source-code-plugin/XLAYER"

FACTORY="0x5EfC91415eDd3Ba621db6D70Fa64682eA6193d4D"
TREASURY="0xceC70a3f83d0280C926cc411EE9a1421089f0FE1"
HOOK="0x1d4675c2CcA3D02c3B818724a03F5855D709A8CC"
PASSPORT="0x612C9Fd634BFaFC8405d11226202C2f0Dbcd2f0f"
DEPLOYER="0x2b0F246Eba8405a9C5Bf85b72e20AbE19882fd21"
VAULT_IMPL="0x887b30C14F8b02535B011f0Ee14A6e07298E7DD0"
PQ_VERIFIER="0x8dD705184fb955b8B9485BB60F5F11cA4c32F4d5"
YIELD_ADAPTER="0x0A159aCB7f24B890E60F9559B958f564c8746D6e"

for pair in \
  "${DEPLOYER}|src/QevyVaultDeployer.sol:QevyVaultDeployer" \
  "${VAULT_IMPL}|src/QevyReserveVault.sol:QevyReserveVault" \
  "${FACTORY}|src/QevyFactory.sol:QevyFactory" \
  "${TREASURY}|src/QevyFlywheelTreasury.sol:QevyFlywheelTreasury" \
  "${HOOK}|src/QevyV4TaxHook.sol:QevyV4TaxHook" \
  "${PASSPORT}|src/PQHumanPassport.sol:PQHumanPassport" \
  "${PQ_VERIFIER}|src/PQVerifier.sol:PQVerifier" \
  "${YIELD_ADAPTER}|src/AaveV3YieldAdapter.sol:AaveV3YieldAdapter"; do
  addr="${pair%%|*}"
  target="${pair#*|}"
  echo "Verifying ${target} @ ${addr} on Sourcify v2 (chain ${CHAIN_ID})..."
  forge verify-contract "${addr}" "${target}" --chain "${CHAIN_ID}" --verifier sourcify || true
done

echo "Done. Check verification status via https://sourcify.dev/server/v2/contract/${CHAIN_ID}/<address>"
