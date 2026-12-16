# Gas profiling

- `kpi.sh`: gas KPIs on the default profile (replays, floors, PvP, battle start, Engine size). Reads
  the `vm.snapshotValue` keys the gas tests emit into `$GAS_WORK/snapshots/` (never the tracked
  `snapshots/`); a KPI whose key is missing fails the run, so rename the `KPIS` entry along with
  the test's key. Set `GAS_WORK` to keep a work dir; copy its `last.json` to `base.json` to
  print deltas on later runs. `mega_*` rows are the same transactions at MegaETH prices (39,000
  extra intrinsic, 160/40 per nonzero/zero calldata byte, 3,750 per log topic, 80 per log byte);
  the other rows are standard EVM gas per transaction.
- `trace.sh`: dumps chain state just before the reused mainnet replay batch, replays that one
  transaction on a throwaway anvil (`GAS_PORT`, default 8547) and attributes gas to Engine source
  functions (`attribute.py`) and root-frame storage reads (`rootreads.py`). Needs `pycryptodome`.
  While it runs, the state-dump template sits in `test/ScratchFrameCensus.t.sol` (gitignored); an
  exit trap removes it, Ctrl-C included.

Both scripts are bash and run from any directory.

`rootreads.py` hardcodes `BattleConfig` slot offsets; update them when the layout changes.
