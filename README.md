# Saem (샘)

한국어 설명서: [프로젝트 설명서](https://github.com/hajinmo0725-max/gongjeong-hsk/blob/main/docs/OVERVIEW.md) (두 프로젝트를 함께 설명한다)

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

## Honest numbers

`research/lp_backtest.py` replays every swap of the 41.5 days to 2026-11-27 against a 50 USDT
position run by the agent's rules. The price fell about 16% over that period.

| | Ended at (USDT) | Fees earned | Rebalancing cost | Range moves |
| --- | --- | --- | --- | --- |
| Hold the starting inventory | 47.44 | | | |
| Range around the fair price, at least ±1.2% | 46.94 | 1.14 | 0.49 | 84 |
| Range around the pool price, at least ±1.2% | 46.62 | 1.40 | 0.70 | 19 |
| Range around the fair price, at least ±3% | 46.59 | 0.60 | 0.26 | 14 |
| Range around the pool price, at least ±3% | 47.01 | 0.75 | 0.27 | 8 |

Gas is not counted. What this says:

- The agent did earn fees, between 1.2% and 2.8% of capital in six weeks.
- It still ended 0.4 to 0.9 USDT behind simply holding. One bot makes 95% of this pool's swaps, and
  it trades when the pool is mispriced against a reference venue. A liquidity provider is that
  bot's counterparty, so much of the fee is paid for by being traded against.
- Centring the range on the reference-adjusted price helped with narrow ranges and hurt with wide
  ones. It is a design choice, not a demonstrated edge.
- A one-sided variant (asks only above the fair price, bids only below it) ended level with holding
  (47.48 and 47.27), but moved its range 50 to 312 times, which gas would eat.

So this is not a profitable strategy on this pool today. It shows a structure: an agent that takes
the maker side inside limits it cannot override, and a way to measure honestly what that earns.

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
