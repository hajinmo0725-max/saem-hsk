// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.24;

import {Script, console2} from "forge-std/Script.sol";
import {StdCheats} from "forge-std/StdCheats.sol";
import {MockERC20} from "../../test/mocks/MockERC20.sol";
import {TickMath} from "../../src/libraries/uniswap/TickMath.sol";
import {IFactoryT, IPoolT, INpmT} from "../../test/helpers/V3Fixture.sol";

/// @notice Local chain only: real Uniswap V3 from npm artifacts plus two mock tokens, shaped like
///         the mainnet pool. Used to run the agent end to end against anvil.
contract LocalFixture is Script, StdCheats {
    function run() external {
        uint256 key = vm.envUint("DEPLOYER_KEY");
        address me = vm.addr(key);
        vm.startBroadcast(key);

        address factory = deployCode("node_modules/@uniswap/v3-core/artifacts/contracts/UniswapV3Factory.sol/UniswapV3Factory.json");
        MockERC20 wrapped = new MockERC20("Wrapped Native", "WNATIVE", 18);
        address npm = deployCode(
            "node_modules/@uniswap/v3-periphery/artifacts/contracts/NonfungiblePositionManager.sol/NonfungiblePositionManager.json",
            abi.encode(factory, address(wrapped), address(0))
        );
        address router = deployCode(
            "node_modules/@uniswap/swap-router-contracts/artifacts/contracts/SwapRouter02.sol/SwapRouter02.json",
            abi.encode(address(0), factory, npm, address(wrapped))
        );
        // The asset must sort below the base token, as WHSK does below USDT on mainnet. Contract
        // addresses follow from the deployer's nonce, so pick the deployment order up front.
        uint64 nonce = vm.getNonce(me);
        MockERC20 asset;
        MockERC20 base;
        if (vm.computeCreateAddress(me, nonce) < vm.computeCreateAddress(me, nonce + 1)) {
            asset = new MockERC20("Wrapped HSK", "WHSK", 18);
            base = new MockERC20("Tether USD", "USDT", 6);
        } else {
            base = new MockERC20("Tether USD", "USDT", 6);
            asset = new MockERC20("Wrapped HSK", "WHSK", 18);
        }
        require(address(asset) < address(base), "token order");

        address pool = IFactoryT(factory).createPool(address(asset), address(base), 3000);
        IPoolT(pool).initialize(TickMath.getSqrtRatioAtTick(-301_560));
        IPoolT(pool).increaseObservationCardinalityNext(240);

        asset.mint(me, 105_200_000e18);
        base.mint(me, 100_420_000e6);
        asset.approve(npm, type(uint256).max);
        base.approve(npm, type(uint256).max);
        asset.approve(router, type(uint256).max);
        base.approve(router, type(uint256).max);
        INpmT(npm).mint(
            INpmT.MintParams(address(asset), address(base), 3000, -887_220, 887_220, 5_200_000e18, 420_000e6, 0, 0, me, block.timestamp + 1 hours)
        );
        vm.stopBroadcast();

        console2.log("POOL", pool);
        console2.log("ROUTER", router);
        console2.log("NPM", npm);
        console2.log("ASSET", address(asset));
        console2.log("BASE_TOKEN", address(base));
    }
}
