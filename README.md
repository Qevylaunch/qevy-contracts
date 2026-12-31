# Qevy Protocol Contracts (X Layer Mainnet — Chain ID 196)

**Qevy — A Post-Quantum-First Launchpad on X Layer.**  
Programmable V4 Hook launches. Fairer trading with Post-Quantum Anti-Bundling. Designed for OKX Wallet Ecosystem.

- **Block-0 Real Single-Sided Uniswap V4 Liquidity**: Zero upfront LP required from creators. Launches mint real concentrated liquidity directly onto canonical X Layer Uniswap V4 (`fee = 0`, `tickSpacing = 200`, `LIQUIDITY > 0`), enabling instant Day-0 discovery, pricing, charting, and routing on Axiom, GMGN, OKX Wallet, and UniversalRouter.
- **3-Tier Dynamic ML-DSA-65 Human Privilege (`0.5%` PQ Human / `2.0%` OKX Wallet / `4.0%` Default Trading Bot)**:
  - **Tier 1 (`0.5%` — Verified PQ Human on `qevy.money`)**: Human traders attach a fresh, single-use, 45-second dynamic ML-DSA-65 proof verified LIVE on-chain via X Layer's consensus native precompile (`0x786c617965720000000000000000000000000100`, byte order `pk(1952B) || sig(3309B) || msg(32B)`), paying only `0.5%`.
  - **Tier 2 (`2.0%` — Official OKX Wallet / OKX DEX Native Route)**: Live-verified X Layer 196 OKX DEX Uniswap V4 Adapter (`0xBb8Ca112Ec75dB02F9efEc50593f99b7c4a74f3e`) and OKX DEX Routers (`0x7c5b...AEaF`, `0x69C2...69DF`) receive an automatic `2.0%` rate.
  - **Tier 3 (`4.0%` default, `3%–8%` configurable — Axiom / GMGN Direct / External Trading Bots)**: Empty `hookData` swaps via UniversalRouter or custom MEV contracts execute cleanly with zero reverts at `4.0%` default Trading Bot tax.
  - **Zero permanent wallet pass**: every `0.5%` swap (buy OR sell) atomically consumes a single-use `swapNonces[trader]` proof.
- **Flexible Creator Tax & `$QEVY` Mother-Coin Deflationary Flywheel**:
  - **Platform Mother Coin (`$QEVY`)**: `10%` enters `QevyFlywheelTreasury` (admin-allocatable treasury) + **`90%`** automatically buys back and permanently burns `$QEVY` on Uniswap V4.
  - **Third-Party Launches (Flexible, Not Hardcoded)**:
    - `10%` protocol share enters `QevyFlywheelTreasury` and auto-splits **50/50** (`5%` -> automated `$QEVY` mother-coin buyback & permanent burn, `5%` -> admin-allocatable treasury).
    - Remaining **`90%`** is creator-configurable across 4 modes (`splitMode 0..3`): `100%` project token buyback & burn, `75/25`, `50/50`, or `100%` claimable creator/app tax revenue via non-DoS pull (`claimCreatorTax()` + rotatable `setTaxBeneficiary()`).
- **Deterministic `...0000` Token Addresses & On-Chain `tokenURI()`**: Fixed `1,000,000,000` supply, zero post-deploy minting, permanent `burn()`, and immutable on-chain metadata binding.
- **Immutable & Non-Upgradeable**: Zero UUPS proxies, zero emergency rescue withdrawals, zero admin pause switches, zero token custody in `PQHumanPassport`.

## X Layer Mainnet Deployments (Chain ID 196)

| Contract | Address |
| :--- | :--- |
| `QevyFactory` | `0x5EfC91415eDd3Ba621db6D70Fa64682eA6193d4D` |
| `QevyFlywheelTreasury` | `0xceC70a3f83d0280C926cc411EE9a1421089f0FE1` |
| `QevyV4TaxHook (0x28CC)` | `0x1d4675c2CcA3D02c3B818724a03F5855D709A8CC` |
| `PQHumanPassport (Dual-Signer)` | `0x612C9Fd634BFaFC8405d11226202C2f0Dbcd2f0f` |
| `PQVerifier` | `0x8dD705184fb955b8B9485BB60F5F11cA4c32F4d5` |
| `QevyVaultDeployer` | `0x2b0F246Eba8405a9C5Bf85b72e20AbE19882fd21` |
| `QevyReserveVault (Impl)` | `0x887b30C14F8b02535B011f0Ee14A6e07298E7DD0` |
| `AaveV3YieldAdapter` | `0x0A159aCB7f24B890E60F9559B958f564c8746D6e` |

## Build & Mainnet Fork Verification

```bash
forge build --sizes
forge test --match-path test/PQProofOfHumanFork.t.sol -vv
forge test --match-path test/QevyV3Fork.t.sol -vv
```

## Links

- Website: https://qevy.money
- X: https://x.com/Qevydotmoney
