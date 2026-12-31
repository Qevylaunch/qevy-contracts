// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title XLayerConstants
/// @notice On-chain verified X Layer Mainnet (Chain ID 196) addresses, official quote allowlist,
///         calibrated graduation targets, vanity suffix, and Uniswap V4 hook flags.
library XLayerConstants {
    uint256 internal constant CHAIN_ID = 196;

    uint16 internal constant MAX_PROTOCOL_RAKE_BPS = 1000; // 10% protocol share on third-party tokens (auto-split 5% $QEVY burn / 5% DEV)
    uint16 internal constant PLATFORM_TREASURY_SPLIT_BPS = 1000; // 10% DEV treasury on platform mother coin $QEVY (90% auto-buyback & burn)
    uint16 internal constant MIN_PUBLIC_TAX_BPS = 100;     // 1% minimum unified public buy/sell tax
    uint16 internal constant MAX_TAX_BPS = 1000;           // 10% maximum unified buy/sell tax
    uint16 internal constant BPS_DENOM = 10000;

    // Optional TideHook (Anti-Dump Tide Tax) & PQ Proof-of-Human template modes & bounds
    uint8 internal constant TEMPLATE_STANDARD_MAX = 1;     // 0 or 1 = Standard fixed-tax vault
    uint8 internal constant TEMPLATE_TIDE_BUYBACK = 2;     // TideHook ON: 100% dump exit tax -> reserve buyback
    uint8 internal constant TEMPLATE_TIDE_DIP_REBATE = 3;  // TideHook ON: 100% dump exit tax -> dip-buyer rebate
    uint8 internal constant TEMPLATE_PQ_PROOF_OF_HUMAN = 4;// PQ Proof-of-Human: 0.5% Human / 2% OKX DEX / 4% default Sniper
    uint16 internal constant TIDE_UPTREND_TAX_BPS = 50;    // 0.5% low tax on uptrend / buys
    uint16 internal constant PQ_HUMAN_TAX_BPS = 50;        // 0.5% low tax for verified X Layer ML-DSA-65 human passports
    uint16 internal constant PQ_OKX_DEX_TAX_BPS = 200;     // 2.0% friendly rate for verified X Layer OKX Wallet / OKX DEX V4 routes
    uint16 internal constant PQ_SILICON_MIN_TAX_BPS = 300; // 3.0% minimum Sniper / Silicon Tax (4.0% default)
    uint16 internal constant PQ_SILICON_MAX_TAX_BPS = 800; // 8.0% maximum Sniper / Silicon Tax
    uint16 internal constant TIDE_MIN_EXIT_TAX_BPS = 300;  // 3.0% tier-1 temporary dump exit tax
    uint16 internal constant TIDE_MID_EXIT_TAX_BPS = 500;  // 5.0% tier-2 temporary dump exit tax
    uint16 internal constant TIDE_MAX_EXIT_TAX_BPS = 800;  // 8.0% maximum temporary dump exit tax
    uint64 internal constant TIDE_WINDOW_SECONDS = 300;    // 5-minute rolling price & sell-streak window

    // Fixed CREATE2 token address suffix (...0000)
    uint16 internal constant VANITY_SUFFIX_0000 = 0x0000;

    // Uniswap V4 Hook address flag bits:
    // BEFORE_INITIALIZE (1<<13 = 0x2000) | BEFORE_ADD_LIQUIDITY (1<<11 = 0x0800) | BEFORE_SWAP (1<<7 = 0x80) |
    // AFTER_SWAP (1<<6 = 0x40) | BEFORE_SWAP_RETURNS_DELTA (1<<3 = 0x08) | AFTER_SWAP_RETURNS_DELTA (1<<2 = 0x04) = 0x28CC
    uint160 internal constant V4_TAX_HOOK_FLAG_MASK = 0x3FFF;
    uint160 internal constant V4_TAX_HOOK_FLAGS = 0x28CC;

    // Quote categories
    uint8 internal constant QUOTE_CATEGORY_MAINSTREAM = 1;
    uint8 internal constant QUOTE_CATEGORY_STABLECOIN = 2;
    uint8 internal constant QUOTE_CATEGORY_OFFICIAL_STOCK = 3;

    // Official DEX factories & managers on X Layer Mainnet
    address internal constant UNISWAP_V3_FACTORY = 0x4B2ab38DBF28D31D467aA8993f6c2585981D6804;
    address internal constant UNISWAP_V4_POOL_MANAGER = 0x360E68faCcca8cA495c1B759Fd9EEe466db9FB32;
    address internal constant UNISWAP_V4_POSITION_MANAGER = 0xcF1EAFC6928dC385A342E7C6491d371d2871458b;
    address internal constant UNISWAP_V4_UNIVERSAL_ROUTER = 0xDa00aE15d3A71466517129255255db7c0c0956d3;
    address internal constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;

    // Live-verified X Layer 196 Official OKX Wallet / OKX DEX Uniswap V4 Adapter & Routers
    // (empirically observed on X Layer 196 Uniswap V4 PoolManager Swap logs)
    address internal constant OKX_DEX_V4_ADAPTER = 0xBb8Ca112Ec75dB02F9efEc50593f99b7c4a74f3e;
    address internal constant OKX_DEX_ROUTER_V1 = 0x7c5bEE2a8091C3ef39072f64F18Fac913060AEaF;
    address internal constant OKX_DEX_ROUTER_V2 = 0x69C236E021F5775B0D0328ded5EaC708E3B869DF;

    // Aave V3 on X Layer Mainnet
    address internal constant AAVE_V3_POOL = 0xE3F3Caefdd7180F884c01E57f65Df979Af84f116;
    address internal constant AAVE_V3_DATA_PROVIDER = 0x6C505C31714f14e8af2A03633EB2Cdfb4959138F;

    // Official Mainstream Public Chain & Official Stablecoin Tokens on X Layer
    address internal constant WOKB = 0xe538905cf8410324e03A5A23C1c177a474D59b2b;
    address internal constant USDG = 0x4ae46a509F6b1D9056937BA4500cb143933D2dc8;
    address internal constant USDC = 0xB6CEceAB302E2E4948951eE7843FC24E92933061;
    address internal constant USDT0 = 0x779Ded0c9e1022225f8E0630b35a9b54bE713736;
    address internal constant XBTC = 0xb7C00000bcDEeF966b20B3D884B98E64d2b06b4f;
    address internal constant XETH = 0xE7B000003A45145decf8a28FC755aD5eC5EA025A;
    address internal constant XSOL = 0x505000008DE8748DBd4422ff4687a4FC9bEba15b;

    // Official Mainstream Uniswap V3 Pools (all verified factory == UNISWAP_V3_FACTORY)
    address internal constant POOL_WOKB_OFFICIAL = 0x9f73888Fb725A3409548BC8d2e42365AC063E148;
    address internal constant POOL_USDG_USDC_OFFICIAL = 0xbB9a35F790EA6eA9763b99e885f33BCF95860d40;
    address internal constant POOL_USDG_USDT0_OFFICIAL = 0x0cBe0dBE1400e57f371a38BD3b9bC80F7C3676dA;
    address internal constant POOL_XBTC_USDG_OFFICIAL = 0x520F8c07A529FFb5230e76bCb8EA553D664e5b76;
    address internal constant POOL_XETH_USDG_OFFICIAL = 0x6E18CEbFb9C5BBcf127b97a6daB026E941FfF6D5;
    address internal constant POOL_XSOL_USDG_OFFICIAL = 0x1284d2df2bF7DaC317D219d055Bd16F8259E06Df;

    // Official X Layer Stock Tokens (Wrapped xStocks, all 18 dec, verified on-chain)
    address internal constant WSPYX = 0xE7E553Cd128F0011777323A0b44a7b96EA1CB540;
    address internal constant WQQQX = 0x4C1AE29c159838fC1b224636E28E086EB69101f7;
    address internal constant WTSLAX = 0xc3FdBe3A68EE5dE461D30415a8165cf9Aefe1171;
    address internal constant WSPCXX = 0x8e2eeD8b8B5E13Ea7BF38e50d7821d2C57309072;
    address internal constant WNVDAX = 0xa8ddb5Cd96b5222AFe198316E9A57CAA642850D5;
    address internal constant WCRCLX = 0xb11134F14d5B94DB60d4599DfdC3bF1bbA2150e8;
    address internal constant WGOOGLX = 0xf8c5308F80E459bb53d9EbE689854d9cBb2Caa6f;
    address internal constant WMSFTX = 0x166Fbe68274b6a47e025F4ba17388c539f1fa1d0;
    address internal constant WMSTRX = 0x30987adF0B11dc698438a99BA04ec3a1AB2c7EaB;
    address internal constant WMETAX = 0xe840946FfEBCd66B7C4E95095effaFaDfa0D0e56;
    address internal constant WTCENTX = 0x41333Df9E7639188BBfca5522dC4844398Af9f9E;
    address internal constant WBRKBX = 0xC3A8D2e18D33e0800F84cb4ca6529D18fAd225df;
    address internal constant WANTX = 0xabec6AeAb037b77c09a2a99264F9C81a35B02649;
    address internal constant WBABAX = 0x74dbAec9d7e382F7f761AB4fAd49cE1eBb2bad7b;

    // Official Stock Token Uniswap V3 Pools (all verified factory == UNISWAP_V3_FACTORY, fee 500)
    address internal constant POOL_WSPYX_OFFICIAL = 0x07c40850D14064D20eB0AfDEf9574675392f2c11;
    address internal constant POOL_WQQQX_OFFICIAL = 0x2Bd90724ffc80ba22Ec7Af8CFd2B4b51Ff395b04;
    address internal constant POOL_WTSLAX_OFFICIAL = 0x6A58944EEd3d2074E137Eb4e94b302FE4AF247a6;
    address internal constant POOL_WSPCXX_OFFICIAL = 0x535AabfAF9A6Fbc1A04317b98885706dc6Bf1650;
    address internal constant POOL_WNVDAX_OFFICIAL = 0x2a2B11730C2b6d99a58034A869dd810D7300a7b2;
    address internal constant POOL_WCRCLX_OFFICIAL = 0x5A87091008124f5C879844905B7F9A1Cd315Faf1;
    address internal constant POOL_WGOOGLX_OFFICIAL = 0x091F2AbEb246fC3A186457Af9e3aaaB3C78E6832;
    address internal constant POOL_WMSFTX_OFFICIAL = 0x66187278490a70A8aC26a6E159EB045F82DbFb57;
    address internal constant POOL_WMSTRX_OFFICIAL = 0xe08a6B107981d8a94eE9cEA32dD297aEF2d810e8;
    address internal constant POOL_WMETAX_OFFICIAL = 0xfAD9e3C7550768fd4f34Bc9CEFD365CC193C0fB0;
    address internal constant POOL_WTCENTX_OFFICIAL = 0xC89d8b547ceA7CdeAa7474E7a90B6baD01fE992f;
    address internal constant POOL_WBRKBX_OFFICIAL = 0x34Fa7515d3364648F558aa876F73feC12e2bA507;
    address internal constant POOL_WANTX_OFFICIAL = 0x9FF5c94DE25f60ad26Dd2448349829F38889A543;
    address internal constant POOL_WBABAX_OFFICIAL = 0xfAFD2be2Afec33CAf506e5870397683945D66b14;

    // X Layer Native Post-Quantum Signature Verification Precompiles (live-verified on X Layer Mainnet 196)
    // FIPS 204 (ML-DSA-65): 1952B pk || 3309B sig || 32B msg = 5293B
    address internal constant PRECOMPILE_ML_DSA_65 = 0x786C617965720000000000000000000000000100;
    // FIPS 205 (SLH-DSA-SHA2-128s): 32B pk || 32B msg || 7856B sig = 7920B
    address internal constant PRECOMPILE_SLH_DSA = 0x786C617965720000000000000000000000000101;

    // Uniswap V4 graduation defaults (1% fee tier, tickSpacing 200, full-range)
    uint24 internal constant V4_GRADUATION_FEE = 0;
    int24 internal constant V4_TICK_SPACING = 200;
    int24 internal constant V4_FULL_RANGE_TICK_LOWER = -887200;
    int24 internal constant V4_FULL_RANGE_TICK_UPPER = 887200;
    uint160 internal constant SQRT_PRICE_TICK_MIN_200 = 4310618292;
    uint160 internal constant SQRT_PRICE_TICK_MAX_200 = 1456195216270955103206513029158776779468408838535;
    uint160 internal constant MIN_SQRT_PRICE_PLUS_ONE = 4295128740;
    uint160 internal constant MAX_SQRT_PRICE_MINUS_ONE = 1461446703485210103287273052203988822378723970341;

    // Calibrated per-asset default graduation targets (~$7,400 USD -> exact 16x curve to ~$37,000 FDV)
    uint256 internal constant DEFAULT_OKB_GRADUATION_TARGET = 85 ether;
    uint256 internal constant DEFAULT_STABLE_GRADUATION_TARGET = 7_400 * 1e6;
    uint256 internal constant DEFAULT_XBTC_GRADUATION_TARGET = 8_500_000; // 0.085 xBTC (8 dec)
    uint256 internal constant DEFAULT_XETH_GRADUATION_TARGET = 3.6 ether;
    uint256 internal constant DEFAULT_XSOL_GRADUATION_TARGET = 55 * 1e9;  // 55 xSOL (9 dec)
    uint256 internal constant DEFAULT_WSPYX_GRADUATION_TARGET = 12 ether;
    uint256 internal constant DEFAULT_WQQQX_GRADUATION_TARGET = 12 ether;
    uint256 internal constant DEFAULT_WNVDAX_GRADUATION_TARGET = 52 ether;
    uint256 internal constant DEFAULT_WTSLAX_GRADUATION_TARGET = 22 ether;
    uint256 internal constant DEFAULT_WSPCXX_GRADUATION_TARGET = 40 ether;
    uint256 internal constant DEFAULT_WCRCLX_GRADUATION_TARGET = 74 ether;
    uint256 internal constant DEFAULT_WGOOGLX_GRADUATION_TARGET = 40 ether;
    uint256 internal constant DEFAULT_WMSFTX_GRADUATION_TARGET = 18 ether;
    uint256 internal constant DEFAULT_WMSTRX_GRADUATION_TARGET = 24 ether;
    uint256 internal constant DEFAULT_WMETAX_GRADUATION_TARGET = 13 ether;
    uint256 internal constant DEFAULT_WTCENTX_GRADUATION_TARGET = 125 ether;
    uint256 internal constant DEFAULT_WBRKBX_GRADUATION_TARGET = 16 ether;
    uint256 internal constant DEFAULT_WANTX_GRADUATION_TARGET = 74 ether;
    uint256 internal constant DEFAULT_WBABAX_GRADUATION_TARGET = 74 ether;
    uint256 internal constant DEFAULT_STOCK_GRADUATION_TARGET = 30 ether;
}
