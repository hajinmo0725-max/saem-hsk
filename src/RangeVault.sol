// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.24;

import {IERC20Minimal} from "./interfaces/IERC20Minimal.sol";
import {IUniswapV3PoolMinimal} from "./interfaces/IUniswapV3PoolMinimal.sol";
import {ISwapRouter02Minimal} from "./interfaces/ISwapRouter02Minimal.sol";
import {INonfungiblePositionManagerMinimal as INpm} from "./interfaces/INonfungiblePositionManagerMinimal.sol";
import {SafeToken} from "./libraries/SafeToken.sol";
import {TwapLib} from "./libraries/TwapLib.sol";
import {TickMath} from "./libraries/uniswap/TickMath.sol";
import {LiquidityAmounts} from "./libraries/uniswap/LiquidityAmounts.sol";

/// @title RangeVault: a vault that lets an agent quote liquidity, and nothing else
/// @notice The agent may open one concentrated-liquidity range at a time on a single pool, close
///         it, and rebalance inventory with bounded swaps. Width, placement, size, frequency and
///         loss are limited on-chain. The agent can never withdraw; the owner always can.
/// @dev Removing liquidity is never price-guarded: a position withdrawn at a pushed price is worth
///      at least its fair value, so only adding liquidity and swapping need protection.
///      Not audited. Keep balances small.
contract RangeVault {
    using SafeToken for address;

    // ------------------------------------------------------------------ types

    struct Policy {
        uint32 twapWindow; // seconds averaged for the reference price
        uint32 minActionInterval; // seconds between range openings
        int24 minWidthTicks; // narrowest allowed range (upper - lower)
        int24 maxWidthTicks; // widest allowed range
        int24 maxOffsetTicks; // how far the range may sit from the TWAP tick (0 = must contain it)
        uint24 maxDeviationTicks; // refuse to add liquidity or swap when spot is this far from TWAP
        uint16 maxSlippageBps; // swap output may undercut the TWAP quote net of fee by this much
        uint16 maxDailyLossBps; // no new risk for the day beyond this NAV loss
        uint256 maxDeployBase; // ceiling on the value put into a range, in base units
        uint256 maxSwapBase; // ceiling on one rebalancing swap, in base units
    }

    struct RangeOrder {
        int24 tickLower;
        int24 tickUpper;
        uint256 amount0Desired; // token0 offered
        uint256 amount1Desired; // token1 offered
        uint256 amount0Min; // mint reverts if it would use less token0 than this
        uint256 amount1Min;
    }

    struct Position {
        uint256 tokenId;
        uint128 liquidity;
        int24 tickLower;
        int24 tickUpper;
        uint40 openedAt;
    }

    // ----------------------------------------------------------------- errors

    error NotOwner();
    error NotAgent();
    error NotAgentOrOwner();
    error IsPaused();
    error Reentrancy();
    error BadToken();
    error BadPolicy();
    error ZeroAmount();
    error PositionOpen();
    error NoPosition();
    error BadRange();
    error OverCap();
    error Cooldown();
    error DailyLossBreached();
    error PriceDeviation();
    error SlippageFloor();
    error InsufficientOutput();
    error StopNotTriggered();

    // ----------------------------------------------------------------- events

    event RangeOpened(
        uint256 indexed tokenId,
        int24 tickLower,
        int24 tickUpper,
        uint128 liquidity,
        uint256 amount0,
        uint256 amount1,
        int24 twapTick,
        bytes32 rationaleHash
    );
    event RangeClosed(
        uint256 indexed tokenId,
        uint256 principal0,
        uint256 principal1,
        uint256 fees0,
        uint256 fees1,
        address indexed caller,
        bytes32 rationaleHash
    );
    event Rebalanced(bool indexed baseToAsset, uint256 amountIn, uint256 amountOut, int24 twapTick, bytes32 rationaleHash);
    event StoppedOut(int24 twapAssetTick, uint256 tokenId);
    event PolicyChanged(Policy policy);
    event StopChanged(bool enabled, int24 stopAssetTick);
    event AgentChanged(address indexed agent);
    event PausedChanged(bool paused);
    event Withdrawn(address indexed token, uint256 amount);

    // ------------------------------------------------------------- immutables

    address public immutable owner;
    IUniswapV3PoolMinimal public immutable pool;
    ISwapRouter02Minimal public immutable router;
    INpm public immutable positionManager;
    address public immutable token0;
    address public immutable token1;
    address public immutable asset;
    address public immutable base;
    uint24 public immutable poolFee;
    int24 public immutable tickSpacing;
    bool public immutable assetIsToken0;
    /// @notice Ceiling that `policy.maxDeployBase` and `policy.maxSwapBase` can never exceed.
    uint256 public immutable hardCapBase;

    // ------------------------------------------------------------------ state

    address public agent;
    bool public paused;
    Policy public policy;
    Position public position;

    uint256 public lastOpenTime;
    uint256 public dayIndex;
    uint256 public dayStartNav;

    bool public stopEnabled;
    int24 public stopAssetTick;

    /// @notice Lifetime fees collected from closed ranges, per token.
    uint256 public feesCollected0;
    uint256 public feesCollected1;

    uint256 private _lock = 1;

    // -------------------------------------------------------------- modifiers

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    modifier onlyAgent() {
        if (msg.sender != agent) revert NotAgent();
        _;
    }

    modifier nonReentrant() {
        if (_lock != 1) revert Reentrancy();
        _lock = 2;
        _;
        _lock = 1;
    }

    // ------------------------------------------------------------ constructor

    constructor(
        address owner_,
        address agent_,
        address pool_,
        address router_,
        address positionManager_,
        address base_,
        uint256 hardCapBase_,
        Policy memory policy_
    ) {
        if (owner_ == address(0) || pool_ == address(0) || router_ == address(0) || positionManager_ == address(0)) {
            revert BadToken();
        }
        owner = owner_;
        agent = agent_;
        pool = IUniswapV3PoolMinimal(pool_);
        router = ISwapRouter02Minimal(router_);
        positionManager = INpm(positionManager_);

        token0 = IUniswapV3PoolMinimal(pool_).token0();
        token1 = IUniswapV3PoolMinimal(pool_).token1();
        if (base_ != token0 && base_ != token1) revert BadToken();
        base = base_;
        asset = base_ == token0 ? token1 : token0;
        assetIsToken0 = asset == token0;
        poolFee = IUniswapV3PoolMinimal(pool_).fee();
        tickSpacing = IUniswapV3PoolMinimal(pool_).tickSpacing();
        hardCapBase = hardCapBase_;

        _validatePolicy(policy_, hardCapBase_);
        policy = policy_;
    }

    // ---------------------------------------------------------------- liquidity

    /// @notice Open the vault's single range. Unused token amounts stay in the vault.
    /// @param order Range bounds, token amounts offered, and the agent's own minimums for the mint.
    function openRange(RangeOrder calldata order, bytes32 rationaleHash)
        external
        onlyAgent
        nonReentrant
        returns (uint256 tokenId, uint128 liquidity)
    {
        if (paused) revert IsPaused();
        if (position.tokenId != 0) revert PositionOpen();
        if (order.amount0Desired == 0 && order.amount1Desired == 0) revert ZeroAmount();
        if (block.timestamp < lastOpenTime + policy.minActionInterval) revert Cooldown();

        int24 twapTick = _checkedTwapTick();
        _checkRange(order.tickLower, order.tickUpper, twapTick);

        if (_rollDay(twapTick) * 10_000 < dayStartNav * (10_000 - policy.maxDailyLossBps)) {
            revert DailyLossBreached();
        }
        if (_valueInBase(twapTick, order.amount0Desired, order.amount1Desired) > policy.maxDeployBase) {
            revert OverCap();
        }

        uint256 used0;
        uint256 used1;
        (tokenId, liquidity, used0, used1) = _mint(order);

        position = Position({
            tokenId: tokenId,
            liquidity: liquidity,
            tickLower: order.tickLower,
            tickUpper: order.tickUpper,
            openedAt: uint40(block.timestamp)
        });
        lastOpenTime = block.timestamp;

        emit RangeOpened(tokenId, order.tickLower, order.tickUpper, liquidity, used0, used1, twapTick, rationaleHash);
    }

    function _mint(RangeOrder calldata order)
        private
        returns (uint256 tokenId, uint128 liquidity, uint256 used0, uint256 used1)
    {
        token0.forceApprove(address(positionManager), order.amount0Desired);
        token1.forceApprove(address(positionManager), order.amount1Desired);
        (tokenId, liquidity, used0, used1) = positionManager.mint(
            INpm.MintParams({
                token0: token0,
                token1: token1,
                fee: poolFee,
                tickLower: order.tickLower,
                tickUpper: order.tickUpper,
                amount0Desired: order.amount0Desired,
                amount1Desired: order.amount1Desired,
                amount0Min: order.amount0Min,
                amount1Min: order.amount1Min,
                recipient: address(this),
                deadline: block.timestamp
            })
        );
        token0.forceApprove(address(positionManager), 0);
        token1.forceApprove(address(positionManager), 0);
    }

    /// @notice Withdraw the whole range and its fees into the vault. Agent or owner.
    /// @dev Works while paused and without any price condition, so an exit can never be blocked.
    function closeRange(uint256 amount0Min, uint256 amount1Min, bytes32 rationaleHash)
        external
        nonReentrant
        returns (uint256 received0, uint256 received1)
    {
        if (msg.sender != agent && msg.sender != owner) revert NotAgentOrOwner();
        (received0, received1) = _close(amount0Min, amount1Min, rationaleHash);
    }

    /// @notice Close the range and pause once the TWAP is below the owner's stop price.
    /// @dev Permissionless, so the stop does not depend on the agent being alive.
    function stopOut() external nonReentrant {
        if (!stopEnabled) revert StopNotTriggered();
        int24 twapTick = TwapLib.meanTick(address(pool), policy.twapWindow);
        int24 assetTick = assetIsToken0 ? twapTick : -twapTick;
        if (assetTick >= stopAssetTick) revert StopNotTriggered();

        paused = true;
        emit PausedChanged(true);
        uint256 tokenId = position.tokenId;
        if (tokenId != 0) _close(0, 0, bytes32(0));
        emit StoppedOut(assetTick, tokenId);
    }

    // ----------------------------------------------------------------- swapping

    /// @notice Convert inventory between the two tokens, for example before re-centring a range.
    function rebalanceSwap(bool baseToAsset, uint256 amountIn, uint256 minOut, bytes32 rationaleHash)
        external
        onlyAgent
        nonReentrant
        returns (uint256 amountOut)
    {
        if (paused) revert IsPaused();
        if (amountIn == 0) revert ZeroAmount();

        int24 twapTick = _checkedTwapTick();
        uint256 navNow = _rollDay(twapTick);
        if (baseToAsset && navNow * 10_000 < dayStartNav * (10_000 - policy.maxDailyLossBps)) {
            revert DailyLossBreached();
        }

        address tokenIn = baseToAsset ? base : asset;
        address tokenOut = baseToAsset ? asset : base;

        // Fair output at the TWAP. For a sale of the asset this is also its value in base units.
        uint256 fair = TwapLib.quoteAtTick(twapTick, amountIn, tokenIn == token0);
        if ((baseToAsset ? amountIn : fair) > policy.maxSwapBase) revert OverCap();
        if (minOut < _floorOut(fair)) revert SlippageFloor();

        amountOut = _swapExact(tokenIn, tokenOut, amountIn, minOut);
        emit Rebalanced(baseToAsset, amountIn, amountOut, twapTick, rationaleHash);
    }

    /// @dev Lowest acceptable output: the TWAP quote, less the pool fee, less the slippage allowance.
    function _floorOut(uint256 fair) private view returns (uint256) {
        return (((fair * (1_000_000 - poolFee)) / 1_000_000) * (10_000 - policy.maxSlippageBps)) / 10_000;
    }

    function _swapExact(address tokenIn, address tokenOut, uint256 amountIn, uint256 minOut)
        private
        returns (uint256 amountOut)
    {
        uint256 before = IERC20Minimal(tokenOut).balanceOf(address(this));
        tokenIn.forceApprove(address(router), amountIn);
        router.exactInputSingle(
            ISwapRouter02Minimal.ExactInputSingleParams({
                tokenIn: tokenIn,
                tokenOut: tokenOut,
                fee: poolFee,
                recipient: address(this),
                amountIn: amountIn,
                amountOutMinimum: minOut,
                sqrtPriceLimitX96: 0
            })
        );
        tokenIn.forceApprove(address(router), 0);
        amountOut = IERC20Minimal(tokenOut).balanceOf(address(this)) - before;
        if (amountOut < minOut) revert InsufficientOutput();
    }

    // ------------------------------------------------------------------- owner

    /// @notice Withdraw idle tokens to the owner. Close the range first to withdraw everything.
    function withdraw(address token, uint256 amount) external onlyOwner nonReentrant {
        token.safeTransfer(owner, amount);
        dayIndex = 0; // re-anchor the daily loss baseline at the next action
        emit Withdrawn(token, amount);
    }

    function setPaused(bool paused_) external onlyOwner {
        paused = paused_;
        emit PausedChanged(paused_);
    }

    function setAgent(address agent_) external onlyOwner {
        agent = agent_;
        emit AgentChanged(agent_);
    }

    function setPolicy(Policy calldata policy_) external onlyOwner {
        _validatePolicy(policy_, hardCapBase);
        policy = policy_;
        emit PolicyChanged(policy_);
    }

    /// @param stopAssetTick_ Stop price as a tick in asset-price orientation.
    function setStop(bool enabled, int24 stopAssetTick_) external onlyOwner {
        stopEnabled = enabled;
        stopAssetTick = stopAssetTick_;
        emit StopChanged(enabled, stopAssetTick_);
    }

    // ------------------------------------------------------------------- views

    /// @notice Vault value in base units at the pool TWAP: idle balances plus the range's principal.
    /// @dev Uncollected fees are not counted, so the figure errs low.
    function nav() external view returns (uint256) {
        return _nav(TwapLib.meanTick(address(pool), policy.twapWindow));
    }

    /// @notice Token amounts the open range would return at the pool TWAP, before fees.
    function positionAmounts() external view returns (uint256 amount0, uint256 amount1) {
        return _positionAmounts(TwapLib.meanTick(address(pool), policy.twapWindow));
    }

    /// @notice Whether the current spot tick lies inside the open range.
    function inRange() external view returns (bool) {
        Position memory p = position;
        if (p.tokenId == 0) return false;
        int24 spot = TwapLib.spotTick(address(pool));
        return spot >= p.tickLower && spot < p.tickUpper;
    }

    /// @dev Lets the position manager use safe transfers on forks that do.
    function onERC721Received(address, address, uint256, bytes calldata) external pure returns (bytes4) {
        return 0x150b7a02;
    }

    // --------------------------------------------------------------- internals

    function _close(uint256 amount0Min, uint256 amount1Min, bytes32 rationaleHash)
        private
        returns (uint256 received0, uint256 received1)
    {
        Position memory p = position;
        if (p.tokenId == 0) revert NoPosition();
        delete position;

        uint256 principal0;
        uint256 principal1;
        if (p.liquidity != 0) {
            (principal0, principal1) = positionManager.decreaseLiquidity(
                INpm.DecreaseLiquidityParams({
                    tokenId: p.tokenId,
                    liquidity: p.liquidity,
                    amount0Min: amount0Min,
                    amount1Min: amount1Min,
                    deadline: block.timestamp
                })
            );
        }
        (received0, received1) = positionManager.collect(
            INpm.CollectParams({
                tokenId: p.tokenId,
                recipient: address(this),
                amount0Max: type(uint128).max,
                amount1Max: type(uint128).max
            })
        );
        positionManager.burn(p.tokenId);

        uint256 fees0 = received0 - principal0;
        uint256 fees1 = received1 - principal1;
        feesCollected0 += fees0;
        feesCollected1 += fees1;

        emit RangeClosed(p.tokenId, principal0, principal1, fees0, fees1, msg.sender, rationaleHash);
    }

    function _checkRange(int24 tickLower, int24 tickUpper, int24 twapTick) private view {
        if (tickLower >= tickUpper) revert BadRange();
        if (tickLower % tickSpacing != 0 || tickUpper % tickSpacing != 0) revert BadRange();
        int24 width = tickUpper - tickLower;
        if (width < policy.minWidthTicks || width > policy.maxWidthTicks) revert BadRange();
        // The range must reach to within maxOffsetTicks of the reference price on both sides,
        // so the agent cannot park liquidity far away from the market.
        if (tickLower > twapTick + policy.maxOffsetTicks) revert BadRange();
        if (tickUpper < twapTick - policy.maxOffsetTicks) revert BadRange();
    }

    /// @dev TWAP tick, after checking that spot has not been pushed away from it.
    function _checkedTwapTick() private view returns (int24 twapTick) {
        twapTick = TwapLib.meanTick(address(pool), policy.twapWindow);
        int256 gap = int256(TwapLib.spotTick(address(pool))) - int256(twapTick);
        if (gap < 0) gap = -gap;
        if (gap > int256(uint256(policy.maxDeviationTicks))) revert PriceDeviation();
    }

    function _valueInBase(int24 twapTick, uint256 amount0, uint256 amount1) private view returns (uint256) {
        if (assetIsToken0) return amount1 + TwapLib.quoteAtTick(twapTick, amount0, true);
        return amount0 + TwapLib.quoteAtTick(twapTick, amount1, false);
    }

    function _positionAmounts(int24 twapTick) private view returns (uint256 amount0, uint256 amount1) {
        Position memory p = position;
        if (p.tokenId == 0 || p.liquidity == 0) return (0, 0);
        (amount0, amount1) = LiquidityAmounts.getAmountsForLiquidity(
            TickMath.getSqrtRatioAtTick(twapTick),
            TickMath.getSqrtRatioAtTick(p.tickLower),
            TickMath.getSqrtRatioAtTick(p.tickUpper),
            p.liquidity
        );
    }

    function _nav(int24 twapTick) private view returns (uint256) {
        (uint256 pos0, uint256 pos1) = _positionAmounts(twapTick);
        return _valueInBase(
            twapTick,
            IERC20Minimal(token0).balanceOf(address(this)) + pos0,
            IERC20Minimal(token1).balanceOf(address(this)) + pos1
        );
    }

    function _rollDay(int24 twapTick) private returns (uint256 navNow) {
        navNow = _nav(twapTick);
        uint256 today = block.timestamp / 1 days;
        if (today != dayIndex) {
            dayIndex = today;
            dayStartNav = navNow;
        }
    }

    function _validatePolicy(Policy memory p, uint256 hardCap) private view {
        if (p.twapWindow < 30 || p.twapWindow > 1 days) revert BadPolicy();
        if (p.minActionInterval > 7 days) revert BadPolicy();
        if (p.minWidthTicks < tickSpacing || p.maxWidthTicks < p.minWidthTicks) revert BadPolicy();
        if (p.maxWidthTicks > 200_000) revert BadPolicy();
        if (p.maxOffsetTicks < 0 || p.maxOffsetTicks > 20_000) revert BadPolicy();
        if (p.maxDeviationTicks == 0 || p.maxDeviationTicks > 1000) revert BadPolicy();
        if (p.maxSlippageBps > 500) revert BadPolicy();
        if (p.maxDailyLossBps == 0 || p.maxDailyLossBps > 5000) revert BadPolicy();
        if (p.maxDeployBase > hardCap || p.maxSwapBase > hardCap) revert BadPolicy();
    }
}
