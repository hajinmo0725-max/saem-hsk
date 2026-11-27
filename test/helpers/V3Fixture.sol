// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {MockERC20} from "../mocks/MockERC20.sol";
import {TickMath} from "../../src/libraries/uniswap/TickMath.sol";
import {ISwapRouter02Minimal} from "../../src/interfaces/ISwapRouter02Minimal.sol";

interface IFactoryT {
    function createPool(address tokenA, address tokenB, uint24 fee) external returns (address pool);
}

interface IPoolT {
    function initialize(uint160 sqrtPriceX96) external;
    function increaseObservationCardinalityNext(uint16 next) external;
    function slot0() external view returns (uint160, int24, uint16, uint16, uint16, uint8, bool);
    function liquidity() external view returns (uint128);
}

interface INpmT {
    struct MintParams {
        address token0;
        address token1;
        uint24 fee;
        int24 tickLower;
        int24 tickUpper;
        uint256 amount0Desired;
        uint256 amount1Desired;
        uint256 amount0Min;
        uint256 amount1Min;
        address recipient;
        uint256 deadline;
    }

    function mint(MintParams calldata params)
        external
        payable
        returns (uint256 tokenId, uint128 liquidity, uint256 amount0, uint256 amount1);
}

/// @notice Deploys the real Uniswap V3 factory, position manager and SwapRouter02 from the
///         bytecode published in the official npm packages, then creates a pool shaped like
///         the HSKSwap WHSK/USDT 0.3% pool: an 18-decimal asset as token0, a 6-decimal base as
///         token1, about 0.08 base per asset, and one full-range position.
abstract contract V3Fixture is Test {
    uint24 internal constant FEE = 3000;
    int24 internal constant INIT_TICK = -301_560;
    int24 internal constant MIN_USABLE_TICK = -887_220;
    int24 internal constant MAX_USABLE_TICK = 887_220;

    address internal factory;
    address internal npm;
    address internal router;
    address internal pool;
    MockERC20 internal asset; // token0, 18 decimals
    MockERC20 internal base; // token1, 6 decimals

    address internal lp = makeAddr("lp");
    address internal trader = makeAddr("trader");

    function _deployV3() internal {
        vm.warp(1_800_000_000);
        factory = deployCode("node_modules/@uniswap/v3-core/artifacts/contracts/UniswapV3Factory.sol/UniswapV3Factory.json");
        MockERC20 wrapped = new MockERC20("Wrapped Native", "WNATIVE", 18);
        npm = deployCode(
            "node_modules/@uniswap/v3-periphery/artifacts/contracts/NonfungiblePositionManager.sol/NonfungiblePositionManager.json",
            abi.encode(factory, address(wrapped), address(0))
        );
        router = deployCode(
            "node_modules/@uniswap/swap-router-contracts/artifacts/contracts/SwapRouter02.sol/SwapRouter02.json",
            abi.encode(address(0), factory, npm, address(wrapped))
        );

        asset = new MockERC20("Wrapped HSK", "WHSK", 18);
        base = new MockERC20("Tether USD", "USDT", 6);
        while (address(base) < address(asset)) base = new MockERC20("Tether USD", "USDT", 6);

        pool = IFactoryT(factory).createPool(address(asset), address(base), FEE);
        IPoolT(pool).initialize(TickMath.getSqrtRatioAtTick(INIT_TICK));
        IPoolT(pool).increaseObservationCardinalityNext(300);

        asset.mint(lp, 5_200_000e18);
        base.mint(lp, 420_000e6);
        vm.startPrank(lp);
        asset.approve(npm, type(uint256).max);
        base.approve(npm, type(uint256).max);
        INpmT(npm).mint(
            INpmT.MintParams({
                token0: address(asset),
                token1: address(base),
                fee: FEE,
                tickLower: MIN_USABLE_TICK,
                tickUpper: MAX_USABLE_TICK,
                amount0Desired: 5_200_000e18,
                amount1Desired: 420_000e6,
                amount0Min: 0,
                amount1Min: 0,
                recipient: lp,
                deadline: block.timestamp
            })
        );
        vm.stopPrank();

        asset.mint(trader, 100_000_000e18);
        base.mint(trader, 100_000_000e6);
        vm.startPrank(trader);
        asset.approve(router, type(uint256).max);
        base.approve(router, type(uint256).max);
        vm.stopPrank();

        _seedOracle();
    }

    /// @dev Trader buys the asset with base: asset price (and the tick) goes up.
    function _buy(uint256 baseIn) internal returns (uint256 out) {
        vm.prank(trader);
        out = ISwapRouter02Minimal(router).exactInputSingle(
            ISwapRouter02Minimal.ExactInputSingleParams(address(base), address(asset), FEE, trader, baseIn, 0, 0)
        );
    }

    /// @dev Trader sells the asset for base: asset price (and the tick) goes down.
    function _sell(uint256 assetIn) internal returns (uint256 out) {
        vm.prank(trader);
        out = ISwapRouter02Minimal(router).exactInputSingle(
            ISwapRouter02Minimal.ExactInputSingleParams(address(asset), address(base), FEE, trader, assetIn, 0, 0)
        );
    }

    function _skip(uint256 secs) internal {
        vm.warp(block.timestamp + secs);
        vm.roll(block.number + secs / 2);
    }

    function _spotTick() internal view returns (int24 tick) {
        (, tick,,,,,) = IPoolT(pool).slot0();
    }

    /// @dev Writes a few observations so that TWAP windows of up to an hour can be read.
    function _seedOracle() internal {
        for (uint256 i; i < 8; ++i) {
            _skip(900);
            _buy(1e6);
            _skip(900);
            _sell(12e18);
        }
        _skip(900);
    }
}
