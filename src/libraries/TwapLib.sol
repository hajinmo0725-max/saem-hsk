// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.24;

import {IUniswapV3PoolMinimal} from "../interfaces/IUniswapV3PoolMinimal.sol";
import {TickMath} from "./uniswap/TickMath.sol";
import {FullMath} from "./uniswap/FullMath.sol";

/// @notice Pool price reads used by the vault. The time-weighted tick comes from the pool's own
///         observation buffer, so no external oracle is involved.
library TwapLib {
    error ZeroWindow();
    error Slot0Failed();

    /// @notice Arithmetic mean tick over the last `window` seconds, rounded toward negative infinity.
    /// @dev Reverts (inside the pool) when the buffer does not reach back `window` seconds.
    function meanTick(address pool, uint32 window) internal view returns (int24 tick) {
        if (window == 0) revert ZeroWindow();
        uint32[] memory ago = new uint32[](2);
        ago[0] = window;
        ago[1] = 0;
        (int56[] memory cumulative,) = IUniswapV3PoolMinimal(pool).observe(ago);
        int56 delta = cumulative[1] - cumulative[0];
        int56 span = int56(uint56(window));
        tick = int24(delta / span);
        if (delta < 0 && (delta % span != 0)) tick--;
    }

    /// @notice The pool's current tick, read without assuming the layout of slot0's trailing fields.
    function spotTick(address pool) internal view returns (int24 tick) {
        (bool ok, bytes memory ret) = pool.staticcall(abi.encodeWithSelector(0x3850c7bd)); // slot0()
        if (!ok || ret.length < 64) revert Slot0Failed();
        (, tick) = abi.decode(ret, (uint160, int24));
    }

    /// @notice Amount of the other token that `amountIn` is worth at `tick`, before fees.
    /// @param inIsToken0 True when `amountIn` is denominated in the pool's token0.
    function quoteAtTick(int24 tick, uint256 amountIn, bool inIsToken0) internal pure returns (uint256 amountOut) {
        uint160 sqrtRatioX96 = TickMath.getSqrtRatioAtTick(tick);
        if (sqrtRatioX96 <= type(uint128).max) {
            uint256 ratioX192 = uint256(sqrtRatioX96) * sqrtRatioX96;
            amountOut = inIsToken0
                ? FullMath.mulDiv(ratioX192, amountIn, 1 << 192)
                : FullMath.mulDiv(1 << 192, amountIn, ratioX192);
        } else {
            uint256 ratioX128 = FullMath.mulDiv(sqrtRatioX96, sqrtRatioX96, 1 << 64);
            amountOut = inIsToken0
                ? FullMath.mulDiv(ratioX128, amountIn, 1 << 128)
                : FullMath.mulDiv(1 << 128, amountIn, ratioX128);
        }
    }
}
