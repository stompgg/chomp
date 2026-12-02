# Gas experiments, 2026-12-01

Prototype patches from the December Engine gas pass that were measured but not merged. Each is
a diff against commit `7e5763f` (the first two commits of `gas/engine-pass-2026-12`); apply
from the repo root with `patch -p0 < file`. Later commits on the branch may conflict.

Numbers are from one 27-turn singles replay on optimized solar 0.3.1, measured by the experiment
run and not independently reproduced unless noted. Patches 06 and 09 from the same run landed on
the branch and are not kept here.

| Patch | What it does | Measured | Why it is not merged |
|---|---|---|---|
| 01, 02 (stacked) | Reset mon states and the three count/status/steps header words at game over, while warm; a flag lets the next start skip that work | Start after a played game 552,355 -> 498,155; play +3,234 | 5 tests read mon state after game end; must be limited to whole-game batches (per-turn play pays +44k) |
| 03 | Pooled storage key as a 24-bit index in `BattleData` slot 0, replacing the `battleKeyToStorageKey` entry | Start -22,070; per-turn replay -35,106; bare PvP -10,015; first-ever start +22,228 | A finished battle's key keeps resolving to the recycled config; needs the index cleared at game over and a recycled-key hygiene test |
| 04 (+ test file) | Measurement slice: a damage tick as a returned command instead of a `dealDamage` callback | Inline move 122,788 vs resolver command 126,457 vs dispatch callback 132,019 per turn; tick callback +419 over command | Breaks Tinderclaws (the resolver flag is per effect, not per step); measurement only |
| 05 | Effects and boost words as fixed arrays | Singles -5,914 | Regenerated Rust bench ran about 4.3x slower (200 greedy games 1.38s -> 5.92s): every sim copies the arrays |
| 08 (on 02) | Rest every per-battle slot at a canonical nonzero value at game over so a whole-game transaction earns refunds | Receipt 1,487,845 -> 1,388,017 against a baseline with leftover state scrambled | Depends on the target chain paying EIP-3529 refunds (unverified for MegaETH); same post-game-state and batching caveats as 02 |
| 10 | 01+02+08+06+09+03 combined | Start plus play receipt 2,040,200 -> 1,852,585 | Inherits every caveat above |

Not prototyped, computed only: one contract per mon for its moves and ability (about 34k per
batched game from fewer cold accounts), client-supplied access lists (about 14k), deriving
per-turn salts from one seed in CPU batches (about 9k locally). Merging the per-turn transient
flags into one word loses by operation count.

`processing/gas_profile/` has the KPI runner and opcode profiler used for these numbers.
