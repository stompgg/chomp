#!/usr/bin/env bash
# Opcode trace of the reused mainnet replay batch: dump state just before it, replay the one
# transaction on a throwaway anvil, then attribute gas to Engine source functions.
#
# forge only compiles tests under test/, so the state-dump template is copied there for the run as
# test/ScratchFrameCensus.t.sol (gitignored). The trap removes it on any exit, including Ctrl-C.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"; ROOT="$(cd "$HERE/../.." && pwd)"; cd "$ROOT"
W="${GAS_WORK:-$(mktemp -d)}"; mkdir -p "$W"; W="$(cd "$W" && pwd)"; PORT="${GAS_PORT:-8547}"
SCRATCH_TEST="$ROOT/test/ScratchFrameCensus.t.sol"
export GAS_REPO="$ROOT" SCRATCH_STATE="$W/state.json"
cleanup() { rm -f "$SCRATCH_TEST"; pkill -f "anvil --init $W/genesis.json" 2>/dev/null || true; }
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP
sed 's/^build_info = true/build_info = false\nfs_permissions = [{ access = "read-write", path = "\/" }]\ngas_snapshot_emit = false/' foundry.toml > "$W/foundry.toml"
cp "$HERE/StateDump.t.sol.txt" "$SCRATCH_TEST"
FOUNDRY_CONFIG="$W/foundry.toml" FOUNDRY_OUT="$W/out" FOUNDRY_CACHE_PATH="$W/cache" \
  forge test --match-path test/ScratchFrameCensus.t.sol --match-test test_scratchState -vv > "$W/state.txt" 2>&1 || true
grep -q "PASS" "$W/state.txt" || { tail -20 "$W/state.txt"; exit 1; }
cd "$W"
python3 - <<'P'
import json
st=json.load(open('state.json'))
cfg={k:0 for k in ("homesteadBlock","eip150Block","eip155Block","eip158Block","byzantiumBlock","constantinopleBlock","petersburgBlock","istanbulBlock","berlinBlock","londonBlock","shanghaiTime","cancunTime","pragueTime","terminalTotalDifficulty")}
cfg["chainId"]=31337
json.dump({"config":cfg,"nonce":"0x0","timestamp":"0x64","gasLimit":"0x3b9aca00","difficulty":"0x0","alloc":st},open('genesis.json','w'))
m={}
for l in open('state.txt'):
    p=l.split()
    if len(p)>=3 and p[0]=='META': m[p[1]]=p[2]
json.dump(m,open('meta.json','w'))
json.dump({"jsonrpc":"2.0","id":1,"method":"debug_traceCall","params":[{"from":m['from'],"to":m['engine'],"data":m['data'],"gas":"0x1c9c380"},"latest",{"disableStorage":True,"disableStack":False,"enableMemory":False}]},open('req.json','w'))
P
(anvil --init "$W/genesis.json" --port "$PORT" --code-size-limit 100000 --gas-limit 1000000000 --silent > anvil.log 2>&1 &)
for _ in {1..20}; do cast block-number --rpc-url "http://127.0.0.1:$PORT" >/dev/null 2>&1 && break; sleep 0.5; done
curl -s -X POST -H 'content-type: application/json' --data @req.json "http://127.0.0.1:$PORT" -o trace.json
python3 "$HERE/attribute.py"
python3 "$HERE/rootreads.py"
echo "work dir: $W"
