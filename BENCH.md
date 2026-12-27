# chomp bot benchmark

Write a bot that plays Stomp. 

Score it against a ladder of built-in opponents!

## Quick start

```bash
./bench.sh setup                    # generate the engine + build (~35s on 8 cores)
./bench.sh run --bot greedy         # score a built-in bot
```

Requires `python3` (3.11+) and a Rust toolchain. The engine is generated from the Solidity
source rather than committed, which is why there's a build step.

For long runs, `./bench.sh pgo` builds profile-guided binaries into
`transpiler/rs-output/target-pgo/use/release` (~5 min; same results, 15-25% more games per second).
From then on `./bench.sh run` uses them for as long as the sources they were built from are
unchanged (it warns and falls back to the plain build once they change; `BENCH_PGO=0` forces the
plain build), and `./bench.sh bin` prints the binary `run` would use, for scripts:
`"$(./bench.sh bin)" --bot doubles-hard --mode doubles`. It needs an `llvm-profdata` matching
rustc's LLVM (`rustup component add llvm-tools`, or `brew install llvm` for Homebrew rust).

## Writing a bot

The smallest real bot is `greedy`: [`GreedyBot`](transpiler/strategies-rs/src/bots.rs) wraps
[`greedy::decide_greedy`](transpiler/strategies-rs/src/greedy.rs), a one-ply search over the
forward model (each own action forked against the opponent's revealed move, or averaged over its
legal replies when blind) scored by the linear evaluator. It beats `random` 95%. Start from it.

The interface is one method:

```rust
pub trait Bot: Send {
    fn decide(&mut self, ctx: &mut DecisionCtx<'_>) -> Action;
    // optional: both seats' moves each turn, after both decided
    fn observe(&mut self, _own: Option<Mv>, _opp: Option<Mv>, _flag: u8) {}
}
```

`ctx` gives you:

| field | what it is |
|---|---|
| `ctx.sim` | the live battle — fork it and play hypotheticals forward |
| `ctx.seat` | which side you're piloting |
| `ctx.view` | position snapshot (singles only; `None` in doubles — read `ctx.sim`) |
| `ctx.peek` | the opponent's move, or `None` in blind mode |
| `ctx.rng` | your private random stream |

A fresh bot is built for every game, so per-game state lives in the struct. To register: add
`pub mod my_bot;` to `src/lib.rs`, a `Policy` variant with its `mode` and `build` arms in
`src/config.rs`, and a `("my-bot", Policy::MyBot)` row in its `CONFIGS` table. Then
`./bench.sh run --bot my-bot`. The personas are rows of the same table, e.g.
`("brawler", Search(Some(Style::Arch(Brawler))))`.

`./bench.sh test` runs a smoke test that plays one game with every named CPU. If your bot has a
`CONFIGS` row, it is covered.

### Guidelines

**Draw only from `ctx.rng`.** Salts are drawn from a
separate one derived from the seed alone, so however much you draw, the battle itself is
unchanged.

**Read the opponent's move only through `ctx.peek`.** In blind mode it is `None`, so a bot
written against the interface cannot accidentally depend on seeing a reveal.

Beyond that, do what you like. Search deep, cache, hand-tune tables, hard-code matchups.

Every game is an **independent 4v4 draft**, redrawn from the mon roster.

A game that panics the engine is scored as a draw, and `bench` lists it under the table with its
seed, peek seat, both pilots and both teams, which is enough to rerun that one game.

## Existing Ladder

 Your row from `./bench.sh run --bot yours` is directly comparable

**Singles**, blind mode, seed `0xbeefcafe`. Intervals ±0.7% to ±3.0%. With no reveal to read,
`greedy` maximizes its mean score over the opponent's legal replies, and `heuristic` assumes the
opponent's most threatening reply in place of the reveal its rules are written around. The
ladder's fourth opponent, `search-shipped` (the Hell CPU), is not in this table yet; measure it
with `--info cand`, which is how munch ships it.

| bot | drafts | vs `random` | vs `greedy` | vs `heuristic` |
|---|---|---|---|---|
| `random` | 4000 | 49.1% *(self)* | 5.0% | 6.2% |
| `greedy` | 4000 | 94.8% | 50.0% *(self)* | 41.2% |
| `heuristic` | 4000 | 94.6% | 59.0% | 49.6% *(self)* |

**Doubles**, seed `0xbeefcafe`. Intervals ±0.8% to ±6.8%. (Not re-measured: the doubles bots
do not use the singles pilots above.)

| bot | drafts | vs `doubles-easy` | vs `doubles-medium` | vs `doubles-hard` | vs `doubles-search-d1` |
|---|---|---|---|---|---|
| `doubles-easy` | 4000 | 49.9% *(self)* | 34.1% | 17.3% | 7.8% |
| `doubles-medium` | 4000 | 66.7% | 49.7% *(self)* | 30.6% | 15.6% |
| `doubles-hard` | 4000 | 83.5% | 69.5% | 49.3% *(self)* | 27.6% |
| `doubles-search-d1` | 2000 | 93.3% | 84.6% | 69.9% | 50.2% *(self)* |

Check the `drafts` column before comparing rows: a search costs far more per decision than a
greedy pilot, so it gets fewer.

### Information modes

- `--info blind` (default) — genuinely simultaneous. Neither side sees the other's move.
  This is what production play looks like.
- `--info rotate` — one side sees the opponent's move, alternating each game so both seats
  peek equally often. This is for beating up human players :>
- `--info cand` — the candidate sees the reveal in every game, which is how munch ships the CPU
  (the human commits, then the CPU replies). Deliberately asymmetric.

### Doubles

```bash
./bench.sh run --bot doubles-hard --mode doubles
```

Two active mons per side; your bot returns `Action::Slots([move, move])` (`ctx.view` is
`None`, which is how a bot tells the modes apart). A bot is built fresh for every game, so
per-game state needs no reset. Doubles is the mode the shipped CPU actually plays, so improvements
there transfer most directly.

## Measuring mons, not just bots

The same harness answers balance questions. These read `drool/*.csv` and `src/mons/*.json` at
run time from `$CHOMP_ROOT`, so a stat or move edit takes effect on the next run with no rebuild
— point `CHOMP_ROOT` at a scratch copy of the repo to run ablations without touching your tree.

`bench --events FILE` writes every game it plays as a turn-by-turn log, one JSON line per turn,
and the analyses are short scripts over it. The schema is at the top of
`transpiler/strategies-rs/src/events.rs`. Each turn line holds the actives before the turn (mon
id, HP, stamina, status, boosted), each slot's action (move lane and name, switch target, or
rest), the HP each mon lost, the KOs, the switches and the battlefield effects. Each game ends with
a result line carrying both teams, the winner and the turn count. The table on stdout is the same
with or without the flag.

```bash
cd transpiler/rs-output
CHOMP_ROOT=../.. ./target/release/bench --bot heuristic --vs greedy,search-shipped --games 3000 --events ev.jsonl

# per-mon win% over the games it was drafted in
python3 -c '
import json, sys, collections as C
w, g = C.Counter(), C.Counter()
for l in sys.stdin:
    e = json.loads(l)
    for s, team in enumerate(e.get("teams", [])):
        for m in team: g[m["mon"]] += 1; w[m["mon"]] += e["winner"] == s
for m in sorted(g, key=lambda m: -w[m] / g[m]): print(m, f"{100 * w[m] / g[m]:.1f}%", g[m])' < ev.jsonl

# move / switch / rest mix per pilot
jq -r 'select(.actions) | .pilots as $p | .actions[]
  | [$p[.side], (if .rest then "rest" elif .switch != null then "switch" else "move" end)] | @tsv' ev.jsonl | sort | uniq -c

# KOs credited to the opposing active (the singles proxy; in doubles both opposing actives are named)
jq -r 'select(.kos) | . as $t | .kos[] | . as $k | $t.before[] | select(.side != $k.side)
  | "\(.mon) KOs \($k.mon)"' ev.jsonl | sort | uniq -c | sort -rn

# stalls: games that hit the turn cap
jq -c 'select(.winner == null and .turns != null)' ev.jsonl
```

Mon ids are the `Id` column of `drool/mons.csv`. A persona's strength and novelty against the
shipped search come from the same log: `transpiler/strategies-rs/scripts/state_novelty.py s|d
--mirror=BASE FLOOR CAND...` pairs each run with the shipped mirror on the same drafts (the recipe
is in `transpiler/strategies-rs/notes/PERSONAS.md`, "Evaluating a persona").

### What a mon is worth

A win rate over random drafts treats every team as equally likely. `mon_value.py` instead asks how
the best teams with a mon do against the teams people would bring (method at the top of the script):

```bash
S=transpiler/strategies-rs/scripts/mon_value.py
python3 $S fit model.npz                          # every mon (singles; --mode doubles)
python3 $S move model.npz Aurox "Big Bellow"      # what one move adds to its mon
```

It needs numpy. Rerun `./bench.sh setup` after a contract change, then `fit`.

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

The personas (`persona.rs`, `archetypes.rs`, `plans.rs`) are the substrate: role orderings and
multi-turn plans played through a tolerance band over the Hell search.

### Synergy-aware play

No bot currently reads its own roster and plays to it. A bot that recognises it drafted a
speed-control core, or a specific two-mon combo, and sequences toward it, is open ground.

### Wall / check exploitation

Who *checks* whom (2HKOs and out-damages) and who *walls* whom is a static damage-to-KO
matrix, a few lines over `shared::estimate_damage` (the retired `matrix.rs` computed it; git
history has it). A bot that consults that structure mid-game — pivoting to its check instead of
clicking damage — doesn't exist yet.

### Bots humans enjoy losing to

Strength and fun are different targets, and the current difficulty tiers conflate them: easy
and medium are just `hard` taking a random legal action some of the time, so they feel
*erratic* rather than *beatable*. A weak bot that plays a coherent but narrow plan is far
more satisfying to beat than one that flails.

- **Personality bots.** A pilot that always leads the same mon, always sets up first, or
  always preserves its last mon. Predictable in a way a human can discover and counter,
  which is a better difficulty knob than injecting randomness.
- **Yomi-aware.** Score how much a position's outcome hinges on guessing right (the value of
  knowing the reply, from `greedy::action_grid`). Bluff where it matters, play straight where it
  doesn't.
