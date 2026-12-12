#!/bin/zsh
# Gas KPIs on the default profile. Never writes snapshots. Deltas print against $GAS_WORK/base.json
# when it exists (copy last.json there to set a baseline).
ROOT="${0:A:h:h:h}"; cd "$ROOT"
d="${GAS_WORK:-$(mktemp -d)}"; mkdir -p "$d"
FOUNDRY_OUT="$d/out" FOUNDRY_CACHE_PATH="$d/cache" FOUNDRY_GAS_SNAPSHOT_EMIT=false FOUNDRY_BUILD_INFO=false \
  forge test --match-contract 'MainnetReplayGasTest|StartBattleGasTest|ProdPvPGasBenchmark|DoublesGasBenchmark' -vv > "$d/kpi.txt" 2>&1
grep -E "^Error|FAIL|error\[" "$d/kpi.txt" | head -20
python3 - "$d" <<'P'
import re,sys,json,os
d=sys.argv[1]; t=open(d+'/kpi.txt').read()
def g(pat,i=0):
    m=re.findall(pat,t); return int(m[i]) if len(m)>i else None
k={
 'singles_reused':g(r'REUSED storageKey \(steady state\)\s+execGas : (\d+)'),
 'singles_virgin':g(r'VIRGIN storageKey.*execGas : (\d+)'),
 'singles_perTurnTx':g(r'PER-TURN replay.*rawGas : (\d+)'),
 'mega_singles_reused':g(r'REUSED storageKey at MegaETH prices\s+: (\d+)'),
 'mega_singles_virgin':g(r'VIRGIN storageKey at MegaETH prices\s+: (\d+)'),
 'mega_singles_perTurnTx':g(r'PER-TURN replay.*megaEthGas : (\d+)'),
 'mega_doubles_replay':g(r'DOUBLES reused at MegaETH prices\s+: (\d+)'),
 'doubles_replay':g(r'\n\s+execGas\s+: (\d+)'),
 'noop_floor':g(r'floor per no-op turn.*: (\d+)'),
 'sendin':g(r'send-in turn.*: (\d+)'),
 'pvp_bare5':g(r'bare 5 turns.*: (\d+)'),
 'dbl_allattack':g(r'all attack total/per turn: \d+ (\d+)'),
 'start_cold':g(r'confirmBattle->startBattle gas\s+: (\d+)',0),
 'start_warmdiff':g(r'confirmBattle->startBattle gas\s+: (\d+)',1),
 'start_warmsame':g(r'confirmBattle->startBattle gas\s+: (\d+)',2),
}
a=json.load(open(d+'/out/Engine.sol/Engine.json')); k['engine_bytes']=(len(a['deployedBytecode']['object'])-2)//2
m=re.search(r'(\d+) tests passed, (\d+) failed',t); k['tests']=m.group(0) if m else 'NO RESULT'
prev=json.load(open(d+'/base.json')) if os.path.exists(d+'/base.json') else None
for n,v in k.items():
    if prev and isinstance(v,int) and prev.get(n): print(f'{n:18s} {v:>10} {v-prev[n]:+8d} {(v-prev[n])/prev[n]*100:+6.2f}%')
    else: print(f'{n:18s} {v}')
json.dump(k,open(d+'/last.json','w'))
P
echo "work dir: $d"
