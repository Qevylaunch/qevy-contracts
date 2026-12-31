// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {XLayerConstants} from "./XLayerConstants.sol";

/// @title V4MathLib
/// @notice Overflow-safe 512-bit MulDiv, integer sqrt, Uniswap V4 sqrtPriceX96 encoding,
///         and full-range liquidity calculation for atomic bonding-curve graduation.
library V4MathLib {
    uint256 internal constant Q96 = 0x1000000000000000000000000;

    error MathOverflow();
    error DivisionByZero();

    /// @notice Calculates floor(a * b / denominator) with full 512-bit intermediate precision.
    function mulDiv(uint256 a, uint256 b, uint256 denominator) internal pure returns (uint256 result) {
        if (denominator == 0) revert DivisionByZero();
        unchecked {
            uint256 prod0;
            uint256 prod1;
            assembly {
                let mm := mulmod(a, b, not(0))
                prod0 := mul(a, b)
                prod1 := sub(sub(mm, prod0), lt(mm, prod0))
            }
            if (prod1 == 0) {
                assembly {
                    result := div(prod0, denominator)
                }
                return result;
            }
            if (denominator <= prod1) revert MathOverflow();

            uint256 remainder;
            assembly {
                remainder := mulmod(a, b, denominator)
                prod1 := sub(prod1, gt(remainder, prod0))
                prod0 := sub(prod0, remainder)
            }

            uint256 twos = denominator & (~denominator + 1);
            assembly {
                denominator := div(denominator, twos)
                prod0 := div(prod0, twos)
                twos := add(div(sub(0, twos), twos), 1)
            }
            prod0 |= prod1 * twos;

            uint256 inv = (3 * denominator) ^ 2;
            inv *= 2 - denominator * inv;
            inv *= 2 - denominator * inv;
            inv *= 2 - denominator * inv;
            inv *= 2 - denominator * inv;
            inv *= 2 - denominator * inv;
            inv *= 2 - denominator * inv;

            result = prod0 * inv;
            return result;
        }
    }

    /// @notice Floor square root of a 256-bit unsigned integer.
    function sqrt(uint256 x) internal pure returns (uint256 y) {
        if (x == 0) return 0;
        uint256 z = (x + 1) >> 1;
        y = x;
        while (z < y) {
            y = z;
            z = (x / z + z) >> 1;
        }
    }

    /// @notice Encodes sqrt(amount1 / amount0) * 2^96 without overflowing for extreme decimal ratios.
    function encodeSqrtPriceX96(uint256 amount1, uint256 amount0) internal pure returns (uint160 sqrtPriceX96) {
        if (amount0 == 0 || amount1 == 0) revert DivisionByZero();

        uint256 q;
        if (amount1 / amount0 < (uint256(1) << 63)) {
            uint256 ratioX192 = mulDiv(amount1, uint256(1) << 192, amount0);
            q = sqrt(ratioX192);
        } else if (amount1 / amount0 < (uint256(1) << 127)) {
            uint256 ratioX128 = mulDiv(amount1, uint256(1) << 128, amount0);
            q = sqrt(ratioX128) << 32;
        } else {
            uint256 ratioX64 = mulDiv(amount1, uint256(1) << 64, amount0);
            q = sqrt(ratioX64) << 64;
        }

        if (q < XLayerConstants.MIN_SQRT_PRICE_PLUS_ONE) {
            q = XLayerConstants.MIN_SQRT_PRICE_PLUS_ONE;
        } else if (q > XLayerConstants.MAX_SQRT_PRICE_MINUS_ONE) {
            q = XLayerConstants.MAX_SQRT_PRICE_MINUS_ONE;
        }
        sqrtPriceX96 = uint160(q);
    }

    /// @notice Computes conservative full-range [-887200, 887200] liquidity L fitting strictly within (amount0, amount1).
    function getFullRangeLiquidity(uint160 sqrtPriceX96, uint256 amount0, uint256 amount1)
        internal
        pure
        returns (uint128 liquidity)
    {
        uint160 sqrtA = XLayerConstants.SQRT_PRICE_TICK_MIN_200;
        uint160 sqrtB = XLayerConstants.SQRT_PRICE_TICK_MAX_200;

        uint256 liq;
        if (sqrtPriceX96 <= sqrtA) {
            uint256 inter = mulDiv(sqrtA, sqrtB, Q96);
            liq = mulDiv(amount0, inter, sqrtB - sqrtA);
        } else if (sqrtPriceX96 < sqrtB) {
            uint256 inter = mulDiv(sqrtPriceX96, sqrtB, Q96);
            uint256 liq0 = mulDiv(amount0, inter, sqrtB - sqrtPriceX96);
            uint256 liq1 = mulDiv(amount1, Q96, sqrtPriceX96 - sqrtA);
            liq = liq0 < liq1 ? liq0 : liq1;
        } else {
            liq = mulDiv(amount1, Q96, sqrtB - sqrtA);
        }

        // Guard against 1-wei upward rounding in PoolManager SqrtPriceMath delta calculations.
        if (liq > 1000) {
            liq = (liq * 999999) / 1000000;
        } else if (liq > 1) {
            liq -= 1;
        }
        if (liq > type(uint128).max) {
            liq = type(uint128).max;
        }
        liquidity = uint128(liq);
    }

    /// @notice Exact Uniswap V3/V4 TickMath.getSqrtPriceAtTick(int24 tick).
    function getSqrtPriceAtTick(int24 tick) internal pure returns (uint160 sqrtPriceX96) {
        unchecked {
            uint256 absTick = tick < 0 ? uint256(-int256(tick)) : uint256(int256(tick));
            if (absTick > 887272) revert MathOverflow();

            uint256 ratio =
                absTick & 0x1 != 0 ? 0xfffcb933bd6fad37aa2d162d1a594001 : 0x100000000000000000000000000000000;
            if (absTick & 0x2 != 0) ratio = (ratio * 0xfff97272373d413259a46990580e213a) >> 128;
            if (absTick & 0x4 != 0) ratio = (ratio * 0xfff2e50f5f656932ef12357cf3c7fdcc) >> 128;
            if (absTick & 0x8 != 0) ratio = (ratio * 0xffe5caca7e10e4e61c3624eaa0941cd0) >> 128;
            if (absTick & 0x10 != 0) ratio = (ratio * 0xffcb9843d60f6159c9db58835c926644) >> 128;
            if (absTick & 0x20 != 0) ratio = (ratio * 0xff973b41fa98c081472e6896dfb254c0) >> 128;
            if (absTick & 0x40 != 0) ratio = (ratio * 0xff2ea16466c96a3843ec78b326b52861) >> 128;
            if (absTick & 0x80 != 0) ratio = (ratio * 0xfe5dee046a99a2a811c461f1969c3053) >> 128;
            if (absTick & 0x100 != 0) ratio = (ratio * 0xfcbe86c7900a88aedcffc83b479aa3a4) >> 128;
            if (absTick & 0x200 != 0) ratio = (ratio * 0xf987a7253ac413176f2b074cf7815e54) >> 128;
            if (absTick & 0x400 != 0) ratio = (ratio * 0xf3392b0822b70005940c7a398e4b70f3) >> 128;
            if (absTick & 0x800 != 0) ratio = (ratio * 0xe7159475a2c29b7443b29c7fa6e889d9) >> 128;
            if (absTick & 0x1000 != 0) ratio = (ratio * 0xd097f3bdfd2022b8845ad8f792aa5825) >> 128;
            if (absTick & 0x2000 != 0) ratio = (ratio * 0xa9f746462d870fdf8a65dc1f90e061e5) >> 128;
            if (absTick & 0x4000 != 0) ratio = (ratio * 0x70d869a156d2a1b890bb3df62baf32f7) >> 128;
            if (absTick & 0x8000 != 0) ratio = (ratio * 0x31be135f97d08fd981231505542fcfa6) >> 128;
            if (absTick & 0x10000 != 0) ratio = (ratio * 0x9aa508b5b7a84e1c677de54f3e99bc9) >> 128;
            if (absTick & 0x20000 != 0) ratio = (ratio * 0x5d6af8dedb81196699c329225ee604) >> 128;
            if (absTick & 0x40000 != 0) ratio = (ratio * 0x2216e584f5fa1ea926041bedfe98) >> 128;
            if (absTick & 0x80000 != 0) ratio = (ratio * 0x48a170391f7dc42444e8fa2) >> 128;

            if (tick > 0) ratio = type(uint256).max / ratio;
            sqrtPriceX96 = uint160((ratio >> 32) + (ratio % (1 << 32) == 0 ? 0 : 1));
        }
    }

    /// @notice Binary-search exact tick aligned to `tickSpacing = 200` for any `sqrtPriceX96`.
    function getAlignedTick200(uint160 targetSqrtPriceX96, bool roundUp) internal pure returns (int24 alignedTick) {
        int24 lo = -4436; // -887200 / 200
        int24 hi = 4436;  //  887200 / 200
        while (lo < hi) {
            int24 mid = (lo + hi + 1) >> 1;
            if (getSqrtPriceAtTick(mid * 200) <= targetSqrtPriceX96) {
                lo = mid;
            } else {
                hi = mid - 1;
            }
        }
        int24 res = lo * 200;
        if (roundUp && getSqrtPriceAtTick(res) < targetSqrtPriceX96 && res < XLayerConstants.V4_FULL_RANGE_TICK_UPPER) {
            res += 200;
        }
        return res;
    }

    /// @notice Computes Block-0 single-sided Uniswap V4 launch position (0 upfront quote required,
    ///         100% token supply placed cleanly on the token-only side of opening price, active LIQUIDITY > 0).
    function computeSingleSidedLaunchMath(uint256 graduationTarget, uint256 totalSupply, bool tokenIsCurrency0)
        internal
        pure
        returns (uint160 sqrtPriceX96, int24 tickLower, int24 tickUpper, uint128 liquidity)
    {
        if (graduationTarget == 0 || totalSupply == 0) revert DivisionByZero();

        uint256 liq;
        if (tokenIsCurrency0) {
            // currency0 = token, currency1 = quote -> P = quote / token = graduationTarget / (3 * totalSupply)
            uint160 rawSqrt = encodeSqrtPriceX96(graduationTarget, totalSupply * 3);
            tickLower = getAlignedTick200(rawSqrt, false);
            if (tickLower >= XLayerConstants.V4_FULL_RANGE_TICK_UPPER - 200) {
                tickLower = XLayerConstants.V4_FULL_RANGE_TICK_UPPER - 200;
            }
            tickUpper = XLayerConstants.V4_FULL_RANGE_TICK_UPPER;
            sqrtPriceX96 = getSqrtPriceAtTick(tickLower);

            uint160 sqrtB = XLayerConstants.SQRT_PRICE_TICK_MAX_200;
            uint256 inter = mulDiv(sqrtPriceX96, sqrtB, Q96);
            liq = mulDiv(totalSupply, inter, sqrtB - sqrtPriceX96);
        } else {
            // currency0 = quote, currency1 = token -> P = token / quote = (3 * totalSupply) / graduationTarget
            uint160 rawSqrt = encodeSqrtPriceX96(totalSupply * 3, graduationTarget);
            tickUpper = getAlignedTick200(rawSqrt, true);
            if (tickUpper <= XLayerConstants.V4_FULL_RANGE_TICK_LOWER + 200) {
                tickUpper = XLayerConstants.V4_FULL_RANGE_TICK_LOWER + 200;
            }
            tickLower = XLayerConstants.V4_FULL_RANGE_TICK_LOWER;
            sqrtPriceX96 = getSqrtPriceAtTick(tickUpper);

            uint160 sqrtA = XLayerConstants.SQRT_PRICE_TICK_MIN_200;
            liq = mulDiv(totalSupply, Q96, sqrtPriceX96 - sqrtA);
        }

        if (liq > 1000) {
            liq = (liq * 999999) / 1000000;
        } else if (liq > 1) {
            liq -= 1;
        }
        if (liq > type(uint128).max) {
            liq = type(uint128).max;
        }
        liquidity = uint128(liq);
    }
}
