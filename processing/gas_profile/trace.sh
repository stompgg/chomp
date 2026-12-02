#!/bin/zsh
# Opcode trace of the reused mainnet replay batch: dump state just before it, replay the one
# transaction on a throwaway anvil, then attribute gas to Engine source functions.
set -e
HERE="${0:A:h}"; ROOT="${0:A:h:h:h}"; cd "$ROOT"
W="${GAS_WORK:-$(mktemp -d)}"; mkdir -p "$W"; PORT="${GAS_PORT:-8547}"
export GAS_REPO="$ROOT" SCRATCH_STATE="$W/state.json"
sed 's/^solc_version = .*/solc = "solar"/; s/^build_info = true/build_info = false\nfs_permissions = [{ access = "read-write", path = "\/" }]\ngas_snapshot_emit = false/' foundry.toml > "$W/foundry.toml"
cp "$HERE/StateDump.t.sol.txt" test/ScratchFrameCensus.t.sol
trap 'rm -f "$ROOT/test/ScratchFrameCensus.t.sol"; pkill -f "anvil --init $W/genesis.json" 2>/dev/null || true' EXIT
FOUNDRY_CONFIG="$W/foundry.toml" FOUNDRY_OUT="$W/out" FOUNDRY_CACHE_PATH="$W/cache" \
  forge test --match-contract ScratchFrameCensus --match-test test_scratchState -vv > "$W/state.txt" 2>&1 || true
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
(anvil --init "$W/genesis.json" --port $PORT --code-size-limit 100000 --gas-limit 1000000000 --silent > anvil.log 2>&1 &)
for i in {1..20}; do cast block-number --rpc-url http://127.0.0.1:$PORT >/dev/null 2>&1 && break; perl -e 'select(undef,undef,undef,0.5)'; done
curl -s -X POST -H 'content-type: application/json' --data @req.json http://127.0.0.1:$PORT -o trace.json
python3 "$HERE/attribute.py"
python3 "$HERE/rootreads.py"
echo "work dir: $W"
