# Gas profiling

- `kpi.sh`: gas KPIs on the default profile (replays, floors, PvP, battle start, Engine size). Never
  writes `snapshots/`. Set `GAS_WORK` to keep a work dir; copy its `last.json` to `base.json` to
  print deltas on later runs.
- `trace.sh`: dumps chain state just before the reused mainnet replay batch, replays that one
  transaction on a throwaway anvil (`GAS_PORT`, default 8547) and attributes gas to Engine source
  functions (`attribute.py`) and root-frame storage reads (`rootreads.py`). Needs `pycryptodome`.

`rootreads.py` hardcodes `BattleConfig` slot offsets; update them when the layout changes.
