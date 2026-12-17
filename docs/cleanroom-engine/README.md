# Clean-room Engine rewrite

This folder holds the plan and the working notes for a gas-efficient, fully on-chain, extensible
rewrite of the battle Engine. The engine lives in `src/cleanroom/`; its tests and benchmarks in
`test/cleanroom/`.

## Documents
- **[ARCHITECTURE.md](ARCHITECTURE.md)** is the working plan: the frame kernel, layout, command and
  resolver tiers, storage regions, transaction shapes, kits, migration and milestones. Section 10
  records Owen's decisions; follow them over anything older in the document.
- **[PORTING.md](PORTING.md)** is the guide for re-expressing a legacy mon as a clean-room kit and
  proving it equivalent: the kit model, records, commands, the doubles rules, the representational
  limits and the procedure.
- **[MILESTONE1.md](MILESTONE1.md)** (historical) records the milestone-1 prototype: equivalence on the
  27-entry replay and the gas measured against every criterion at the time.
- **[BRAINSTORM.md](BRAINSTORM.md)** (historical) is the first-principles analysis that led to the plan:
  the measured baseline, the floor model, the levers, and the cost of extensibility.

The two historical documents are kept as written; their numbers and layouts predate later work. For
current figures, run the benchmarks below.

## Where to start
- To port a mon or change a kit, read PORTING.md and an existing kit.
- To change the kernel or a shell, read ARCHITECTURE.md (sections 2-6 and 10), then
  `src/cleanroom/FrameLib.sol`, `Cmd.sol` and `SinglesKernel.sol`.
- Work in a worktree or branch beside the current Engine; don't modify the live Engine.

## Correctness
```bash
FOUNDRY_PROFILE=fast forge test --match-path "test/cleanroom/*.t.sol" --fuzz-runs 1000
```
- `CleanroomEquivalence`: the 27-entry mainnet replay, compared after every entry through both shells.
- `CleanroomDifferential` / `CleanroomDoublesDifferential`: random teams over every species and random
  legal turns on both engines, compared after every turn (singles PvP shell; doubles `TwoSlotKernel`).
  Run them at 3,000 runs before landing kernel or kit changes.

## Benchmarks
The corpus suites are the primary gas measure: each plays 24 seeded games with random teams over all
16 species and legal random moves, so one replay's quirks don't steer tuning. Run them on the default
(optimized) profile; they log and write no snapshots.

```bash
FOUNDRY_GAS_SNAPSHOT_EMIT=false forge test --match-path "test/cleanroom/*Gas*.t.sol" -vv
```

| Suite | Shape | Legacy | Clean room |
|---|---|---:|---:|
| `CleanroomCorpusGas` | singles PvE: one stateless tx per game | 2,192,047 / game | 724,100 / game |
| `CleanroomDoublesCorpusGas` | doubles PvE: one stateless tx per game | 2,890,798 / game | 1,083,109 / game |
| `CleanroomPvpCorpusGas` | singles PvP: signed start, one unsigned tx per turn | 121,428 / turn | 80,079 / turn |
| `CleanroomPvpCorpusGas` (signed) | singles PvP: signed start, one signed compact tx per turn | 125,721 / turn | 86,200 / turn |
| `CleanroomDoublesPvpCorpusGas` | doubles PvP: signed start, one signed compact tx per turn | 212,513 / turn | 132,704 / turn |

Measured 2026-12-17 (std gas; the suites also log MegaETH prices). The single-game suites break one
shape down further:
- `CleanroomGas`: the 27-entry replay as one CPU tx (599,408), marginal and no-op entry costs,
  per-turn PvP, callbacks and size;
- `CleanroomPvpGas`: the replay as a signed PvP game (start, turns, stage-then-drain) and a per-turn
  breakdown into intrinsic, storage, account and execution gas;
- `CleanroomDoublesGas`: one doubles script as a PvE tx and as a signed PvP game;
- `CleanroomCpuGas`: a CPU game against the real `GachaTeamRegistry`, rewards included.

Shared plumbing lives in `CleanroomGasBase` (the measured `_tx`, the corpus team and generator) and
`CleanroomDoublesBase`. A suite's `_cooled()` set is part of its measurement: keep it when refactoring.

## Repo conventions that still apply
See `CLAUDE.md`:
- solar is the only compiler;
- use `FOUNDRY_PROFILE=fast forge test` for correctness;
- measure gas with `processing/gas_profile/kpi.sh` (it never writes snapshots);
- the transpilers follow the Solidity, never the other way round;
- claim savings only from measured full-game A/Bs.
