# Clean-room engine: milestone 1 results

> **Historical.** This records the milestone-1 prototype as measured then. The frame, kits, shells and
> numbers have moved on (the frame is now 69 words; the replay game costs 599,408 std, not 667,673).
> For current figures run the benchmarks listed in [README.md](README.md#benchmarks); for the current
> model read [PORTING.md](PORTING.md) and [ARCHITECTURE.md](ARCHITECTURE.md).

Measured 2026-12-17 on the default (solar, via-IR, 3000 runs) profile with Foundry 1.10.1. All figures
are measured unless marked otherwise. "std" is standard EVM gas per transaction including the 21k
intrinsic and calldata; "Mega" is the same transaction at MegaETH prices (`GasMeasure._megaEthExtra`).

## Verdict

The memory-frame kernel is equivalent to the legacy Engine on every entry of the 27-entry mainnet
replay. It cuts the whole CPU game (start, play, settle) from **1,885,515 to 667,673 std (-64.6%)** and
from 2,185,035 to 793,333 Mega (-63.7%).

That clears the rejection threshold (700k) but misses the pass bar (560k, about -70%) and the target
(400k). ~75% is not reached. The profile says the remaining gap is in the kernel's own bookkeeping, not
in the frame model: with every resolver call made free, the game would still cost about 500k (-73%).

| # | Criterion | Bar | Measured | Result |
|---|---|---|---|---|
| 1 | Equivalence after each of 27 entries | all fields equal | equal through both shells, boosted stats included | **pass** |
| 2 | Stateless game, one tx, reward hook excluded | <= 560k std (target 400k, reject > 700k) | 667,673 std | **fail** (not rejected) |
| 3 | Marginal per entry / no-op turn | <= 14k / <= 3k | 22,153 / 8,947 | **fail** |
| 4 | PvP move-vs-move turn, one tx per entry | <= 80k std, <= 9 cold SLOADs, <= 3 dirty slots | 102,455 std, 12.9 cold SLOADs, 2.6 dirty | **fail** (writes pass) |
| 5 | No callbacks | 0 Tier 2 | 0 callbacks, 101 resolver calls | **pass** |
| 6 | Size, kernel + both shells | <= 24 KB | 13,577 bytes (kits 243-1,325 bytes each) | **pass** |
| 7 | Rust transpile reproduces 1; arena no slower | | not attempted | **not done** |

## What was built

Under `src/cleanroom/` (the live Engine is untouched):

- `FrameLib.sol`: the frame layout of ARCHITECTURE.md section 2 (singles: one CORE word with eight
  24-bit mon lanes, P0/P1, MOVES, EFFSTAT, two STATIC words per mon, 64-bit effect instances four to a
  word, 128-bit boost sources two to a word) and decoders shared by the kernel and the kits.
- `Cmd.sol`: the command set, the resolver CALL word and the return header (section 3).
- `SinglesKernel.sol`: turn sequencing, command applier, effect runner, damage, stat boosts and kit
  dispatch, all over the memory frame.
- `CleanroomEngine.sol`: both shells in one contract. The stateless CPU shell (`playCpuGame` with the
  16-byte seed and 8-byte entries, and `playCpuGameRaw` with 13-byte salts for replays) and the
  storage-backed PvP shell (`startPvp`, `executePvpTurn`; region recycling, no signatures yet). Kits
  are deployed CREATE3-style, so a kit address is two hashes from its id.
- `CleanroomCatalog.sol`: a stand-in for the packed registry catalog (one STATIC_S word per team member,
  one move-pool word per species).
- `kits/`: Embursa, Sofabbi, Inutia, Pengym and Gorillax kits for the mechanics the replay uses.

Tests under `test/cleanroom/`: `CleanroomEquivalence.t.sol` (criterion 1) and `CleanroomGas.t.sol`
(criteria 2-6, run on the default profile; it logs and writes no snapshots).

### The replay uses more than the plan listed

Section 9 named the Embursa burn kits and Q5. Q5 never fires. The replay's call trace exercises five
species: Set Ablaze, Heat Beacon, Snack Break, Hit And Dip, Gachachacha, Deadlift, Initialize, Guest
Feature and Deep Freeze as kit moves; Big Bite, Unexpected Carrot, Pound Ground, Blow and Throw Pebble
in-lane; Tinderclaws, Angery, Carrot Harvest, Post-Workout and Interweaving as abilities; Burn as the
kernel's built-in status.

## Where the gas goes (stateless game, opcode trace)

| Bucket | Gas | Share |
|---|---:|---:|
| Intrinsic and calldata | ~29k | 4% |
| Catalog read (cross-contract call, 15 cold SLOADs) | ~38k | 6% |
| Resolver calls: 101 calls (inside kits ~65k, call opcodes incl. 5 cold kit accounts ~25k, engine-side plumbing ~75k) | ~165k | 25% |
| Effect list: scans, unions, index, finds, appends, removals | ~127k | 19% |
| Stat folds | ~81k | 12% |
| Damage | ~31k | 5% |
| Turn flow, frame accessors, shell, frame build | ~198k | 30% |
| **Total** | **~665k** | |

A warm resolver call costs 530-830 gas including the CALL, which is inside the plan's 0.8-1.5k. The
excess is the number of them: the replay's passive abilities (Tinderclaws on three Embursas, Angery,
Carrot Harvest) and the Heat Beacon `MoveOrder` hooks account for about 70 of the 101.

The battle-wide effect list reaches 20 lanes and the boost list 12 sources in this burn-heavy game.
The plan assumed under 8 effects. Every pass and lookup pays for that.

### Optimisation path (stateless game, std)

Each step kept criterion 1 passing.

| Step | Gas |
|---|---:|
| First equivalent build | 1,138,902 |
| `unchecked` kernel, frame and kit bodies; solar inlining of the frame accessors | 995,232 |
| Effect scans read each word once; fold only the stats a mon's sources touch | 841,473 |
| Kit-address cache fixed (a dirty `address` from assembly defeated it); word-parallel scans; fold in assembly | 767,259 |
| Burn's attack debuff implied by its status nibble (exact: the fold is order-independent); one-pass fold of all five stats; allocation-free keccaks; no loaded-bit check on STATIC reads | 699,166 |
| Per-target effect word index; lazy fold accumulators; word-parallel kit lookups | 681,445 |
| Lane-shift and index-shift lookups | 667,673 |

## PvP turns

Move-vs-move entries average 102,455 std / 156,746 Mega, against 141,202 / 193,197 for the legacy
per-turn path (-27% / -19%). All 27 entries total 2,678,307 std, against 3,415,062 legacy (-22%).

A late-game turn (entry 21) traces at 100.8k:
- 21k intrinsic;
- 13 cold SLOADs (27k): P0, P1 and CORE, both actives' two STATIC words, **four EFFECT words and two
  BOOST words**;
- four SSTOREs (11k);
- about 30k of compute.

The plan's "one EFFECT word per turn" holds only while the list is short. Meeting the 9-read bar
needs each turn to load only the active mons' and the global instances, for example per-lane effect
words or a persisted per-target word index. That is a layout decision for milestone 3, and it trades
against the single-list simplicity of section 2.6.

The measurement uses `vm.cool`, which (per the `GasMeasure` note) re-prices storage but leaves
accounts warm. The state-diff tally counts 2.76 cold kit accounts per move-vs-move turn (legacy: about
4.7 mechanic accounts, BRAINSTORM 1.2), so production numbers would be about 7k higher for the clean
room and about 12k higher for legacy.

## Notes and deviations from the plan

- **Kit ABI.** Kits receive the CALL word followed by the whole frame as calldata (then 50 words,
  1,632 bytes; 69 words today) instead of a selected subset. Calldata to a call costs no gas beyond memory already
  expanded, and it makes capability bits unnecessary except for the PvP shell's lazy STATIC load
  (`CAP_ALL_STATICS`, params bit 11 of a kind-1 move record; Guest Feature sets it).
- **Ability records.** Kind 0 is a self-registering mon-local effect with its steps in params (no
  call; the legacy inline singleton abilities). Kind 1 calls the kit at `AbilityOnSwitchIn`.
- **Shared ids.** Initialize's move and its global transfer effect share one mechanic id, as one
  legacy contract did, so their boost sources merge exactly as before. The same applies to
  Interweaving and Tinderclaws.
- **Burn.** The kernel built-in carries its degree in instance data and reads max HP from the frame.
  Its attack debuff is implied by the status nibble rather than stored as a boost source. That is
  exact, because the source existed exactly while the status did.
- **Overheal** clamps at full HP (divergence 2 of section 14). The replay never overheals.
- **Frame scratch.** The frame has one word before it for the CALL word and nine after it (a
  direct-mapped kit-address cache and the per-target effect word index). The latter two are not
  passed to kits.
- **Tombstones** keep their other bits and set the spare step bit, so a stored EFFECT word never
  returns to zero.
- **Not built:** signatures, stage-then-drain, the reward hook, Tier 0b descriptors, the doubles
  kernel and criterion 7 (Rust transpile and arena).

## What a 75% game would take

Each figure is the bucket it could remove, not a promise.

- **Fewer or cheaper resolver calls (up to ~165k).** The passive abilities could become kernel
  descriptors, which the plan's Tier 0b vocabulary does not yet cover (conditional rolls, boosts on a
  status condition). Engine-side plumbing is ~740 gas per call and could be trimmed.
- **A leaner effect list (up to ~127k).** Per-lane instance words would make each pass touch one or
  two words. This also fixes the PvP read count.
- **Kernel bookkeeping (~198k plus folds).** This is now mostly Solidity call and stack overhead
  spread across accessors. Getting it down means hand-written assembly for the turn loop and the
  dispatch paths.

At roughly a third off each of the three, the game lands near 500-550k (-71% to -73%). 75% (about
470k) would need all three and probably fewer resolver calls than this burn-heavy replay makes. The
plan's 8-16k per entry for kernel plus resolvers measures at 22k on this game.

## Reproduce

```bash
FOUNDRY_PROFILE=fast forge test --match-path test/cleanroom/CleanroomEquivalence.t.sol
```

```bash
FOUNDRY_GAS_SNAPSHOT_EMIT=false forge test --match-path test/cleanroom/CleanroomGas.t.sol -vv
```
