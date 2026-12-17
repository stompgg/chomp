# chomp-strategies architecture

Native CPU strategies over the transpiled engine (`rs-output/engine`). There are three layers:
- a runner, which plays a game;
- a study, which plays many games and folds them;
- policies, which decide moves.

Two binaries sit on top: `bench` and `replay`.

```
bins     bench (ladder; --events turn log; --team persona sets)   replay (munch battle logs)
study    study.rs (Study, bench reducer)  draft.rs (drafts, persona team sets)  events.rs  cli.rs
runner   game.rs (Match, play, Observer, rollout, run_batch)  sim.rs (Sim: engine + forks)  replay.rs
policy   config.rs (CONFIGS, Policy, Pilot)  bot.rs (Bot, DecisionCtx, BotConfig)  bots.rs
         search.rs nopeek.rs (greedy, nopeek) override_cpu.rs heuristic.rs example_bot.rs doubles.rs
persona  persona.rs (Style, the tolerance band)  archetypes.rs (orderings)  plans.rs (plans)
eval     evaluator.rs shared.rs view.rs (Seat, Mv, MonSnap/Side snapshots) audit.rs native.rs
         turn_order.rs (the Engine's own scheduler, for munch's CPU oracle)
data     roster.rs (CSV/JSON -> mons, inline move packing)  jsrng.rs (JS-exact rng streams)
```

## Runner (`game.rs`)

A game is plain data. Mode is a field: one loop plays both singles and doubles.

```rust
pub struct Match { seed, max_turns, mode: BattleMode, field: Field,
                   teams: [Vec<Mon>; 2], ids: [Vec<u32>; 2], pilots: [Pilot; 2], peek_seat: Option<u8> }
pub fn play(m: &Match, book: &HashMap<String, Address>, obs: &mut impl Observer) -> Outcome;
pub fn rollout<R>(sim: &mut Sim, bots: [&mut dyn Bot; 2], peek_seat: Option<u8>, seats: [JsRng; 2],
                  salt: JsRng, turns: u32, score: impl FnOnce(&mut Sim) -> R) -> Option<R>;
pub fn run_batch<'a, S: Sync, T: Send>(items: &'a [S], threads: usize,
                                       f: impl Fn(&'a S) -> T + Sync) -> Vec<Result<T, String>>;
pub trait Observer {                                      // every hook defaults to a no-op
    fn before_decide(&mut self, sim: &mut Sim, turn: &Turn) {}
    fn before_execute(&mut self, sim: &mut Sim, turn: &Turn) {}
    fn after_execute(&mut self, sim: &mut Sim, turn: &Turn) {}
}
```

Each turn, the private `run_turns` does the following in order:
1. checks the winner;
2. asks each seat, in peek order. Each seat draws from its own stream, and only the peek seat sees
   the reveal;
3. draws salts for the acting sides;
4. calls `Bot::observe`;
5. calls `Sim::execute`.

Observers never see the seat streams, so watching a game cannot change it. The fork counter is
restored after the execute hooks. `play(m, book, &mut ())` compiles to the bare loop.

`rollout` plays forward on a scratch fork and restores the live key, timestamp and fork counter.
The plan personas' selection rollouts use it.

`run_batch` keeps results in input order and turns a panicking item into `Err`. Output is therefore
the same at any thread count.

## Study (`study.rs`, `draft.rs`, `events.rs`)

```rust
pub struct Study { roster, book, mode, games, seed, seed_base, threads, rotate, field, info, cand_teams }
impl Study {
    pub fn from_args(args: &[String], default_games: usize) -> Study;   // the shared flags
    pub fn basket(&self, pairs: &[[Pilot; 2]]) -> Vec<Match>;           // drafts x pairs, info mode
    pub fn outcomes(&self, ms: &[Match]) -> Vec<Result<Outcome, String>>;
}
pub fn bench(st: &Study, cand: Pilot, opp: Pilot, events: Option<(usize, &mut String)>) -> BenchRow;
pub fn play_logged(ms: &[Match], first_id: usize, book, threads) -> (Vec<Result<Outcome, String>>, String);
```

`bench --events FILE` writes `events::EventLog`: one JSON line per turn, schema at the top of
`events.rs`. Per-mon win rates, KO attribution, move mix, stalls and persona trajectories are short
scripts over that log (BENCH.md, notes/PERSONAS.md). Without the flag, no observer runs.

## Policy (`config.rs`, `bot.rs`)

```rust
pub trait Bot: Send {
    fn decide(&mut self, ctx: &mut DecisionCtx<'_>) -> Action;
    fn observe(&mut self, _own: Option<Mv>, _opp: Option<Mv>, _flag: u8) {}
}
pub enum Policy { Random, Example, Greedy, Heuristic, Override, NoPeek, NoPeekWorst, Search,
                  DoublesGreedy, DoublesSearch, DoublesSparse }          // the policies! table
pub struct Pilot { pub name: &'static str, pub policy: Policy, pub cfg: BotConfig }
pub const CONFIGS: &[(&str, &str)];   // ("search-shipped", "search d=3 w=hell shape=munch peek"),
                                       // ("brawler", "search-shipped style=brawler"), ...
pub fn parse(spec: &str) -> Result<Pilot, String>;   // "search-shipped settle=1 f3=0.5"
```

- A spec resolves once, at startup. Games carry the `Pilot` by value.
- Every tool shares one override syntax, listed at the top of `config.rs`: `bench --bot` / `--vs`,
  and `REPLAY_EDITS`.
- A persona is the search policy with `style=NAME`. `persona::Style` wraps the `SearchBot` the config
  describes, as either an `ArchBot` (a role ordering) or a `PlanBot` (multi-turn plans). Both go
  through the tolerance band in `persona.rs`.

## Engine access (`sim.rs`, `view.rs`)

- `Sim` owns the transpiled `World` and the live battle key. It provides `new(mode, ...)`,
  `execute`, and hypothetical forks.
- Every fork runs under its own key. `sim::tests::decisions_leave_the_live_battle_alone` checks that
  a full search-shipped / doubles-sparse-shipped decision leaves the live battle's state untouched.
- `view.rs` reads from one seat's perspective (`Seat`).
- Evaluators and personas read one `Side` snapshot per side per position
  (`read_team` -> `[MonSnap; 8]` plus the active's move words), not a storage lookup per feature.

## Extending

**A CPU config.** If an existing policy can express it, add one row to `CONFIGS`. The tests
`configs_resolve` and `every_config_plays` cover it automatically.

```rust
("search-wide", "search d=2 shape=full settle=1"),   // in CONFIGS
```

A new algorithm needs a `Bot` impl, one line in `policies!` and one arm in `Policy::build`. A new
persona style needs a `Style` variant and its row.

**A reducer or analysis.** First, try a script over `bench --events`. In Rust, an observer plus
`play`:

```rust
#[derive(Default)] struct Turns(u32);
impl Observer for Turns { fn after_execute(&mut self, _: &mut Sim, _: &Turn) { self.0 += 1; } }
let st = Study::from_args(&args, 1000);
let ms = st.basket(&[[Pilot::named("greedy"), Pilot::named("heuristic")]]);
let total: u32 = run_batch(&ms, st.threads, |m| { let mut t = Turns(0); play(m, &st.book, &mut t); t.0 })
    .into_iter().flatten().sum();
println!("mean turns {:.1}", total as f64 / ms.len() as f64);
```

**An observer hook.** Add a defaulted method on `Observer` and call it from `run_turns`:

```rust
fn after_salts(&mut self, _sim: &mut Sim, _turn: &Turn) {}   // game.rs, in trait Observer
obs.after_salts(sim, &turn);                                 // run_turns, after the salt loop
```

Existing observers keep compiling unchanged.

## Invariants

- Output is deterministic for a given seed at any `--threads`. Each bot and the salts draw from
  their own JS-exact `JsRng` stream.
- The shipped CPUs (`search-shipped`, `doubles-sparse-shipped`) mirror munch. Change them only
  together with munch's port.
- `rs-output/strategies` is a copy. Edit this crate, not the copy.
