// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.24;

import {Script, console2} from "forge-std/Script.sol";
import {RangeVault} from "../src/RangeVault.sol";
import {IUniswapV3PoolMinimal} from "../src/interfaces/IUniswapV3PoolMinimal.sol";

/// @notice Deploys RangeVault against the HSKSwap WHSK/USDT 0.3% pool on HSK Chain mainnet.
/// @dev Environment:
///        DEPLOYER_KEY   private key that pays for the deployment (required)
///        AGENT_ADDRESS  address allowed to place ranges and rebalance (required)
///        OWNER_ADDRESS  owner of the vault (default: the deployer)
///        HARD_CAP_USDT  immutable ceiling on deployed value, in whole USDT (default 50)
///        POOL, ROUTER, NPM, BASE_TOKEN  override the mainnet addresses, for local runs only
contract Deploy is Script {
    address internal constant MAINNET_POOL = 0x4ff515761864e7838B0AdB8b5b2B8B7A068905dC;
    address internal constant MAINNET_ROUTER = 0x2c16f75b95Cf1390c328aB70e2CEE7f4b80bD8F3;
    address internal constant MAINNET_NPM = 0xDF0A9b833Db0E4CeEa103A4408f3B68e7FC0cad5;
    address internal constant MAINNET_USDT = 0xF1B50eD67A9e2CC94Ad3c477779E2d4cBfFf9029;
    uint256 internal constant HSK_MAINNET = 177;

    function run() external returns (RangeVault vault) {
        uint256 key = vm.envUint("DEPLOYER_KEY");
        address agent = vm.envAddress("AGENT_ADDRESS");
        address owner = vm.envOr("OWNER_ADDRESS", vm.addr(key));
        address pool = vm.envOr("POOL", MAINNET_POOL);
        address router = vm.envOr("ROUTER", MAINNET_ROUTER);
        address npm = vm.envOr("NPM", MAINNET_NPM);
        address base = vm.envOr("BASE_TOKEN", MAINNET_USDT);
        uint256 hardCap = vm.envOr("HARD_CAP_USDT", uint256(50)) * 1e6;

        require(agent != address(0) && agent != owner, "agent must be a separate address");
        if (pool == MAINNET_POOL) require(block.chainid == HSK_MAINNET, "mainnet addresses on another chain");
        require(IUniswapV3PoolMinimal(pool).fee() == 3000, "unexpected pool fee");

        vm.startBroadcast(key);
        vault = new RangeVault(owner, agent, pool, router, npm, base, hardCap, defaultPolicy(hardCap));
        vm.stopBroadcast();

        console2.log("RangeVault", address(vault));
        console2.log("owner", owner);
        console2.log("agent", agent);
    }

    function defaultPolicy(uint256 hardCap) public pure returns (RangeVault.Policy memory) {
        return RangeVault.Policy({
            twapWindow: 10 minutes,
            minActionInterval: 1 hours,
            minWidthTicks: 120, // about 1.2% from edge to edge
            maxWidthTicks: 4000,
            maxOffsetTicks: 600,
            maxDeviationTicks: 100,
            maxSlippageBps: 100,
            maxDailyLossBps: 500,
            maxDeployBase: hardCap,
            maxSwapBase: hardCap / 2
        });
    }
}
