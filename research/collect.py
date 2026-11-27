#!/usr/bin/env python3
"""Collect HSKSwap WHSK/USDT pool history and reference prices for the backtest.

Read-only: public JSON-RPC and public market-data endpoints, no keys. Standard library only.
Writes CSV/JSON into ./data so the analysis can be reproduced from the repository.
"""
import csv
import json
import os
import sys
import time
import urllib.request

RPC = os.environ.get("HSK_RPC", "https://mainnet.hsk.xyz")
POOL = "0x4ff515761864e7838B0AdB8b5b2B8B7A068905dC"
FACTORY = "0x972cA9D1662F5e029cD18327D29026532E84c742"
ROUTER = "0x2c16f75b95Cf1390c328aB70e2CEE7f4b80bD8F3"
NPM = "0xDF0A9b833Db0E4CeEa103A4408f3B68e7FC0cad5"
DAYS = int(os.environ.get("DAYS", "45"))
BLOCK_SECONDS = 2
OUT = os.environ.get("OUT_DIR", "data")

TOPIC_SWAP = "0xc42079f94a6350d7e6235f29174924f928cc2ac818eb64fed8004e115fbcca67"
TOPIC_MINT = "0x7a53080ba414158be7ec69b987b5fb7d07dee101fe85488f0853ae16239d0bde"
TOPIC_BURN = "0x0c396cd989a39f4459b5fa1aed6a9a8dcdbc45908acfab67e028af6ed5c7d0a8"

UA = {"Content-Type": "application/json", "User-Agent": "Mozilla/5.0 (research; read-only)"}


def rpc(method, params, tries=4):
    body = json.dumps({"jsonrpc": "2.0", "id": 1, "method": method, "params": params}).encode()
    last = None
    for attempt in range(tries):
        try:
            with urllib.request.urlopen(urllib.request.Request(RPC, data=body, headers=UA), timeout=60) as r:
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


def word(hexdata, i):
    return hexdata[2 + 64 * i: 2 + 64 * (i + 1)]


def sint(h, bits=256):
    v = int(h, 16)
    return v - (1 << bits) if v >> (bits - 1) else v


def get_json(url):
    with urllib.request.urlopen(urllib.request.Request(url, headers=UA), timeout=30) as r:
        return json.load(r)


def preflight():
    slot0 = call(POOL, "0x3850c7bd")
    info = {
        "rpc": RPC,
        "chainId": int(rpc("eth_chainId", []), 16),
        "gasPriceWei": int(rpc("eth_gasPrice", []), 16),
        "pool": POOL,
        "token0": "0x" + word(call(POOL, "0x0dfe1681"), 0)[24:],
        "token1": "0x" + word(call(POOL, "0xd21220a7"), 0)[24:],
        "fee": int(call(POOL, "0xddca3f43"), 16),
        "tickSpacing": int(call(POOL, "0xd0c93a7c"), 16),
        "poolFactory": "0x" + word(call(POOL, "0xc45a0155"), 0)[24:],
        "liquidity": int(call(POOL, "0x1a686502"), 16),
        "sqrtPriceX96": int(word(slot0, 0), 16),
        "tick": sint(word(slot0, 1)),
        "observationIndex": int(word(slot0, 2), 16),
        "observationCardinality": int(word(slot0, 3), 16),
        "observationCardinalityNext": int(word(slot0, 4), 16),
        "slot0Words": (len(slot0) - 2) // 64,
        "routerFactory": "0x" + word(call(ROUTER, "0xc45a0155"), 0)[24:],
        "npmFactory": "0x" + word(call(NPM, "0xc45a0155"), 0)[24:],
    }
    code = rpc("eth_getCode", [ROUTER, "latest"])
    info["routerHasExactInputSingle02"] = "04e45aaf" in code
    info["expectedFactory"] = FACTORY.lower()
    return info


def collect_logs(start, head):
    swaps, liq = [], []
    step, b, fails = 20000, start, 0
    while b <= head:
        e = min(b + step - 1, head)
        try:
            logs = rpc("eth_getLogs", [{"address": POOL, "fromBlock": hex(b), "toBlock": hex(e)}], tries=2)
        except Exception as ex:  # noqa: BLE001
            fails += 1
            step = max(500, step // 2)
            if fails > 40:
                raise RuntimeError("getLogs keeps failing: %s" % ex)
            continue
        for l in logs:
            blk = int(l["blockNumber"], 16)
            t0 = l["topics"][0]
            d = l["data"]
            if t0 == TOPIC_SWAP:
                swaps.append([blk, 0, sint(word(d, 4)), sint(word(d, 0)), sint(word(d, 1)), int(word(d, 2), 16),
                              int(word(d, 3), 16), "0x" + l["topics"][2][-40:], l["transactionHash"]])
            elif t0 in (TOPIC_MINT, TOPIC_BURN):
                is_mint = t0 == TOPIC_MINT
                off = 1 if is_mint else 0
                liq.append([blk, 0, "mint" if is_mint else "burn", "0x" + l["topics"][1][-40:],
                            sint(l["topics"][2]), sint(l["topics"][3]), int(word(d, off), 16),
                            int(word(d, off + 1), 16), int(word(d, off + 2), 16), l["transactionHash"]])
        b = e + 1
    return swaps, liq, step, fails


def gate_candles(frm, to, interval="5m", secs=300):
    rows = {}
    cur = frm
    while cur < to:
        end = min(cur + 990 * secs, to)
        url = ("https://api.gateio.ws/api/v4/spot/candlesticks?currency_pair=HSK_USDT&interval=%s&from=%d&to=%d"
               % (interval, cur, end))
        for c in get_json(url):
            rows[int(c[0])] = [int(c[0]), c[5], c[3], c[4], c[2], c[1]]  # ts, open, high, low, close, quote volume
        cur = end + secs
        time.sleep(0.2)
    return [rows[k] for k in sorted(rows)]


def kucoin_candles(frm, to):
    rows = {}
    cur = frm
    while cur < to:
        end = min(cur + 1400 * 300, to)
        url = "https://api.kucoin.com/api/v1/market/candles?type=5min&symbol=HSK-USDT&startAt=%d&endAt=%d" % (cur, end)
        for c in get_json(url).get("data") or []:
            rows[int(c[0])] = [int(c[0]), c[1], c[3], c[4], c[2], c[6]]  # ts, open, high, low, close, turnover
        cur = end
        time.sleep(0.3)
    return [rows[k] for k in sorted(rows)]


def mexc_candles(frm, to):
    rows = {}
    cur = frm
    while cur < to:
        url = "https://api.mexc.com/api/v3/klines?symbol=HSKUSDT&interval=5m&limit=1000&startTime=%d" % (cur * 1000)
        got = get_json(url)
        if not got:
            break
        for c in got:
            rows[int(c[0]) // 1000] = [int(c[0]) // 1000, c[1], c[2], c[3], c[4], c[7]]
        nxt = int(got[-1][0]) // 1000 + 300
        if nxt <= cur:
            break
        cur = nxt
        time.sleep(0.2)
    return [rows[k] for k in sorted(rows)]


def write_csv(name, header, rows):
    with open(os.path.join(OUT, name), "w", newline="") as f:
        w = csv.writer(f)
        w.writerow(header)
        w.writerows(rows)


def main():
    os.makedirs(OUT, exist_ok=True)
    summary = {"collectedAt": int(time.time()), "days": DAYS}

    pre = preflight()
    with open(os.path.join(OUT, "preflight.json"), "w") as f:
        json.dump(pre, f, indent=2)
    print("preflight", json.dumps(pre))

    head = int(rpc("eth_blockNumber", []), 16)
    head_ts = int(rpc("eth_getBlockByNumber", [hex(head), False])["timestamp"], 16)
    start = head - DAYS * 86400 // BLOCK_SECONDS
    start_ts = int(rpc("eth_getBlockByNumber", [hex(start), False])["timestamp"], 16)
    drift = (head_ts - start_ts) - (head - start) * BLOCK_SECONDS
    summary.update(headBlock=head, headTs=head_ts, startBlock=start, startTs=start_ts, blockTimeDriftSeconds=drift)

    swaps, liq, step, fails = collect_logs(start, head)
    for row in swaps + liq:
        row[1] = head_ts - (head - row[0]) * BLOCK_SECONDS
    write_csv("swaps.csv", ["block", "ts", "tick", "amount0", "amount1", "sqrtPriceX96", "liquidity", "recipient", "tx"], swaps)
    write_csv("liquidity_events.csv",
              ["block", "ts", "type", "owner", "tickLower", "tickUpper", "liquidity", "amount0", "amount1", "tx"], liq)
    summary.update(swaps=len(swaps), liquidityEvents=len(liq), finalLogStep=step, logFailures=fails)

    for name, fn in (("gate", lambda: gate_candles(start_ts, head_ts)), ("kucoin", lambda: kucoin_candles(start_ts, head_ts)),
                     ("mexc", lambda: mexc_candles(start_ts, head_ts))):
        try:
            rows = fn()
            write_csv("cex_%s_5m.csv" % name, ["ts", "open", "high", "low", "close", "quoteVolume"], rows)
            summary["cex_" + name] = len(rows)
        except Exception as ex:  # noqa: BLE001
            summary["cex_" + name] = "error: %s" % ex

    with open(os.path.join(OUT, "summary.json"), "w") as f:
        json.dump(summary, f, indent=2)
    print("summary", json.dumps(summary))
    if not swaps:
        sys.exit("no swaps collected")


if __name__ == "__main__":
    main()
