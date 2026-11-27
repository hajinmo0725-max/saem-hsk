#!/usr/bin/env bash
# End-to-end check on a local chain: real Uniswap V3, the vault, and the agent placing and moving a range.
# Needs Foundry (anvil, forge, cast), python3 and `npm ci`. Uses anvil's public test keys only.
set -euo pipefail
cd "$(dirname "$0")/../.."
PORT=${PORT:-8549}
export HSK_RPC="http://127.0.0.1:$PORT"
LOG=$(mktemp)
export DATA_DIR=${DATA_DIR:-$(mktemp -d)}
anvil --port "$PORT" --chain-id 31337 >"$LOG" 2>&1 &
ANVIL=$!
trap 'kill $ANVIL 2>/dev/null || true' EXIT
for _ in $(seq 1 50); do grep -q "Listening on" "$LOG" && break; sleep 0.2; done
mapfile -t KEYS < <(grep -oE '0x[0-9a-f]{64}' "$LOG" | head -2)
export DEPLOYER_KEY=${KEYS[0]}
export AGENT_KEY=${KEYS[1]}
export AGENT_ADDRESS=$(cast wallet address "$AGENT_KEY")
ME=$(cast wallet address "$DEPLOYER_KEY")
say() { printf '\n== %s\n' "$*"; }
field() { grep -E "^\s*$1 " | awk '{print $NF}' | tail -1; }
tx() { cast send "$@" --rpc-url "$HSK_RPC" --private-key "$DEPLOYER_KEY" >/dev/null; }
warp() { cast rpc evm_increaseTime "$1" --rpc-url "$HSK_RPC" >/dev/null; cast rpc evm_mine --rpc-url "$HSK_RPC" >/dev/null; }
SWAP="exactInputSingle((address,address,uint24,address,uint256,uint256,uint160))"

say "deploy Uniswap V3 fixture"
OUT=$(forge script script/local/LocalFixture.s.sol --rpc-url "$HSK_RPC" --broadcast --slow 2>&1) || { echo "$OUT" | tail -30; exit 1; }
export POOL=$(echo "$OUT" | field POOL) ROUTER=$(echo "$OUT" | field ROUTER) NPM=$(echo "$OUT" | field NPM) BASE_TOKEN=$(echo "$OUT" | field BASE_TOKEN)
ASSET=$(echo "$OUT" | field ASSET)

say "deploy the vault with the production script, fund it with base tokens only"
OUT=$(forge script script/Deploy.s.sol --rpc-url "$HSK_RPC" --broadcast --slow 2>&1) || { echo "$OUT" | tail -30; exit 1; }
export VAULT=$(echo "$OUT" | field RangeVault)
echo "vault $VAULT"
tx "$BASE_TOKEN" "mint(address,uint256)" "$VAULT" 40000000
warp 900

say "cycle 1: rebalance inventory and open the first range"
export CEX_PRICE_NOW=0.0802 CEX_PRICE_PREV=0.0802
python3 agent/run.py | tee /tmp/s1.json
grep -q '"rebalance"' /tmp/s1.json && grep -q '"open"' /tmp/s1.json

say "other traders trade through the range in both directions"
for _ in 1 2 3 4; do
  tx "$ROUTER" "$SWAP" "($BASE_TOKEN,$ASSET,3000,$ME,400000000,0,0)"
  tx "$ROUTER" "$SWAP" "($ASSET,$BASE_TOKEN,3000,$ME,5000000000000000000000,0,0)"
done
warp 3700

say "cycle 2: the market has not moved, so the range stays"
python3 agent/run.py | tee /tmp/s2.json
grep -q '"actions": \[\]' /tmp/s2.json

say "the market jumps about 4% and settles there"
tx "$ROUTER" "$SWAP" "($BASE_TOKEN,$ASSET,3000,$ME,8500000000,0,0)"
warp 900

say "cycle 3: close the stranded range and reopen around the new price"
export CEX_PRICE_NOW=0.0835 CEX_PRICE_PREV=0.0802
python3 agent/run.py | tee /tmp/s3.json
grep -q '"close"' /tmp/s3.json && grep -q '"open"' /tmp/s3.json

say "ledger"
python3 - <<'PY'
import json, os
d = os.environ["DATA_DIR"]
l = json.load(open(os.path.join(d, "ledger.json")))
h = json.load(open(os.path.join(d, "history.json")))
s = l["state"]
print("nav", [x["nav"] for x in h], "fees asset/base", s["feesAsset"], s["feesBase"], "in range", s["inRange"])
print("ranges", [(x["lower"], x["upper"]) for x in h])
assert len(h) == 3 and s["feesAsset"] > 0 and s["feesBase"] > 0 and s["position"]["tokenId"] > 0
assert (h[0]["lower"], h[0]["upper"]) != (h[2]["lower"], h[2]["upper"])
print("e2e ok")
PY
