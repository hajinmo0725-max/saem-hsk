// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {RangeVault} from "../../src/RangeVault.sol";
import {Deploy} from "../../script/Deploy.s.sol";
import {TwapLib} from "../../src/libraries/TwapLib.sol";
import {IERC20Minimal} from "../../src/interfaces/IERC20Minimal.sol";
import {ISwapRouter02Minimal} from "../../src/interfaces/ISwapRouter02Minimal.sol";

/// @notice Runs the vault against the real HSKSwap contracts on a fork of HSK Chain mainnet.
/// @dev Skipped unless the test run forks chain 177:
///      forge test --match-path "test/fork/*" --fork-url https://mainnet.hsk.xyz -vv
contract MainnetForkTest is Test {
    address internal constant POOL = 0x4ff515761864e7838B0AdB8b5b2B8B7A068905dC;
    address internal constant ROUTER = 0x2c16f75b95Cf1390c328aB70e2CEE7f4b80bD8F3;
    address internal constant NPM = 0xDF0A9b833Db0E4CeEa103A4408f3B68e7FC0cad5;
    address internal constant USDT = 0xF1B50eD67A9e2CC94Ad3c477779E2d4cBfFf9029;
    address internal constant WHSK = 0xB210D2120d57b758EE163cFfb43e73728c471Cf1;

    RangeVault internal vault;
    address internal owner = makeAddr("owner");
    address internal agent = makeAddr("agent");
    address internal trader = makeAddr("trader");

    function _take(address token, address to, uint256 amount) internal {
        vm.prank(POOL); // the pool holds plenty of both tokens; borrow some for the test
        (bool ok,) = token.call(abi.encodeWithSignature("transfer(address,uint256)", to, amount));
        require(ok, "funding failed");
    }

    function _approve(address token, address spender) internal {
        (bool ok,) = token.call(abi.encodeWithSignature("approve(address,uint256)", spender, type(uint256).max));
        require(ok, "approve failed");
    }

    function setUp() public {
        if (block.chainid != 177) return;
        Deploy d = new Deploy();
        vault = new RangeVault(owner, agent, POOL, ROUTER, NPM, USDT, 50e6, d.defaultPolicy(50e6));
        _take(USDT, address(vault), 40e6);
        _take(USDT, trader, 2_000e6);
        _take(WHSK, trader, 25_000e18);
        vm.startPrank(trader);
        _approve(USDT, ROUTER);
        _approve(WHSK, ROUTER);
        vm.stopPrank();
    }

    function test_fork_rangeLifecycleAgainstRealPool() public {
        if (block.chainid != 177) {
            vm.skip(true);
            return;
        }
        assertTrue(vault.assetIsToken0());
        assertEq(vault.tickSpacing(), 60);
        assertEq(vault.nav(), 40e6);

        // Buy half the inventory as the asset, through the real router.
        int24 twap = TwapLib.meanTick(POOL, 600);
        uint256 minOut = (TwapLib.quoteAtTick(twap, 20e6, false) * 997 / 1000) * 995 / 1000;
        vm.prank(agent);
        uint256 got = vault.rebalanceSwap(true, 20e6, minOut, bytes32("fork"));
        assertGe(got, minOut);

        // Open a range of about +-1.8% around the TWAP through the real position manager.
        int24 mid = (twap / 60) * 60;
        if (twap < 0 && twap % 60 != 0) mid -= 60;
        uint256 a0 = IERC20Minimal(WHSK).balanceOf(address(vault));
        uint256 a1 = IERC20Minimal(USDT).balanceOf(address(vault));
        vm.prank(agent);
        (uint256 tokenId, uint128 liquidity) =
            vault.openRange(RangeVault.RangeOrder(mid - 180, mid + 240, a0, a1, 0, 0), bytes32("fork"));
        assertGt(tokenId, 0);
        assertGt(liquidity, 0);
        assertTrue(vault.inRange());
        assertApproxEqRel(vault.nav(), 39_940_000, 5e15, "value is preserved across the mint, less the swap fee");

        // Other traders trade through the range in both directions.
        vm.startPrank(trader);
        for (uint256 i; i < 3; ++i) {
            ISwapRouter02Minimal(ROUTER).exactInputSingle(
                ISwapRouter02Minimal.ExactInputSingleParams(USDT, WHSK, 3000, trader, 500e6, 0, 0)
            );
            ISwapRouter02Minimal(ROUTER).exactInputSingle(
                ISwapRouter02Minimal.ExactInputSingleParams(WHSK, USDT, 3000, trader, 6_000e18, 0, 0)
            );
        }
        vm.stopPrank();

        vm.prank(agent);
        vault.closeRange(0, 0, bytes32("fork"));
        assertGt(vault.feesCollected0(), 0, "earned WHSK fees on the real pool");
        assertGt(vault.feesCollected1(), 0, "earned USDT fees on the real pool");
        (uint256 id,,,,) = vault.position();
        assertEq(id, 0);

        // The owner can always take everything out.
        vm.startPrank(owner);
        vault.withdraw(USDT, IERC20Minimal(USDT).balanceOf(address(vault)));
        vault.withdraw(WHSK, IERC20Minimal(WHSK).balanceOf(address(vault)));
        vm.stopPrank();
        assertEq(IERC20Minimal(USDT).balanceOf(address(vault)), 0);
        assertGt(IERC20Minimal(USDT).balanceOf(owner), 19e6);
        assertGt(IERC20Minimal(WHSK).balanceOf(owner), 0);
    }
}
