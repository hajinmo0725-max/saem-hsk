# Saem (샘)

An agent that quotes liquidity on HSKSwap instead of taking it. Entry for the HSK Chain Horizon
Hackathon · Seoul, Track 1 (AI Agent Trading).

Status: contracts, deployment script and agent are complete and tested end to end on a local chain.
The dashboard is in progress. See `docs/STATUS.md` (Korean) for the current state.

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

## The agent

`agent/run.py` runs one cycle at a time (every 20 minutes from GitHub Actions):

1. It estimates a fair price: the pool's TWAP moved 70% of the way toward a reference venue's price.
   On this pool one arbitrage bot accounts for 95% of swaps and it trades toward that reference,
   so the pool's own price is often about to move.
2. It sets the width from how much the pool's price moved over the last day.
3. It opens a range around the fair price, and moves it when the market has left the range or the
   fair price has drifted from its centre.

Quoting where the price is going, rather than where it is, keeps the range from being sold through
on the way there.

## Honest numbers

Over the 45 days to 2026-11-27 the whole pool earned about 4.7 USDT of fees per day on roughly
1,580 USDT of daily volume. A vault of 50 USDT earns cents. The project demonstrates a structure:
an agent that is paid the fee instead of paying it, inside limits it cannot override.

## Run the tests

```bash
npm ci
forge test -vv
bash script/local/e2e.sh   # agent against a local chain
```

The tests deploy the unmodified Uniswap V3 factory, position manager and SwapRouter02 from their npm
artifacts and reproduce the shape of the mainnet pool (18-decimal WHSK as token0, 6-decimal USDT as
token1, 0.3% fee).

## Caveats

Not audited. Built in a few days for a hackathon. Keep balances small.

## License

GPL-3.0-or-later. Files under `src/libraries/uniswap/` come from Uniswap V3 and keep their own
license headers.
