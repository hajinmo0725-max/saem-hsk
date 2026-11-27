# Saem (샘)

An agent that quotes liquidity on HSKSwap instead of taking it. Entry for the HSK Chain Horizon
Hackathon · Seoul, Track 1 (AI Agent Trading).

Status: contracts and tests are complete. Deployment scripts, the agent and the dashboard are in progress.

## Idea

A trading agent that swaps pays the pool fee on every trade. On a thin market that is most of its
loss. Saem takes the other side: it places one concentrated-liquidity range around the market price,
earns the fee other traders pay, and moves the range when the market leaves it.

`src/RangeVault.sol` holds the funds and limits what the agent can do:

- one range at a time, with bounded width, and it must sit near the pool's TWAP;
- no adding liquidity or swapping when the spot price has been pushed away from the TWAP;
- caps on deployed value and on each rebalancing swap, under an immutable hard cap;
- a daily loss limit, a cooldown, and a stop price that anyone can trigger;
- closing the range is always possible, also while paused;
- the agent can never withdraw. The owner always can.

## Run the tests

```bash
npm ci
forge test -vv
```

The tests deploy the unmodified Uniswap V3 factory, position manager and SwapRouter02 from their npm
artifacts and reproduce the shape of the mainnet pool (18-decimal WHSK as token0, 6-decimal USDT as
token1, 0.3% fee).

## Caveats

Not audited. Built in a few days for a hackathon. Keep balances small.

## License

GPL-3.0-or-later. Files under `src/libraries/uniswap/` come from Uniswap V3 and keep their own
license headers.
