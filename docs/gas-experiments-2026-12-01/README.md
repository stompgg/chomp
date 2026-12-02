# Gas experiments, 2026-12-01

Prototype patches from the December Engine gas pass that were measured but not merged. Each is
a diff against commit `7e5763f` (the first two commits of `gas/engine-pass-2026-12`); apply
from the repo root with `patch -p0 < file`. Later commits on the branch may conflict.

Numbers are from one 27-turn singles replay on optimized solar 0.3.1. An independent review
reproduced every measured figure below exactly; its corrections are in the last column and the
notes under the table. Patches 06 and 09 from the same run landed on the branch (06 with its
deduction kept checked) and are not kept here.

| Patch | What it does | Measured | Why it is not merged |
|---|---|---|---|
| 01, 02 (stacked) | Reset mon states and the three count/status/steps header words at game over, while warm; a flag lets the next start skip that work | Start after a played game 552,355 -> 498,155; play +3,234 | 5 tests read mon state after game end and need rewriting to observe it in-tx (one, in AuroxTest, guards a real regression). The last per-turn mover pays +44k while the next start saves 54k. At receipt level play is -27,566, not +3,234, because the reset earns refunds |
| 03 | Pooled storage key as a 24-bit index in `BattleData` slot 0, replacing the `battleKeyToStorageKey` entry | Start -22,070; per-turn replay -35,106; bare PvP -10,015; first-ever start +22,228 | A finished battle's key keeps resolving to the recycled config (clear the index at game over), and the uint24 index has no bound check, so indices alias after 2^24 mints (revert at the cap). The one failing test is a naming convention |
| 04 (+ test file) | Measurement slice: a damage tick as a returned command instead of a `dealDamage` callback | Inline move 122,788 vs resolver command 126,457 vs dispatch callback 132,019 per turn; tick callback +419 over command | Breaks Tinderclaws (the resolver flag is per effect, not per step); measurement only. 36 of the replay's 123 callbacks are reads a command cannot replace, so converting every callback saves roughly 36-52k, not the 95-105k first extrapolated |
| 05 | Effects and boost words as fixed arrays | Singles -5,914 | Regenerated Rust bench ran about 4.3x slower (200 greedy games 1.38s -> 5.92s): every sim copies the arrays |
| 08 (on 02) | Rest every per-battle slot at a canonical nonzero value at game over so a whole-game transaction earns refunds | Receipt 1,487,845 -> 1,388,017 against a baseline with leftover state scrambled | Drop as written. About 27.6k of the gain is patch 02's; per-turn play pays about +240k with no refunds to offset it. MegaETH's docs say SSTORE refunds settle in the receipt but are not subtracted from the tracked compute gas, so this raises the counter the compute cap uses |
| 10 | 01+02+08+06+09+03 combined | Start plus play receipt 2,040,200 -> 1,852,585 | Inherits every caveat above |

Not prototyped, computed only, with the review's corrections:

- One contract per mon for its moves and ability: the replay touches 15 callee accounts, not 25,
  so the ceiling is about 18k, not 34k.
- Client-supplied access lists: at most about 20k under Ethereum rules; MegaETH's pricing of
  access-list bytes is undocumented.
- Deriving per-turn salts from one seed in CPU batches: about 9k locally, but MegaETH charges 160
  per nonzero calldata byte and 80 per log byte, so possibly 80k or more there.
- Merging the per-turn transient flags into one word: undecided; it needs per-window read and
  write counts per flag.

Measurement caveats the review found: forge runs with `isolate = true`, so gas deltas already
include the 21,000 base and calldata, and `MainnetReplayGasTest._replayOneTx` adds them again
(about 32.7k on the singles KPI). Forge KPIs also exclude refunds. Replaying the identical game on
the same key makes the transaction receipt about 81k lower than it would be after an unrelated
game. Before/after deltas are unaffected.

`processing/gas_profile/` has the KPI runner and opcode profiler used for these numbers.
