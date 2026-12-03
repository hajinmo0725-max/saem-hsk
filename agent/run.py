#!/usr/bin/env python3
"""Saem agent: one cycle per invocation.

The agent keeps one concentrated-liquidity range on the HSKSwap WHSK/USDT pool and earns the fee
other traders pay. Each cycle it:

  1. estimates a fair price: the pool TWAP moved part of the way toward a reference venue;
  2. picks a width from the pool's recent movement;
  3. opens a range around the fair price, or moves the existing one when the market has left it
     or the fair price has drifted away from its centre;
  4. writes a snapshot to data/ledger.json for the dashboard.

Centring on the reference-adjusted price is a design choice, not a proven edge: on 41.5 days of
pool history it helped with narrow ranges and hurt with wide ones (research/lp_backtest.py).

Reads use plain JSON-RPC. Transactions are signed and sent by Foundry's `cast`, with the key taken
from the AGENT_KEY environment variable. The agent key can never withdraw from the vault.
"""
import bisect
import json
import math
import os
import subprocess
import sys
import time
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
DATA = os.environ.get("DATA_DIR", os.path.join(ROOT, "data"))
RPC = os.environ.get("HSK_RPC", "https://mainnet.hsk.xyz")
LOG_1P0001 = math.log(1.0001)
TOPIC_SWAP = "0xc42079f94a6350d7e6235f29174924f928cc2ac818eb64fed8004e115fbcca67"
UA = {"Content-Type": "application/json", "User-Agent": "saem-agent"}

SEL = {
    "policy": "0x0505c8c9", "position": "0x09218e91", "nav": "0xc1590cd7", "positionAmounts": "0x60e95804",
    "inRange": "0x5159dcf3", "paused": "0x5c975abb", "lastOpenTime": "0xe1263dc4", "feesCollected0": "0x9eff7658",
    "feesCollected1": "0x99aba214", "asset": "0x38d52e0f", "base": "0x5001f3b5", "pool": "0x16f0115b",
    "agent": "0xf5ff5c76", "owner": "0x8da5cb5b", "assetIsToken0": "0x59a1a53b", "tickSpacing": "0xd0c93a7c",
    "hardCapBase": "0xe5925f36", "balanceOf": "0x70a08231", "slot0": "0x3850c7bd",
}

# Strategy settings. The vault enforces its own, wider limits whatever these say.
GAP_WEIGHT = 0.7  # how far the fair price moves from the pool TWAP toward the reference price
WIDTH_SIGMAS = 3.0  # half-width as a multiple of the two-hour TWAP movement
MIN_HALF_WIDTH = 120
MAX_HALF_WIDTH = 900
TARGET_ASSET_SHARE = 0.5
REBALANCE_BAND = 0.2  # rebalance idle inventory when the asset share is this far from target
MOVE_SECONDS = 7200


# ----------------------------------------------------------------------------- chain access

def rpc(method, params, tries=4):
    body = json.dumps({"jsonrpc": "2.0", "id": 1, "method": method, "params": params}).encode()
    last = None
    for attempt in range(tries):
        try:
            with urllib.request.urlopen(urllib.request.Request(RPC, data=body, headers=UA), timeout=45) as r:
                out = json.load(r)
            if "error" in out:
                raise RuntimeError(str(out["error"]))
            return out["result"]
        except Exception as ex:  # noqa: BLE001
            last = ex
            time.sleep(1 + attempt)
    raise last


def call(to, data):
    return rpc("eth_call", [{"to": to, "data": data}, "latest"])


def words(hexdata):
    body = hexdata[2:]
    return [body[i:i + 64] for i in range(0, len(body), 64)]


def uint(w):
    return int(w, 16)


def sint(w):
    v = int(w, 16)
    return v - (1 << 256) if v >> 255 else v


def addr(w):
    return "0x" + w[-40:]


def view(vault, name, arg=None):
    data = SEL[name] + ("" if arg is None else "%064x" % arg)
    return words(call(vault, data))


def twap_tick(pool, window):
    """Mean tick over the last `window` seconds, rounded like the vault does (toward minus infinity)."""
    data = "0x883bdbfd" + "%064x" % 32 + "%064x" % 2 + "%064x" % window + "%064x" % 0
    w = words(call(pool, data))
    # two dynamic arrays: offsets at w[0], w[1]; first array starts at w[2] with its length
    cum_then, cum_now = sint(w[3]), sint(w[4])
    return (cum_now - cum_then) // window


def latest_block():
    b = rpc("eth_getBlockByNumber", ["latest", False])
    return int(b["number"], 16), int(b["timestamp"], 16)


def swap_history(pool, head, head_ts, seconds, block_seconds=2):
    """(timestamp, tick, amount1) of pool swaps over the last `seconds`, oldest first."""
    start = max(0, head - seconds // block_seconds)
    out, b, step, fails = [], start, 4000, 0
    while b <= head:
        e = min(b + step - 1, head)
        try:
            logs = rpc("eth_getLogs", [{"address": pool, "topics": [TOPIC_SWAP], "fromBlock": hex(b), "toBlock": hex(e)}], tries=2)
        except Exception:  # noqa: BLE001
            fails += 1
            step = max(250, step // 2)
            if fails > 12:
                raise
            continue
        for l in logs:
            w = words(l["data"])
            blk = int(l["blockNumber"], 16)
            out.append((head_ts - (head - blk) * block_seconds, sint(w[4]), sint(w[1])))
        b = e + 1
    out.sort()
    return out


def mean_tick_from_history(hist, t_end, window, fallback_tick):
    """Time-weighted mean tick over [t_end - window, t_end] rebuilt from swap events."""
    if not hist:
        return float(fallback_tick)
    ts = [h[0] for h in hist]
    lo = t_end - window
    i = bisect.bisect_right(ts, lo) - 1
    cur = hist[i][1] if i >= 0 else hist[0][1]
    acc, last = 0.0, lo
    for t, tick, _ in hist[max(i + 1, 0):]:
        if t > t_end:
            break
        if t > last:
            acc += cur * (t - last)
            last = t
        cur = tick
    acc += cur * (t_end - last)
    return acc / window


# ----------------------------------------------------------------------------- reference price

def price_to_tick(price):
    """Pool tick equivalent of a USDT-per-HSK price (token0 has 18 decimals, token1 has 6)."""
    return math.log(price * 1e-12) / LOG_1P0001


def reference_ticks(now_ts, horizon):
    """Reference-venue tick now and one horizon ago, from the last fully closed 5-minute candles."""
    if os.environ.get("CEX_PRICE_NOW"):
        now_p = float(os.environ["CEX_PRICE_NOW"])
        prev_p = float(os.environ.get("CEX_PRICE_PREV", now_p))
        return price_to_tick(now_p), price_to_tick(prev_p), "override"
    url = ("https://api.kucoin.com/api/v1/market/candles?type=5min&symbol=HSK-USDT&startAt=%d&endAt=%d"
           % (now_ts - horizon - 3600, now_ts))
    with urllib.request.urlopen(urllib.request.Request(url, headers=UA), timeout=30) as r:
        rows = json.load(r).get("data") or []
    candles = sorted((int(c[0]), float(c[2])) for c in rows)  # (open time, close)
    opens = [c[0] for c in candles]

    def close_before(t):
        i = bisect.bisect_right(opens, t - 300) - 1
        if i < 0:
            raise RuntimeError("no closed reference candle before %d" % t)
        return candles[i][1]

    return price_to_tick(close_before(now_ts)), price_to_tick(close_before(now_ts - horizon)), "kucoin"


# ----------------------------------------------------------------------------- transactions

def send(vault, signature, *args):
    key = (os.environ.get("AGENT_KEY") or "").strip()
    if not key:
        raise RuntimeError("AGENT_KEY is not set")
    if not key.startswith("0x"):
        key = "0x" + key  # wallets often export keys without the prefix
    gas_price = int(int(rpc("eth_gasPrice", []), 16) * 1.25)
    cmd = ["cast", "send", vault, signature, *[str(a) for a in args], "--rpc-url", RPC, "--private-key", key,
           "--legacy", "--gas-price", str(gas_price), "--json"]
    res = subprocess.run(cmd, capture_output=True, text=True, timeout=180)
    if res.returncode != 0:
        raise RuntimeError("transaction failed: %s" % res.stderr.strip()[-400:].replace(key, "<key>"))
    receipt = json.loads(res.stdout)
    if int(receipt.get("status", "0x0"), 16) != 1:
        raise RuntimeError("transaction reverted: %s" % receipt.get("transactionHash"))
    return receipt["transactionHash"]


def keccak_text(text):
    return subprocess.run(["cast", "keccak", text], capture_output=True, text=True, check=True).stdout.strip()



# ----------------------------------------------------------------------------- vault state

def read_state(vault):
    pol = [uint(w) for w in view(vault, "policy")]
    policy = dict(twapWindow=pol[0], minActionInterval=pol[1], minWidthTicks=sint("%064x" % pol[2]),
                  maxWidthTicks=sint("%064x" % pol[3]), maxOffsetTicks=sint("%064x" % pol[4]), maxDeviationTicks=pol[5],
                  maxSlippageBps=pol[6], maxDailyLossBps=pol[7], maxDeployBase=pol[8], maxSwapBase=pol[9])
    pos = view(vault, "position")
    position = dict(tokenId=uint(pos[0]), liquidity=uint(pos[1]), tickLower=sint(pos[2]), tickUpper=sint(pos[3]), openedAt=uint(pos[4]))
    amounts = [uint(w) for w in view(vault, "positionAmounts")]
    asset_token, base_token = addr(view(vault, "asset")[0]), addr(view(vault, "base")[0])
    return dict(
        vault=vault, policy=policy, position=position, positionAsset=amounts[0], positionBase=amounts[1],
        inRange=bool(uint(view(vault, "inRange")[0])), paused=bool(uint(view(vault, "paused")[0])),
        lastOpenTime=uint(view(vault, "lastOpenTime")[0]), nav=uint(view(vault, "nav")[0]),
        feesAsset=uint(view(vault, "feesCollected0")[0]), feesBase=uint(view(vault, "feesCollected1")[0]),
        asset=asset_token, base=base_token, pool=addr(view(vault, "pool")[0]),
        agent=addr(view(vault, "agent")[0]), owner=addr(view(vault, "owner")[0]),
        assetIsToken0=bool(uint(view(vault, "assetIsToken0")[0])), tickSpacing=uint(view(vault, "tickSpacing")[0]),
        idleAsset=balance(asset_token, vault), idleBase=balance(base_token, vault),
    )


def balance(token, holder):
    return uint(words(call(token, SEL["balanceOf"] + "%064x" % int(holder, 16)))[0])


# ----------------------------------------------------------------------------- strategy

def floor_to(tick, spacing):
    return int(math.floor(tick / spacing) * spacing)


def movement_sd(hist, now_ts, window, spot, lookback=86400, step=MOVE_SECONDS):
    """Standard deviation of the TWAP change over `step` seconds, sampled across the last day."""
    points, t = [], now_ts - lookback
    while t <= now_ts:
        points.append(mean_tick_from_history(hist, t, window, spot))
        t += step
    moves = [b - a for a, b in zip(points, points[1:])]
    if len(moves) < 2:
        return 0.0
    mean = sum(moves) / len(moves)
    return math.sqrt(sum((m - mean) ** 2 for m in moves) / (len(moves) - 1))


def plan_range(state, market):
    """Target range in pool ticks around the fair price, inside what the vault allows."""
    pol, spacing, twap = state["policy"], state["tickSpacing"], market["twapTick"]
    gap = market["gap"] if market["gap"] is not None else 0.0
    shift = max(-pol["maxOffsetTicks"], min(pol["maxOffsetTicks"], GAP_WEIGHT * gap))
    fair = twap + shift
    half = max(MIN_HALF_WIDTH, min(MAX_HALF_WIDTH, WIDTH_SIGMAS * market["movementSd"]))
    half = max(half, pol["minWidthTicks"] / 2 + spacing)
    half = min(half, pol["maxWidthTicks"] / 2 - spacing)
    lower = floor_to(fair - half, spacing)
    upper = floor_to(fair + half, spacing) + spacing
    # The vault requires the range to reach within maxOffsetTicks of the TWAP on both sides.
    lower = min(lower, floor_to(twap + pol["maxOffsetTicks"], spacing))
    upper = max(upper, floor_to(twap - pol["maxOffsetTicks"], spacing) + spacing)
    return dict(fairTick=fair, halfWidth=half, tickLower=lower, tickUpper=upper)


def needs_move(state, market, plan):
    pos = state["position"]
    centre = (pos["tickLower"] + pos["tickUpper"]) / 2
    half = (pos["tickUpper"] - pos["tickLower"]) / 2
    if not (pos["tickLower"] <= market["spotTick"] < pos["tickUpper"]):
        return "price left the range"
    if abs(plan["fairTick"] - centre) > half / 2:
        return "fair price drifted from the centre"
    return None


# ----------------------------------------------------------------------------- one cycle

def read_market(state, head, now_ts):
    pool, window = state["pool"], state["policy"]["twapWindow"]
    twap = twap_tick(pool, window)
    spot = sint(words(call(pool, SEL["slot0"]))[1])
    hist = swap_history(pool, head, now_ts, 86400 + MOVE_SECONDS)
    market = dict(twapTick=twap, spotTick=spot, movementSd=movement_sd(hist, now_ts, window, spot),
                  swapsLastDay=len([h for h in hist if h[0] > now_ts - 86400]), block=head, timestamp=now_ts)
    try:
        ref_now, _, source = reference_ticks(now_ts, MOVE_SECONDS)
        market.update(gap=ref_now - twap, referenceSource=source)
    except Exception as ex:  # noqa: BLE001
        market.update(gap=None, referenceSource="unavailable: %s" % ex)  # quote around the TWAP alone
    return market


def record(kind, payload):
    text = json.dumps(dict(kind=kind, **payload), sort_keys=True, separators=(",", ":"))
    digest = keccak_text(text)
    os.makedirs(os.path.join(DATA, "rationales"), exist_ok=True)
    with open(os.path.join(DATA, "rationales", "%d-%s.json" % (payload["market"]["timestamp"], kind)), "w") as f:
        f.write(text)
    return digest


def main():
    vault = os.environ.get("VAULT")
    if not vault:
        path = os.path.join(ROOT, "deployments", "mainnet.json")
        if not os.path.exists(path):
            print("no deployment yet: nothing to do")
            return
        vault = json.load(open(path))["vault"]
    state = read_state(vault)
    if not state["assetIsToken0"]:
        sys.exit("this agent assumes the asset is token0, as on the mainnet pool")
    head, now_ts = latest_block()
    market = read_market(state, head, now_ts)
    plan = plan_range(state, market)
    pol, actions = state["policy"], []
    price = 1.0001 ** market["twapTick"]  # base units per asset unit, raw
    haircut = 0.997 * 0.995  # pool fee, then half of the vault's 1% slippage allowance

    if state["paused"]:
        print("vault is paused")
    else:
        if state["position"]["tokenId"]:
            reason = needs_move(state, market, plan)
            cooled = now_ts >= state["lastOpenTime"] + pol["minActionInterval"]
            if reason and cooled:
                digest = record("close", dict(market=market, plan=plan, reason=reason))
                actions.append(dict(action="close", reason=reason, tx=send(vault, "closeRange(uint256,uint256,bytes32)", 0, 0, digest)))
                state = read_state(vault)

        if not state["position"]["tokenId"] and now_ts >= state["lastOpenTime"] + pol["minActionInterval"]:
            asset_value = state["idleAsset"] * price
            total = asset_value + state["idleBase"]
            share = asset_value / total if total else 0.0
            if total and abs(share - TARGET_ASSET_SHARE) > REBALANCE_BAND:
                to_asset = share < TARGET_ASSET_SHARE
                value = min(abs(TARGET_ASSET_SHARE - share) * total, pol["maxSwapBase"] * 0.98)
                amount_in = int(value) if to_asset else int(value / price)
                min_out = int((value / price if to_asset else value) * haircut)
                digest = record("rebalance", dict(market=market, assetShare=share, toAsset=to_asset))
                tx = send(vault, "rebalanceSwap(bool,uint256,uint256,bytes32)", "true" if to_asset else "false", amount_in, min_out, digest)
                actions.append(dict(action="rebalance", toAsset=to_asset, tx=tx))
                state = read_state(vault)
                asset_value = state["idleAsset"] * price

            scale = min(1.0, pol["maxDeployBase"] * 0.98 / max(asset_value + state["idleBase"], 1))
            amount0, amount1 = int(state["idleAsset"] * scale), int(state["idleBase"] * scale)
            if amount0 or amount1:
                digest = record("open", dict(market=market, plan=plan))
                order = "(%d,%d,%d,%d,0,0)" % (plan["tickLower"], plan["tickUpper"], amount0, amount1)
                tx = send(vault, "openRange((int24,int24,uint256,uint256,uint256,uint256),bytes32)", order, digest)
                actions.append(dict(action="open", tickLower=plan["tickLower"], tickUpper=plan["tickUpper"], tx=tx))
                state = read_state(vault)

    os.makedirs(DATA, exist_ok=True)
    history_path = os.path.join(DATA, "history.json")
    history = json.load(open(history_path)) if os.path.exists(history_path) else []
    history.append(dict(t=now_ts, nav=state["nav"], twapTick=market["twapTick"], gap=market["gap"], inRange=state["inRange"],
                        lower=state["position"]["tickLower"], upper=state["position"]["tickUpper"],
                        feesAsset=state["feesAsset"], feesBase=state["feesBase"], actions=[a["action"] for a in actions]))
    json.dump(history[-2000:], open(history_path, "w"))
    with open(os.path.join(DATA, "ledger.json"), "w") as f:
        json.dump(dict(updatedAt=int(time.time()), rpc=RPC, state=state, market=market, plan=plan, lastActions=actions), f, indent=1)
    print(json.dumps(dict(nav=state["nav"], inRange=state["inRange"], position=state["position"], plan=plan, actions=actions)))


if __name__ == "__main__":
    main()
