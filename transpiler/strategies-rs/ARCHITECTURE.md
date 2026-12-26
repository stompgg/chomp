# chomp-strategies architecture

Native CPU strategies over the transpiled engine (`rs-output/engine`). There are three layers:
- a runner, which plays a game;
- a study, which plays many games and folds them;
- policies, which decide moves.

The binaries on top include `bench`, `matches` and `replay`.

```
bins     bench (ladder; --events turn log; --pool loadout pools)  replay (munch battle logs)
         matches (an exact list of games, for scripts/mon_value.py)
study    study.rs (Study, bench reducer)  draft.rs (drafts, loadout pools)  events.rs  cli.rs
runner   game.rs (Match, play, Observer, rollout, run_batch)  sim.rs (Sim: engine + forks)  replay.rs
policy   config.rs (CONFIGS, PROMOTED, Policy, Pilot)  bot.rs (Bot, DecisionCtx, Action)  bots.rs
         search.rs greedy.rs heuristic.rs tiers.rs doubles.rs
persona  persona.rs (Style, the tolerance band, settle, the doubles stall guard and added rows)
         archetypes.rs (orderings: Brawler, Countdown; per slot in doubles: Countdown, Hexer)
         plans.rs (the Ramp's plans)  late_bloomer.rs (the doubles-native joint rule)
         solo_lead.rs / duo_lead.rs (lead rules)
         values.rs (value personas: Explorer, Remixers, doubles Maverick)
         texture.rs (the Explorer's board abstraction from the Engine, the field's rarity tables)
         pairing.rs (the field's frozen 6x6 tables of familiar action-category lines, for the Remixers)
         fizzle.rs (dead moves: the check every persona's pick goes through)
eval     evaluator.rs shared.rs view.rs (Seat, Mv, MonSnap/Side snapshots) audit.rs native.rs
         turn_order.rs (the Engine's own scheduler, for munch's CPU oracle)
data     roster.rs (CSV/JSON -> mons, inline move packing)  jsrng.rs (JS-exact rng streams)
scripts  mon_value.py (each mon's worth in the meta, and what a move adds; numpy)
         state_novelty.py (paired win and board / line / joint novelty over --events logs; the
                           texture.rs and pairing.rs tables; standard library only)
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

Observers never see the seat streams, so watching a game cannot change it. `play(m, book, &mut ())`
compiles to the bare loop.

`rollout` plays forward on a scratch fork and restores the live key and timestamp.
The plan personas' selection rollouts use it.

`run_batch` keeps results in input order and turns a panicking item into `Err`. Output is therefore
the same at any thread count.

## Study (`study.rs`, `draft.rs`, `events.rs`)

```rust
pub struct Study { roster, book, mode, games, seed, seed_base, threads, rotate, field, info, pool,
                   drafted_loadouts }
impl Study {
    pub fn from_args(args: &[String], default_games: usize) -> Study;   // the shared flags
    pub fn basket(&self, pairs: &[[Pilot; 2]]) -> Vec<Match>;           // drafts x pairs, info mode, pilot loadouts
    pub fn bench_matches(&self, cand: Pilot, opp: Pilot) -> Vec<Match>; // + --pool on the candidate
    pub fn outcomes(&self, ms: &[Match]) -> Vec<Result<Outcome, String>>;
}
pub fn bench(st: &Study, cand: Pilot, opp: Pilot, events: Option<(usize, &mut String)>) -> BenchRow;
pub fn play_logged(ms: &[Match], first_id: usize, book, threads) -> (Vec<Result<Outcome, String>>, String);
```

**Loadouts.** A draft fixes the mons and their default (or `--rotate`d) loadouts. `Study::basket`
then equips each pilot's own: the doubles Maverick's pinned loadouts (`Policy::loadout`), then a
promoted persona's pool (`Policy::pool`). A pool (`draft::Pool`, text: `Xmon: Somniphobia + Old Vengeance |
default`) lists per mon the requirements a loadout draws from; each draft's draw runs on a stream
keyed by (seed, draft) alone, so the shipped search and a persona on one pool equip alike against
every opponent, and a `--seed-base` floor run keeps them. `bench --pool FILE` re-equips the
candidate's seat from a pool file on top, and `--drafted-loadouts` turns every pilot's own loadouts off.
Each game's result line in the event log lists its equipped moves.

`bench --events FILE` writes `events::EventLog`: one JSON line per turn, schema at the top of
`events.rs`. Per-mon win rates, KO attribution, move mix, stalls and persona novelty are short
scripts over that log (BENCH.md, `scripts/state_novelty.py`). Without the flag, no observer runs.

## Policy (`config.rs`, `bot.rs`)

```rust
pub trait Bot: Send {
    fn decide(&mut self, ctx: &mut DecisionCtx<'_>) -> Action;
    fn observe(&mut self, _own: Option<Mv>, _opp: Option<Mv>, _flag: u8) {}
}
pub enum Policy { Random, Tier(Tier), Greedy, Heuristic, Search(Option<Style>), Value(Values),
                  DoublesGreedy(Difficulty), JointAttack(u8), DoublesSearch, DoublesSparse(Option<Arch>), LateBloomer }
pub struct Pilot { pub name: &'static str, pub policy: Policy }
pub const CONFIGS: &[(&str, Policy)];  // ("search-shipped", Search(None)),
                                        // ("brawler", Search(Some(Style::Arch(Brawler)))), ...
pub const PROMOTED: &[(BattleMode, &[&str])];  // the promoted personas per mode, ladder order
pub fn parse(name: &str) -> Result<Pilot, String>;
```

- `PROMOTED` names the personas that ship: five in singles, four in doubles (notes/PERSONAS.md). A
  promoted persona's loadout pool is part of its policy (`Policy::pool`), so `bench --bot countdown`
  plays it with no flags. The one other persona in `CONFIGS`, `hexer-doubles`, is the documented
  doubles alternate.

- Every name ships to munch, or will (`random` is the baseline, `search-scan` a depth-2 search for wide scans). A policy carries its shipped
  tuning: there are no per-run knobs.
- A name resolves once, at startup. Games carry the `Pilot` by value.
- A persona is the shipped search played in a `persona::Style`. The style wraps the `SearchBot` as
  either an `ArchBot` (a role ordering) or a `PlanBot` (the Ramp's multi-turn plans). Both go through the
  tolerance band in `persona.rs`.
- A doubles persona plays doubles-sparse-shipped through `doubles::sparse_styled`, whose policy gets
  the search's own root (`doubles::JointValues`: candidate joints, d1 guidance, the deepened beam,
  `deepen` and `add_row`). `band_pick` is generic over the `Band` trait (singles `RootValues`,
  doubles `JointValues`). An ordering reads each slot (`archetypes::DoublesArchBot`); the Late
  Bloomer reads both at once (`late_bloomer::LateBloomerBot`). Each orders every legal submission (`doubles::slot_options`),
  adds its preferred joints the candidate generator does not offer, and carries a loop breaker
  (`persona::StallGuard`). The root costs exactly the shipped search's; the rule pays only for the
  rows it asks about.
- No persona plays a dead move (`fizzle.rs`: one that changes nothing against resting, the
  opponent's action held fixed) while a live row is within reach. `band_pick` forbids a dead pick
  and picks again; every final pick goes through `persona::settle` (the band's pick, the shipped
  pick on a turn the rule leaves alone, `persona::plain` for the singles idle turns, and the doubles
  stall guard's `avoid`). Checks are per decision and per row (`RootValues::dead`,
  `JointValues::dead`); the shipped bots never call them.

## Engine access (`sim.rs`, `view.rs`)

- `Sim` owns the transpiled `World` and the live battle key. It provides `new(mode, ...)`,
  `execute`, and hypothetical forks.
- Every fork runs under its own key. A reverting hypothetical (an Engine panic) is contained by
  `Sim::contained`, which resets the transient write gates and restores the decision's fork budget.
  `sim::tests::decisions_leave_the_live_battle_alone` checks that
  a full search-shipped / doubles-sparse-shipped decision leaves the live battle's state untouched.
- `view.rs` reads from one seat's perspective (`Seat`).
- Evaluators and personas read one `Side` snapshot per side per position
  (`read_team` -> `[MonSnap; 8]` plus the active's move words), not a storage lookup per feature.

## Extending

**A CPU.** A new algorithm needs a `Bot` impl, a `Policy` variant (its `mode` and `build` arms)
and a `CONFIGS` row; `every_config_plays` covers it automatically. A new role ordering needs an
`Arch` variant, its arms in `archetypes.rs` (`order`, `band`, and `tooled` / `lead` where it has
tools or a lead rule) and its rows:

```rust
("tactician", Search(Some(Style::Arch(Tactician)))),   // in CONFIGS, singles
("tactician-doubles", DoublesSparse(Some(Tactician))),  // doubles, per slot
```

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
  together with munch's port. One known divergence, to port when munch's CPU is rewritten: a
  doubles double switch here sends the two slots to two different bench mons, on normal turns
  (`side_joint_capped`) and in the forced-switch model (`forced_joint_model`, also Hard's own
  forced turns). munch's `sideJoints` (`slot-search-cpu.ts`) and `forcedSideMoves`
  (`slot-core.ts`) still give both slots the first legal bench, so the second switch is wasted.
- A persona's own work past its root is capped per decision: `search::EXTRA_FORKS` forks in
  singles, `doubles::EXTRA_FORKS` in doubles, counted on `Sim::forks` (never restored) from the
  decision's start (`game::ask` calls `Sim::begin_decision`). Past it the decision plays
  `persona::budget_fallback` (`Band::fallback`). The counts, refusal points and fallbacks are
  part of the persona: a port mirrors them exactly (notes/PERSONAS.md, "Fork budgets").
- `rs-output/strategies` is a copy. Edit this crate, not the copy.
