# chomp bot benchmark

Write a bot that plays Stomp. 

Score it against a ladder of built-in opponents!

## Quick start

```bash
./bench.sh setup                    # generate the engine + build (~35s on 8 cores)
./bench.sh run --bot greedy         # score a built-in bot
./bench.sh run --bot example        # the worked example you'll copy
```

Requires `python3` (3.11+) and a Rust toolchain. The engine is generated from the Solidity
source rather than committed, which is why there's a build step.

For long runs, `./bench.sh pgo` builds profile-guided binaries into
`transpiler/rs-output/target-pgo/use/release` (~3 min; ~25% fewer instructions, same results).
It needs an `llvm-profdata` matching rustc's LLVM (`rustup component add llvm-tools`, or
`brew install llvm` for Homebrew rust).

## Writing a bot

Copy [`transpiler/strategies-rs/src/example_bot.rs`](transpiler/strategies-rs/src/example_bot.rs).
It is a complete, registered, working bot in about 60 lines — one-ply search over the
forward model, averaged over the opponent's possible replies — and it beats `random` 95% and
plays `greedy` even.

The interface is one method:

```rust
pub trait Bot: Send {
    fn name(&self) -> &'static str;
    fn modes(&self) -> &'static [BattleMode] { &[BattleMode::Singles] }
    fn reset(&mut self) {}
    fn decide(&mut self, ctx: &mut DecisionCtx<'_>) -> Action;
}
```

`ctx` gives you:

| field | what it is |
|---|---|
| `ctx.sim` | the live battle — fork it and play hypotheticals forward |
| `ctx.seat` | which side you're piloting |
| `ctx.mode` | `Singles` or `Doubles` |
| `ctx.view` | position snapshot (singles only; `None` in doubles — read `ctx.sim`) |
| `ctx.peek` | the opponent's move, or `None` in blind mode |
| `ctx.rng` | your private random stream |

To register: add `pub mod my_bot;` to `src/lib.rs`, then a name constant and one `build` arm
in `src/bots.rs`. Then `./bench.sh run --bot my-bot`.

`./bench.sh test` runs a smoke test that plays one game with every registered bot. If your
bot is in the registry, it is covered.

### Guidelines

**Draw only from `ctx.rng`.** Salts are drawn from a
separate one derived from the seed alone, so however much you draw, the battle itself is
unchanged.

**Read the opponent's move only through `ctx.peek`.** In blind mode it is `None`, so a bot
written against the interface cannot accidentally depend on seeing a reveal.

Beyond that, do what you like. Search deep, cache, hand-tune tables, hard-code matchups.

Every game is an **independent 4v4 draft**, redrawn from the mon roster.

## Existing Ladder

 Your row from `./bench.sh run --bot yours` is directly comparable

**Singles**, blind mode, seed `0xbeefcafe`. Intervals ±0.7% to ±3.0%. With no reveal to read,
`greedy` maximizes its mean score over the opponent's legal replies (so blind it *is* `nopeek`,
and their rows and columns match), and `heuristic` / `override` assume the opponent's most
threatening reply in place of the reveal their rules are written around.

| bot | drafts | vs `random` | vs `greedy` | vs `heuristic` | vs `override` | vs `nopeek` | vs `search-d1` |
|---|---|---|---|---|---|---|---|
| `random` | 4000 | 49.1% *(self)* | 5.0% | 6.2% | 5.2% | 5.0% | 7.9% |
| `example` | 4000 | 94.8% | 49.6% | 40.3% | 43.0% | 49.6% | 41.6% |
| `greedy` | 4000 | 94.8% | 50.0% *(self)* | 41.2% | 43.2% | 50.0% | 40.2% |
| `heuristic` | 4000 | 94.6% | 59.0% | 49.6% *(self)* | 49.2% | 59.0% | 50.2% |
| `override` | 4000 | 95.2% | 55.9% | 50.8% | 49.9% *(self)* | 55.9% | 51.2% |
| `nopeek` | 4000 | 94.8% | 50.0% | 41.2% | 43.2% | 50.0% *(self)* | 40.2% |
| `nopeek-wc` | 4000 | 92.8% | 59.3% | 51.4% | 52.1% | 59.3% | 51.3% |
| `search-d1` | 4000 | 92.3% | 59.1% | 50.0% | 50.4% | 59.1% | 50.0% *(self)* |
| `search-d2` | 1000 | 97.7% | 75.9% | 66.9% | 63.8% | 75.9% | 69.9% |

**Doubles**, seed `0xbeefcafe`. Intervals ±0.8% to ±6.8%. (Not re-measured: the doubles bots
do not use the singles pilots above.)

| bot | drafts | vs `doubles-easy` | vs `doubles-medium` | vs `doubles-hard` | vs `doubles-search-d1` |
|---|---|---|---|---|---|
| `doubles-easy` | 4000 | 49.9% *(self)* | 34.1% | 17.3% | 7.8% |
| `doubles-medium` | 4000 | 66.7% | 49.7% *(self)* | 30.6% | 15.6% |
| `doubles-hard` | 4000 | 83.5% | 69.5% | 49.3% *(self)* | 27.6% |
| `doubles-search-d1` | 2000 | 93.3% | 84.6% | 69.9% | 50.2% *(self)* |
| `doubles-search-d2` | 200 | 93.0% | 84.5% | 76.0% | 61.0% |

Check the `drafts` column before comparing rows — `search-d2` costs far more than `greedy` per
decision, so it gets fewer, and `doubles-search-d2` (200 drafts, ±6.8%) is indicative only.

### Information modes

- `--info blind` (default) — genuinely simultaneous. Neither side sees the other's move.
  This is what production play looks like.
- `--info rotate` — one side sees the opponent's move, alternating each game so both seats
  peek equally often. This is for beating up human players :>

### Doubles

```bash
./bench.sh run --bot doubles-hard --mode doubles
```

Two active mons per side; your bot returns `Action::Slots([move, move])` and declares
`modes()` as `Doubles`. Doubles is the mode the shipped CPU actually plays, so improvements
there transfer most directly.

## Measuring mons, not just bots

The same harness answers balance questions. These read `drool/*.csv` and `src/mons/*.json` at
run time from `$CHOMP_ROOT`, so a stat or move edit takes effect on the next run with no rebuild
— point `CHOMP_ROOT` at a scratch copy of the repo to run ablations without touching your tree.

```bash
cd transpiler/rs-output
CHOMP_ROOT=../.. ./target/release/analyze    --games 6000 [--mode doubles] [--p0 greedy --p1 greedy]
CHOMP_ROOT=../.. ./target/release/monprofile --mon Iblivion [--level-effect Baselight --level-cap 3]
CHOMP_ROOT=../.. ./target/release/monprofile --mon Mulong --mode doubles --games 800
CHOMP_ROOT=../.. ./target/release/movevalue  --mon Embursa --move Q5 --events 300
CHOMP_ROOT=../.. ./target/release/mock       --kit --mon Gorillax --inline "Bolt=Lightning/Physical/{50|70}/2/0"
CHOMP_ROOT=../.. ./target/release/teams      --games-per-team 150
```

- **`analyze`** — per-mon win%, active turns, KOs dealt/taken, and the mon-vs-mon KO matrix.
  `--p0`/`--p1` pin the pilots; results shift a lot with bot strength, so state which you used.
- **`monprofile`** — one mon's singles diagnosis, on drafts that always carry it (`--pilot`
  self-play, default `search-shipped`): win rate by opposing mon and the trade while facing it,
  what KOs it, and its action mix by HP band, stamina, speed and (`--level-effect`) an effect's
  stacked level. `--mode doubles` is the doubles diagnostic instead: move usage, survival, and KOs
  per 100 active turns for its *teammates* and *opponents* against a no-target control. That last
  one separates "this mon kills things" from "this mon makes its partner's kills happen".
- **`movevalue`** — is a rarely picked move weak, or does the pilot misjudge it? Where the move was
  legal and the pilot chose something else, both choices are played out with paired rollouts and
  the difference is broken down by HP, stamina, turn, what it was passed over for, and the
  opponent. Positive deltas are pilot blind spots; negative everywhere is a weak move.
- **`mock`** — move what-ifs on matched drafts: `--mon --lane --power …` overlays an inline move's
  fields, `--t2` runs the loop-driven mock moves, `--kit` swaps catalog candidates (`--cands`) or
  parametric inline moves (`--inline`, `{a|b}` grids) into each lane of one mon's kit with a paired
  delta, and `--list` prints every catalog lane's packed fields.
- **`teams`** — the exhaustive team search and main effect described above.

### Watching a long run

`analyze` and `teams` accept `--progress`, which streams the ranked table to **stderr** every 5%
while stdout stays a single clean result table:

```
[ 10% 300/3000] Mulong 61.9 · Volthare 56.2 · Malalien 55.4 · Ekineki 54.7 · …
```

Slicing only moves scheduling boundaries — every game is independently seeded, so output is
byte-identical with and without the flag. `teams` walks a strided permutation when streaming,
because its specs are team-major and consecutive slices would otherwise give a badly biased
partial main effect rather than a merely noisy one.

## Research directions

Some ideas for you to try out:

### Archetype pilots

The bots above all evaluate positions the same way and differ only in search. None of them
plays a **strategy** in the way a human does.

- **Stall.** Stamina is a real resource and resting is a legal action — win by exhausting
  the opponent rather than out-damaging them. The search only learned to rest at all after a
  bug fix, and it gained ~12 points when it did, so this axis is under-explored.
- **Setup sweep.** Stat boosts are multiplicative per source. Find the turn where a boost
  pays for the tempo it costs, then commit.

`override_cpu.rs` is the substrate — it already runs scripted per-mon rules (preferred move,
switch-in move, setup move) with a heuristic fallback.

### Synergy-aware play

`./bench.sh` aside, the tree has an exhaustive team analyser: all C(15,4) = 1365 teams
evaluated against the random-draft field, with synergy read as the *interaction* beyond each
mon's main effect (`src/bin/teams.rs`). Overclock lifting slower attackers shows up there.

Read the main effect with its harness in mind: `teams.rs` pilots **both sides with `greedy` at
depth 0** (blind), so it measures how much a mon lifts a team *against unsophisticated play*, which is
not the same question as `analyze`'s win rate. A mon can be ordinary in one and dominant in the
other — Glob's free once-per-battle damage absorb is worth +25 main-effect points against
`greedy` and ~3 win-rate points against `heuristic`, because only the smarter bot plays around
it. These main-effect figures were measured before blind `greedy` stopped
answering a placeholder move, and have not been re-run.

No bot currently reads its own roster and plays to it. A bot that recognises it drafted a
speed-control core, or a specific two-mon combo, and sequences toward it, is open ground.

### Wall / check exploitation

`src/bin/matrix.rs` computes the static damage-to-KO matrix — who *checks* whom (2HKO and
out-damages) and who *walls* whom (needs 3+ and out-damaged). `src/bin/faceoff.rs` finds the
behavioural version, including walls that never show up as KOs at all: sleep-and-drain and
stamina denial.

Both are offline analyses. A bot that consults that structure mid-game — pivoting to its
check instead of clicking damage — doesn't exist yet.

### Bots humans enjoy losing to

Strength and fun are different targets, and the current difficulty tiers conflate them: easy
and medium are just `hard` taking a random legal action some of the time, so they feel
*erratic* rather than *beatable*. A weak bot that plays a coherent but narrow plan is far
more satisfying to beat than one that flails.

- **Unexploitable rather than strong.** Nash mixing over the per-turn matrix game already
  exists (`BotConfig::search_mixed`, regret matching; no tool flag sets it since `tracesearch`
  folded into `trace`). Measured against fixed bots it *loses* to plain
  maximin — but that is the point: it cannot be pattern-read, which matters against a human
  who plays fifty games and not one.
- **Personality bots.** A pilot that always leads the same mon, always sets up first, or
  always preserves its last mon. Predictable in a way a human can discover and counter,
  which is a better difficulty knob than injecting randomness.
- **Yomi-aware.** `src/bin/yomi.rs` scores how much a position's outcome hinges on guessing
  right. Bluff where it matters, play straight where it doesn't.
