// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.24;

import {V3Fixture, IPoolT} from "./helpers/V3Fixture.sol";
import {RangeVault} from "../src/RangeVault.sol";
import {TwapLib} from "../src/libraries/TwapLib.sol";
import {INonfungiblePositionManagerMinimal as INpm} from "../src/interfaces/INonfungiblePositionManagerMinimal.sol";

contract RangeVaultTest is V3Fixture {
    RangeVault internal vault;

    address internal owner = makeAddr("owner");
    address internal agent = makeAddr("agent");
    address internal stranger = makeAddr("stranger");

    uint32 internal constant WINDOW = 600;
    uint256 internal constant HARD_CAP = 50e6; // 50 USDT
    uint256 internal constant ASSET_FUNDING = 1_000e18; // about 80 USDT of WHSK
    uint256 internal constant BASE_FUNDING = 80e6;

    function setUp() public {
        _deployV3();
        vault = new RangeVault(owner, agent, pool, router, npm, address(base), HARD_CAP, _policy());
        asset.mint(address(vault), ASSET_FUNDING);
        base.mint(address(vault), BASE_FUNDING);
    }

    function _policy() internal pure returns (RangeVault.Policy memory) {
        return RangeVault.Policy({
            twapWindow: WINDOW,
            minActionInterval: 1800,
            minWidthTicks: 120,
            maxWidthTicks: 4000,
            maxOffsetTicks: 600,
            maxDeviationTicks: 50,
            maxSlippageBps: 100,
            maxDailyLossBps: 500,
            maxDeployBase: HARD_CAP,
            maxSwapBase: 20e6
        });
    }

    // ------------------------------------------------------------- helpers

    function _twap() internal view returns (int24) {
        return TwapLib.meanTick(pool, WINDOW);
    }

    /// @dev Rounds a tick down to the pool's spacing.
    function _floor60(int24 tick) internal pure returns (int24) {
        int24 r = tick % 60;
        if (r < 0) r += 60;
        return tick - r;
    }

    /// @dev A range of roughly +-`half` ticks around the TWAP.
    function _centered(int24 half) internal view returns (int24 lower, int24 upper) {
        int24 mid = _floor60(_twap());
        lower = mid - half;
        upper = mid + half + 60;
    }

    function _open(int24 half) internal returns (uint256 tokenId, uint128 liquidity) {
        (int24 lower, int24 upper) = _centered(half);
        vm.prank(agent);
        (tokenId, liquidity) = vault.openRange(RangeVault.RangeOrder(lower, upper, 250e18, 20e6, 0, 0), bytes32("open"));
    }

    function _churn(uint256 rounds) internal {
        for (uint256 i; i < rounds; ++i) {
            _buy(400e6);
            _skip(60);
            _sell(5_000e18);
            _skip(60);
        }
    }

    // ----------------------------------------------------------------- open

    function test_fixture_matchesMainnetShape() public view {
        assertTrue(vault.assetIsToken0());
        assertEq(vault.tickSpacing(), 60);
        assertEq(vault.poolFee(), 3000);
        assertEq(vault.token0(), address(asset));
        assertEq(vault.token1(), address(base));
    }

    function test_openRange_mintsPositionOwnedByVault() public {
        (uint256 tokenId, uint128 liquidity) = _open(180);
        assertGt(tokenId, 0);
        assertGt(liquidity, 0);
        assertEq(INpm(npm).ownerOf(tokenId), address(vault));
        (uint256 id, uint128 liq, int24 lower, int24 upper,) = vault.position();
        assertEq(id, tokenId);
        assertEq(liq, liquidity);
        assertLt(lower, upper);
        assertTrue(vault.inRange());
        assertEq(asset.allowance(address(vault), npm), 0, "no allowance left behind");
        assertEq(base.allowance(address(vault), npm), 0, "no allowance left behind");
    }

    function test_openRange_addsToPoolDepth() public {
        uint128 before = IPoolT(pool).liquidity();
        (, uint128 liquidity) = _open(180);
        assertEq(IPoolT(pool).liquidity(), before + liquidity, "the range is active at the current price");
    }

    function test_navIsStableAcrossOpen() public {
        uint256 before = vault.nav();
        _open(180);
        uint256 afterOpen = vault.nav();
        // Moving tokens into a range must not change the vault's value (rounding aside).
        assertApproxEqRel(afterOpen, before, 1e14);
    }

    function test_onlyAgentOpens() public {
        (int24 lower, int24 upper) = _centered(180);
        vm.prank(stranger);
        vm.expectRevert(RangeVault.NotAgent.selector);
        vault.openRange(RangeVault.RangeOrder(lower, upper, 250e18, 20e6, 0, 0), bytes32(0));
    }

    function test_onePositionAtATime() public {
        _open(180);
        _skip(1801);
        (int24 lower, int24 upper) = _centered(180);
        vm.prank(agent);
        vm.expectRevert(RangeVault.PositionOpen.selector);
        vault.openRange(RangeVault.RangeOrder(lower, upper, 100e18, 8e6, 0, 0), bytes32(0));
    }

    function test_widthBoundsAreEnforced() public {
        int24 mid = _floor60(_twap());
        vm.startPrank(agent);
        vm.expectRevert(RangeVault.BadRange.selector);
        vault.openRange(RangeVault.RangeOrder(mid, mid + 60, 250e18, 20e6, 0, 0), bytes32(0)); // narrower than 120
        vm.expectRevert(RangeVault.BadRange.selector);
        vault.openRange(RangeVault.RangeOrder(mid - 3000, mid + 3000, 250e18, 20e6, 0, 0), bytes32(0)); // wider than 4000
        vm.expectRevert(RangeVault.BadRange.selector);
        vault.openRange(RangeVault.RangeOrder(mid - 181, mid + 180, 250e18, 20e6, 0, 0), bytes32(0)); // off the tick spacing
        vm.stopPrank();
    }

    function test_rangeCannotBeParkedAwayFromTheMarket() public {
        int24 mid = _floor60(_twap());
        vm.startPrank(agent);
        vm.expectRevert(RangeVault.BadRange.selector);
        vault.openRange(RangeVault.RangeOrder(mid + 1200, mid + 1800, 250e18, 0, 0, 0), bytes32(0));
        vm.expectRevert(RangeVault.BadRange.selector);
        vault.openRange(RangeVault.RangeOrder(mid - 1800, mid - 1200, 0, 20e6, 0, 0), bytes32(0));
        vm.stopPrank();
    }

    function test_singleSidedRangeNearTheMarketIsAllowed() public {
        int24 mid = _floor60(_twap());
        vm.prank(agent);
        (uint256 tokenId,) = vault.openRange(RangeVault.RangeOrder(mid + 120, mid + 480, 250e18, 0, 0, 0), bytes32(0));
        assertGt(tokenId, 0);
        assertFalse(vault.inRange(), "asks sit above the market until the price reaches them");
    }

    function test_deployCapIsEnforced() public {
        (int24 lower, int24 upper) = _centered(180);
        vm.prank(agent);
        vm.expectRevert(RangeVault.OverCap.selector);
        vault.openRange(RangeVault.RangeOrder(lower, upper, 400e18, 30e6, 0, 0), bytes32(0)); // about 62 USDT
    }

    function test_refusesToAddLiquidityAtAPushedSpot() public {
        _buy(6_000e6); // spot jumps about 3%, the TWAP has not caught up
        (int24 lower, int24 upper) = _centered(180);
        vm.prank(agent);
        vm.expectRevert(RangeVault.PriceDeviation.selector);
        vault.openRange(RangeVault.RangeOrder(lower, upper, 250e18, 20e6, 0, 0), bytes32(0));
    }

    function test_cooldownBetweenOpens() public {
        _open(180);
        vm.prank(agent);
        vault.closeRange(0, 0, bytes32(0));
        (int24 lower, int24 upper) = _centered(180);
        vm.prank(agent);
        vm.expectRevert(RangeVault.Cooldown.selector);
        vault.openRange(RangeVault.RangeOrder(lower, upper, 250e18, 20e6, 0, 0), bytes32(0));

        _skip(1801);
        _open(180);
    }

    // ---------------------------------------------------------------- close

    function test_closeRange_returnsPrincipalAndEarnsFees() public {
        uint256 asset0 = asset.balanceOf(address(vault));
        uint256 base0 = base.balanceOf(address(vault));
        (uint256 tokenId,) = _open(180);

        _churn(10); // third-party flow trades through the range in both directions

        vm.prank(agent);
        vault.closeRange(0, 0, bytes32("close"));

        assertGt(vault.feesCollected0(), 0, "earned asset-side fees");
        assertGt(vault.feesCollected1(), 0, "earned base-side fees");
        (uint256 id,,,,) = vault.position();
        assertEq(id, 0);
        vm.expectRevert();
        INpm(npm).ownerOf(tokenId); // the position NFT is burned

        // Everything is back in the vault as idle balances.
        assertGt(asset.balanceOf(address(vault)) + base.balanceOf(address(vault)), 0);
        assertApproxEqRel(vault.nav(), _valueAtTwap(asset0, base0), 2e16);
    }

    function test_makerEarnsWhereATakerWouldPay() public {
        // Same third-party flow, two vaults: one quotes liquidity, one stays idle.
        uint256 idleNav = vault.nav();
        _open(180);
        _churn(10);
        vm.prank(agent);
        vault.closeRange(0, 0, bytes32(0));
        _skip(WINDOW + 60);
        // The flow ended where it started, so the range's inventory is back near its start and
        // the collected fees are the difference.
        uint256 fees = TwapLib.quoteAtTick(_twap(), vault.feesCollected0(), true) + vault.feesCollected1();
        assertGt(fees, 0);
        assertGt(vault.nav() + 1e4, idleNav, "quoting did not cost the vault value on round-trip flow");
    }

    function test_strangerCannotClose() public {
        _open(180);
        vm.prank(stranger);
        vm.expectRevert(RangeVault.NotAgentOrOwner.selector);
        vault.closeRange(0, 0, bytes32(0));
    }

    function test_closeWithoutPositionReverts() public {
        vm.prank(agent);
        vm.expectRevert(RangeVault.NoPosition.selector);
        vault.closeRange(0, 0, bytes32(0));
    }

    function test_ownerCanCloseWhilePausedAndAtAnyPrice() public {
        _open(180);
        vm.prank(owner);
        vault.setPaused(true);
        _buy(20_000e6); // price far from the TWAP
        vm.prank(owner);
        vault.closeRange(0, 0, bytes32(0));
        (uint256 id,,,,) = vault.position();
        assertEq(id, 0);
    }

    // ----------------------------------------------------------------- swap

    function _minOut(bool baseToAsset, uint256 amountIn) internal view returns (uint256) {
        uint256 fair = TwapLib.quoteAtTick(_twap(), amountIn, !baseToAsset);
        return (((fair * 997_000) / 1_000_000) * 9900) / 10_000;
    }

    function test_rebalanceSwap_bothDirections() public {
        uint256 minOut = _minOut(true, 10e6);
        vm.prank(agent);
        uint256 got = vault.rebalanceSwap(true, 10e6, minOut, bytes32(0));
        assertGe(got, minOut);

        minOut = _minOut(false, 100e18);
        vm.prank(agent);
        got = vault.rebalanceSwap(false, 100e18, minOut, bytes32(0));
        assertGe(got, minOut);
        assertEq(base.allowance(address(vault), router), 0);
        assertEq(asset.allowance(address(vault), router), 0);
    }

    function test_rebalanceSwap_capAndFloor() public {
        vm.startPrank(agent);
        vm.expectRevert(RangeVault.OverCap.selector);
        vault.rebalanceSwap(true, 20e6 + 1, 0, bytes32(0));
        vm.expectRevert(RangeVault.OverCap.selector);
        vault.rebalanceSwap(false, 300e18, 0, bytes32(0)); // about 24 USDT of asset

        uint256 floor = _minOut(true, 10e6);
        vm.expectRevert(RangeVault.SlippageFloor.selector);
        vault.rebalanceSwap(true, 10e6, floor - 1, bytes32(0));
        vm.stopPrank();
    }

    function test_rebalanceSwap_refusesPushedSpot() public {
        _sell(80_000e18);
        vm.prank(agent);
        vm.expectRevert(RangeVault.PriceDeviation.selector);
        vault.rebalanceSwap(true, 10e6, 0, bytes32(0));
    }

    // ------------------------------------------------------------ risk rules

    function test_dailyLossBlocksNewRisk() public {
        // Anchor the day, then let the asset lose more than 10%.
        uint256 minOut = _minOut(true, 1e6);
        vm.prank(agent);
        vault.rebalanceSwap(true, 1e6, minOut, bytes32(0));
        _sell(700_000e18);
        _skip(WINDOW + 60);

        (int24 lower, int24 upper) = _centered(180);
        vm.prank(agent);
        vm.expectRevert(RangeVault.DailyLossBreached.selector);
        vault.openRange(RangeVault.RangeOrder(lower, upper, 250e18, 15e6, 0, 0), bytes32(0));

        minOut = _minOut(true, 1e6);
        vm.prank(agent);
        vm.expectRevert(RangeVault.DailyLossBreached.selector);
        vault.rebalanceSwap(true, 1e6, minOut, bytes32(0));

        // Reducing exposure is still allowed.
        minOut = _minOut(false, 100e18);
        vm.prank(agent);
        vault.rebalanceSwap(false, 100e18, minOut, bytes32(0));
    }

    function test_stopOutClosesRangeAndPauses() public {
        _open(180);
        int24 twapNow = _twap();
        vm.prank(owner);
        vault.setStop(true, twapNow - 500);

        vm.prank(stranger);
        vm.expectRevert(RangeVault.StopNotTriggered.selector);
        vault.stopOut();

        _sell(400_000e18); // asset falls about 7%
        _skip(WINDOW + 60);

        vm.prank(stranger);
        vault.stopOut();
        (uint256 id,,,,) = vault.position();
        assertEq(id, 0);
        assertTrue(vault.paused());

        (int24 lower, int24 upper) = _centered(180);
        vm.prank(agent);
        vm.expectRevert(RangeVault.IsPaused.selector);
        vault.openRange(RangeVault.RangeOrder(lower, upper, 100e18, 5e6, 0, 0), bytes32(0));
    }

    // ---------------------------------------------------------------- owner

    function test_agentCannotWithdraw_ownerCan() public {
        vm.prank(agent);
        vm.expectRevert(RangeVault.NotOwner.selector);
        vault.withdraw(address(base), 1e6);

        vm.prank(owner);
        vault.withdraw(address(base), BASE_FUNDING);
        assertEq(base.balanceOf(owner), BASE_FUNDING);
    }

    function test_ownerRecoversEverythingAfterClose() public {
        _open(180);
        _churn(3);
        vm.startPrank(owner);
        vault.closeRange(0, 0, bytes32(0));
        vault.withdraw(address(asset), asset.balanceOf(address(vault)));
        vault.withdraw(address(base), base.balanceOf(address(vault)));
        vm.stopPrank();
        assertEq(asset.balanceOf(address(vault)), 0);
        assertEq(base.balanceOf(address(vault)), 0);
        assertGt(asset.balanceOf(owner), 0);
        assertGt(base.balanceOf(owner), 0);
    }

    function test_policyCannotExceedHardCap() public {
        RangeVault.Policy memory p = _policy();
        p.maxDeployBase = HARD_CAP + 1;
        vm.prank(owner);
        vm.expectRevert(RangeVault.BadPolicy.selector);
        vault.setPolicy(p);

        p = _policy();
        p.minWidthTicks = 30; // below the tick spacing
        vm.prank(owner);
        vm.expectRevert(RangeVault.BadPolicy.selector);
        vault.setPolicy(p);
    }

    function test_constructorRejectsForeignBaseToken() public {
        vm.expectRevert(RangeVault.BadToken.selector);
        new RangeVault(owner, agent, pool, router, npm, address(0xBEEF), HARD_CAP, _policy());
    }

    function _valueAtTwap(uint256 assetAmount, uint256 baseAmount) internal view returns (uint256) {
        return baseAmount + TwapLib.quoteAtTick(_twap(), assetAmount, true);
    }
}
