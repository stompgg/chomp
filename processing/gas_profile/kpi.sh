#!/usr/bin/env bash
# Gas KPIs on the default profile. The numbers come from the values the gas tests record with
# vm.snapshotValue, emitted into the work dir: the tracked snapshots/ are never written. A KPI whose
# snapshot key is missing fails the run. Deltas print against $GAS_WORK/base.json when it exists
# (copy last.json there to set a baseline).
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"; cd "$ROOT"
d="${GAS_WORK:-$(mktemp -d)}"; mkdir -p "$d"; d="$(cd "$d" && pwd)"
rm -rf "$d/snapshots"
FOUNDRY_OUT="$d/out" FOUNDRY_CACHE_PATH="$d/cache" FOUNDRY_SNAPSHOTS="$d/snapshots" \
  FOUNDRY_GAS_SNAPSHOT_EMIT=true FOUNDRY_BUILD_INFO=false \
  forge test --match-path 'test/{MainnetReplayGasTest,StartBattleGasTest,ProdPvPGasBenchmark,DoublesGasBenchmark}.t.sol' \
  -vv > "$d/kpi.txt" 2>&1
grep -E "^Error|FAIL|error\[" "$d/kpi.txt" | head -20
python3 - "$d" <<'P'
import json, os, re, sys
d = sys.argv[1]
# KPI name -> (snapshot file, snapshot key)
KPIS = {
    'singles_reused':         ('MainnetReplayGasTest', 'MainnetReplay_Reused_execGas'),
    'singles_virgin':         ('MainnetReplayGasTest', 'MainnetReplay_Virgin_execGas'),
    'singles_perTurnTx':      ('MainnetReplayGasTest', 'MainnetReplay_PerTurnTx_rawGas'),
    'mega_singles_reused':    ('MainnetReplayGasTest', 'MainnetReplay_Reused_megaEthGas'),
    'mega_singles_virgin':    ('MainnetReplayGasTest', 'MainnetReplay_Virgin_megaEthGas'),
    'mega_singles_perTurnTx': ('MainnetReplayGasTest', 'MainnetReplay_PerTurnTx_megaEthGas'),
    'mega_doubles_replay':    ('MainnetReplayGasTest', 'MainnetDoublesReplay1_Reused_megaEthGas'),
    'doubles_replay':         ('MainnetReplayGasTest', 'MainnetDoublesReplay1_Reused_execGas'),
    'noop_floor':             ('MainnetReplayGasTest', 'SinglesFloor_Noop_perTurn'),
    'sendin':                 ('MainnetReplayGasTest', 'SinglesFloor_SendIn_rawGas'),
    'pvp_bare5':              ('ProdPvPGasBenchmark', 'BuiltinBare_5Turns_coldGas'),
    'dbl_allattack':          ('DoublesGasBenchmark', 'DoublesFloor_AllAttack_perTurn'),
    'mega_cpu_start':         ('MainnetReplayGasTest', 'MainnetCpuGame_Reused_start_megaEthGas'),
    'mega_cpu_play':          ('MainnetReplayGasTest', 'MainnetCpuGame_Reused_play_megaEthGas'),
    'mega_cpu_start_virgin':  ('MainnetReplayGasTest', 'MainnetCpuGame_Virgin_start_megaEthGas'),
    'mega_cpu_play_virgin':   ('MainnetReplayGasTest', 'MainnetCpuGame_Virgin_play_megaEthGas'),
    'start_cold':             ('StartBattleGasTest', 'StartBattle_Cold_coldGas'),
    'start_warmdiff':         ('StartBattleGasTest', 'StartBattle_WarmSteady_coldGas'),
    'start_warmsame':         ('StartBattleGasTest', 'StartBattle_WarmSame_coldGas'),
}
snaps, k, missing = {}, {}, []
for name, (group, key) in KPIS.items():
    if group not in snaps:
        path = f'{d}/snapshots/{group}.json'
        snaps[group] = json.load(open(path)) if os.path.exists(path) else {}
    v = snaps[group].get(key)
    if v is None:
        missing.append(f'{group}.{key}')
    k[name] = int(v) if v is not None else None
a = json.load(open(d + '/out/Engine.sol/Engine.json')); k['engine_bytes'] = (len(a['deployedBytecode']['object']) - 2) // 2
m = re.search(r'(\d+) tests passed, (\d+) failed', open(d + '/kpi.txt').read()); k['tests'] = m.group(0) if m else 'NO RESULT'
prev = json.load(open(d + '/base.json')) if os.path.exists(d + '/base.json') else None
for n, v in k.items():
    if prev and isinstance(v, int) and prev.get(n): print(f'{n:22s} {v:>10} {v-prev[n]:+8d} {(v-prev[n])/prev[n]*100:+6.2f}%')
    else: print(f'{n:22s} {v}')
json.dump(k, open(d + '/last.json', 'w'))
if missing:
    print('MISSING snapshot values (renamed or not emitted): ' + ', '.join(missing), file=sys.stderr)
    sys.exit(1)
if not m or m.group(2) != '0':
    sys.exit(1)
P
status=$?
echo "work dir: $d"
exit "$status"
