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
- `CleanroomDifferential` / `CleanroomDoublesDifferential`: random teams over every species (random
  facets and move picks) and random legal turns on both engines, compared after every turn (singles PvP shell; doubles `TwoSlotKernel`).
  Run them at 3,000 runs before landing kernel or kit changes.

## Benchmarks
The corpus suites are the primary gas measure: each plays 24 seeded games with random teams over all
16 species and legal random moves, so one replay's quirks don't steer tuning.
- Species are dealt from a seeded deck per block of 12 games (`CleanroomGasBase._corpusGame`), so each
  species fills the same number of team slots: 12 in a 24-game corpus. A deck holds six copies of each
  species, so a team can still repeat one, as with independent draws. Any game reproduces from the corpus
  seed and its index alone.
- Each corpus mon has a random facet (0-12) and four distinct moves drawn from its species' whole pool
  in a random order (`_randomTeam`), so every pool move and facet is played.
- The move picker (`CleanroomReplayBase._weightedSlot`, used by both corpus generators and the singles
  differential) skips moves the mon can't afford and picks a status move twice as often when its target
  has no status. Status moves come from `test/cleanroom/CorpusMoveTags.sol`, generated from
  `drool/moves.csv` by `processing/cleanroom/generateCorpusMoveTags.py` (the rule is in its docstring).
  Switch and rest rates are unchanged. Every corpus suite checks
that legacy and the clean room reach the same winner in each game. Run them on the default (optimized)
profile; they log and write no snapshots.

```bash
FOUNDRY_GAS_SNAPSHOT_EMIT=false forge test --match-path "test/cleanroom/*Gas*.t.sol" -vv
```

| Suite | Shape | Legacy | Clean room |
|---|---|---:|---:|
| `CleanroomCorpusGas` | singles PvE: one stateless tx per game | 2,397,428 / game | 821,864 / game |
| `CleanroomDoublesCorpusGas` | doubles PvE: one stateless tx per game | 2,935,261 / game | 1,100,870 / game |
| `CleanroomPvpCorpusGas` | singles PvP: signed start, one unsigned tx per turn | 120,036 / turn | 79,542 / turn |
| `CleanroomPvpCorpusGas` (signed) | singles PvP: signed start, one signed compact tx per turn | 124,821 / turn | 85,908 / turn |
| `CleanroomDoublesPvpCorpusGas` | doubles PvP: signed start, one signed compact tx per turn | 206,285 / turn | 129,595 / turn |

Measured 2026-12-17 on the widened corpus (std gas; the suites also log MegaETH prices). The corpus
games run 1,012 singles PvE turns, 1,086 singles PvP turns and 584 doubles turns; per-game figures
move with the corpus, so compare per-turn figures and the legacy ratio across corpus changes.

`CORPUS_COVERAGE=true` makes the generators mirror each game on the clean room and the corpus suites
print what their games covered: team slots per species and facet, each (species, pool position)
move's team slots and times chosen, acting choices, the share of turns each status is present and
its onsets, and boost sources and effect instances per turn. It adds test gas: on the fast profile
pass `--gas-limit 4000000000`, and measure with it off.

Test-gas headroom: the corpus loops release each game's memory before the next (`_memMark` /
`_memRelease`), so test gas grows linearly with games. The signed singles PvP corpus test, the largest,
uses 0.88B of the 1.07B per-test gas limit on the fast profile, room for about 29 games; the other
corpus tests use 0.44-0.72B.

The single-game suites break one shape down further:
- `CleanroomGas`: the 27-entry replay as one CPU tx, marginal and no-op entry costs,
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
