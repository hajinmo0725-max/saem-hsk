"""What the range strategy would have done on real pool history.

Replays every swap of the WHSK/USDT pool against a small concentrated position managed by the same
rules as agent/run.py, and compares: quoting around the fair price (pool TWAP moved toward the
reference venue), quoting around the pool TWAP alone, a one-sided variant, and simply holding the
starting inventory. Fees are the share of each swap's 0.3% that falls inside the range. Rebalancing
swaps pay the fee. Gas is not counted.

Result on the 41.5 days to 2026-11-27, in which the price fell about 16%: every variant ended
within about 1.7% of holding and none beat it reliably. See the README.

Writes docs/data/lp_backtest.json. Needs numpy (for pooldata) and the CSV files in data/.
"""
import csv
import json
import math
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from pooldata import D, cex_tick, sw, twap  # noqa: E402

FEE = 0.003
SPACING = 60
STEP = 1200  # the agent runs every 20 minutes
COOLDOWN = 3600
MAX_OFFSET = 600
CAPITAL = 50e6  # 50 USDT, raw base units


def sqrtp(tick):
    return 1.0001 ** (tick / 2)


def amounts(liq, s, sl, sh):
    if s <= sl:
        return liq * (1 / sl - 1 / sh), 0.0
    if s >= sh:
        return 0.0, liq * (sh - sl)
    return liq * (1 / s - 1 / sh), liq * (s - sl)


def simulate(gap_weight, min_half=120, max_half=900, sigmas=3.0, edge=None):
    t0 = sw[0][0] + 26 * 3600
    i0 = next(i for i, e in enumerate(sw) if e[0] >= t0)
    tick = sw[i0 - 1][1]
    p = 1.0001 ** tick
    a, b = (CAPITAL / 2) * (1 - FEE) / p, CAPITAL / 2  # start in USDT, buy half as the agent would
    hold_a, hold_b = a, b
    pos, last_open, fees_a, fees_b = None, 0, 0.0, 0.0
    stats = dict(reranges=0, rebalanceCost=0.0, inRangeSteps=0, steps=0, feeBase=0.0)
    series, next_step, i = [], t0, i0

    def nav(tk):
        pr, s = 1.0001 ** tk, sqrtp(tk)
        x, y = (0.0, 0.0) if pos is None else amounts(pos[2], s, sqrtp(pos[0]), sqrtp(pos[1]))
        return (b + y + fees_b) + (a + x + fees_a) * pr

    end = sw[-1][0]
    while next_step <= end:
        while i < len(sw) and sw[i][0] <= next_step:
            new = sw[i][1]
            if pos is not None and new != tick:
                sl, sh, liq = sqrtp(pos[0]), sqrtp(pos[1]), pos[2]
                s0, s1 = sqrtp(tick), sqrtp(new)
                if s1 > s0:
                    lo, hi = max(s0, sl), min(s1, sh)
                    if hi > lo:
                        fees_b += liq * (hi - lo) * FEE / (1 - FEE)
                else:
                    lo, hi = max(s1, sl), min(s0, sh)
                    if hi > lo:
                        fees_a += liq * (1 / lo - 1 / hi) * FEE / (1 - FEE)
            tick = new
            i += 1
        T = next_step
        next_step += STEP
        tw = twap(T)
        ref = cex_tick(T)
        gap = 0.0 if ref is None else ref - tw
        moves = [twap(T - k * 7200) - twap(T - (k + 1) * 7200) for k in range(12)]
        m = sum(moves) / 12
        sd = math.sqrt(sum((v - m) ** 2 for v in moves) / 11)
        fair = tw + max(-MAX_OFFSET, min(MAX_OFFSET, gap_weight * gap))
        half = max(min_half, min(max_half, sigmas * sd))
        lower = math.floor((fair - half) / SPACING) * SPACING
        upper = math.floor((fair + half) / SPACING) * SPACING + SPACING
        if edge is not None:
            # Quote only on the far side of the fair price: asks no lower than fair - edge, bids no
            # higher than fair + edge, so a move toward the fair price is not sold through cheaply.
            if tick < fair - edge:
                lower = math.ceil((fair - edge) / SPACING) * SPACING
                upper = lower + 2 * math.ceil(half / SPACING) * SPACING
            elif tick > fair + edge:
                upper = math.floor((fair + edge) / SPACING) * SPACING
                lower = upper - 2 * math.ceil(half / SPACING) * SPACING
        lower = min(lower, math.floor((tw + MAX_OFFSET) / SPACING) * SPACING)
        upper = max(upper, math.floor((tw - MAX_OFFSET) / SPACING) * SPACING + SPACING)
        stats["steps"] += 1
        if pos is not None:
            inside = pos[0] <= tick < pos[1]
            stats["inRangeSteps"] += inside
            centre, width = (pos[0] + pos[1]) / 2, (pos[1] - pos[0]) / 2
            if (not inside or abs(fair - centre) > width / 2) and T >= last_open + COOLDOWN:
                x, y = amounts(pos[2], sqrtp(tick), sqrtp(pos[0]), sqrtp(pos[1]))
                stats["feeBase"] += fees_b + fees_a * 1.0001 ** tick
                a, b, fees_a, fees_b, pos = a + x + fees_a, b + y + fees_b, 0.0, 0.0, None
                stats["reranges"] += 1
        if pos is None and T >= last_open + COOLDOWN:
            pr = 1.0001 ** tick
            total = a * pr + b
            share = a * pr / total
            if abs(share - 0.5) > 0.2:
                value = abs(0.5 - share) * total
                if share < 0.5:
                    b -= value
                    a += value * (1 - FEE) / pr
                else:
                    a -= value / pr
                    b += value * (1 - FEE)
                stats["rebalanceCost"] += value * FEE
            s, sl, sh = sqrtp(tick), sqrtp(lower), sqrtp(upper)
            cands = []
            if s < sh:
                cands.append(a / (1 / max(s, sl) - 1 / sh))
            if s > sl:
                cands.append(b / (min(s, sh) - sl))
            liq = min(cands)
            x, y = amounts(liq, s, sl, sh)
            a, b, pos, last_open = a - x, b - y, (lower, upper, liq), T
        if stats["steps"] % 36 == 0:
            series.append([T, round(nav(tick) / 1e6, 4), round((hold_b + hold_a * 1.0001 ** tick) / 1e6, 4)])
    final = nav(tick)
    stats["feeBase"] += fees_b + fees_a * 1.0001 ** tick
    days = (end - t0) / 86400
    return dict(gapWeight=gap_weight, days=round(days, 1), finalNav=round(final / 1e6, 3),
                holdNav=round((hold_b + hold_a * 1.0001 ** tick) / 1e6, 3), cashNav=round(CAPITAL / 1e6, 3),
                feesEarned=round(stats["feeBase"] / 1e6, 4), rebalanceCost=round(stats["rebalanceCost"] / 1e6, 4),
                reranges=stats["reranges"], timeInRange=round(stats["inRangeSteps"] / stats["steps"], 3), series=series)


def main():
    out = dict(capitalUsdt=CAPITAL / 1e6, runs=[simulate(0.7), simulate(0.0), simulate(0.7, min_half=300), simulate(0.0, min_half=300),
                                                simulate(0.7, edge=30), simulate(0.7, min_half=300, edge=60)])
    path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "docs", "data")
    os.makedirs(path, exist_ok=True)
    json.dump(out, open(os.path.join(path, "lp_backtest.json"), "w"), separators=(",", ":"))
    for r, label in zip(out["runs"], ("fair-price ±1.2%+", "pool-twap ±1.2%+", "fair-price ±3%+", "pool-twap ±3%+", "one-sided ±1.2%+", "one-sided ±3%+")):
        print(label, {k: v for k, v in r.items() if k != "series"})


if __name__ == "__main__":
    main()
