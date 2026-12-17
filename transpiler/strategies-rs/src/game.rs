//! Game loop + batch runner — the seating/peek/salt semantics munch's
//! arena also implements (`sim-tests/arena/game.ts`), driving [`Sim`]
//! natively.
//!
//! RNG stream discipline: each seat draws from its own stream; the seat
//! without the reveal decides first (p0 in blind mode), then the other, given
//! the reveal only if it is the spec's peek seat; then salts are drawn ONLY
//! for acting sides, p0 before p1. Every game variant (trace rows,
//! instrumented, narration) is a set of [`TurnHooks`] on the
//! one loop in [`run_turns`], so they all play exactly the games `play_game` does.

use std::collections::HashMap;
use std::panic::{catch_unwind, AssertUnwindSafe};

use chomp_engine::Engine;
use chomp_engine::Structs::Mon;
use chomp_rt::{Address, B256};

use crate::bot::{Bot, BotConfig, DecisionCtx};
use crate::bots;
use crate::greedy;
use crate::jsrng::{derive, random_salt, JsRng, STREAM_P0, STREAM_P1, STREAM_SALT};
use crate::sim::{Field, Sim};
use crate::view::{
    active_mon_indices, capture_view, ko_bitmap, mon_current_hp, mon_max_hp,
    Mv, Seat, NO_OP_INDEX, SWITCH_MOVE_INDEX, VCPU, VOPP,
};

/// A seat's bot, named by its registry key (see [`crate::bots::NAMES`]).
pub type BotName = &'static str;

#[derive(Clone)]
pub struct GameSpec {
    pub seed: u32,
    pub max_turns: u32,
    pub mons_per_team: u64,
    pub p0_team: Vec<Mon>,
    pub p1_team: Vec<Mon>,
    /// Global mon-ids per team slot (parallel to p0_team/p1_team) — lets the CPU
    /// look up per-mon config by identity. Empty to disable (config stays inert).
    pub p0_ids: Vec<u32>,
    pub p1_ids: Vec<u32>,
    /// Per-seat pilot: the bot and its config (weights, search depth / peek / mix / shape).
    pub p0: SeatSpec,
    pub p1: SeatSpec,
    /// Battlefield field installed by the battle's ruleset (daily-challenge shape);
    /// `Field::None` is the plain inline-regen ruleset every other game uses.
    pub field: Field,
    /// Which seat sees the opponent's move this game. `None` is blind mode —
    /// genuinely simultaneous, and what production play looks like. The seat
    /// without the reveal always decides first, so the peeker sees a real move
    /// rather than a stale one.
    pub peek_seat: Option<u8>,
}

/// One seat's pilot. `cfg` carries the evaluator weights (a candidate weight vector can face a
/// baseline in the same game) and the search overrides: a nonzero `search_depth` turns any
/// non-pinned bot into maximin search at that depth, `search_peek` best-responds to the reveal at
/// the root, and `search_opts` is the search shape (its default is the full-width search, not the
/// shipped one).
#[derive(Clone, Copy, Debug)]
pub struct SeatSpec {
    pub strategy: BotName,
    pub cfg: BotConfig,
}

impl SeatSpec {
    /// `strategy` with the default config.
    pub fn new(strategy: BotName) -> Self {
        SeatSpec { strategy, cfg: BotConfig::default() }
    }
}

/// One game's generators: one per seat plus the engine's salt stream.
///
/// Seats draw from their own stream so a bot's draw count cannot shift the
/// battle or its opponent — same seed means the same salts whoever pilots,
/// which is what makes two bots comparable on one seed.
#[derive(Clone, Copy)]
struct GameRngs {
    p0: JsRng,
    p1: JsRng,
    salt: JsRng,
}

impl GameRngs {
    fn seat_mut(&mut self, i: usize) -> &mut JsRng {
        if i == 0 {
            &mut self.p0
        } else {
            &mut self.p1
        }
    }

    fn new(seed: u32) -> GameRngs {
        GameRngs {
            p0: derive(seed, STREAM_P0),
            p1: derive(seed, STREAM_P1),
            salt: derive(seed, STREAM_SALT),
        }
    }
}

/// One turn's submitted moves (physical p0/p1; None = side didn't act).
#[derive(Clone, Copy, Debug)]
pub struct TurnTrace {
    pub p0: Option<Mv>,
    pub p1: Option<Mv>,
}

pub struct GameOutcome {
    /// 0 / 1, or None for a turn-cap draw (stalemate).
    pub winner_seat: Option<u8>,
    pub turns: u32,
    /// Per-turn submissions when tracing.
    pub trace: Vec<TurnTrace>,
}

struct SeatState {
    seat: Seat,
    bot: Box<dyn Bot>,
}

/// The two seats for a pair of pilots.
fn build_seats(pilots: [(BotName, BotConfig); 2]) -> [SeatState; 2] {
    let [(n0, c0), (n1, c1)] = pilots;
    let build = |cpu: u8, name: BotName, cfg: BotConfig| SeatState {
        seat: Seat { cpu },
        bot: bots::build(name, cfg).unwrap_or_else(|| panic!("unknown bot {name:?}")),
    };
    [build(0, n0, c0), build(1, n1, c1)]
}

/// The two seats for a spec — the one place per-seat bot config gets wired in.
fn init_seats(spec: &GameSpec) -> [SeatState; 2] {
    build_seats([(spec.p0.strategy, spec.p0.cfg), (spec.p1.strategy, spec.p1.cfg)])
}

fn decide_one(sim: &mut Sim, s: &mut SeatState, peek: Option<Mv>, rng: &mut JsRng) -> Mv {
    let view = capture_view(sim, s.seat, sim.battle_key);
    let mut ctx = DecisionCtx {
        sim,
        seat: s.seat,
        view: Some(&view),
        peek,
        rng,
    };
    s.bot.decide(&mut ctx).single()
}

/// Observation points of the turn loop ([`run_turns`]). Every method defaults to doing nothing,
/// so a game variant implements only what it records. A hook may fork the live state but must
/// restore `sim.battle_key` and dispose what it creates; only [`TurnHooks::decide`] may draw from
/// a seat's stream.
trait TurnHooks {
    /// Top of every turn, before the winner check (so also on the turn that finds the game over).
    fn turn_start(&mut self, _sim: &mut Sim, _t: u32) {}
    /// After the winner check, before either seat decides. `flag` is the engine's switch flag;
    /// `rngs` are copies of the two seat streams (draw from a copy to leave the game unperturbed).
    fn before_decide(&mut self, _sim: &mut Sim, _t: u32, _flag: u8, _rngs: [JsRng; 2]) {}
    /// Seat `i`'s decision, given exactly the reveal the spec's peek seat entitles it to. The
    /// default asks the seat's bot.
    fn decide(&mut self, sim: &mut Sim, _i: usize, seat: &mut SeatState, peek: Option<Mv>, rng: &mut JsRng) -> Mv {
        decide_one(sim, seat, peek, rng)
    }
    /// After both seats decide and the salts are drawn, before the turn executes (the fork counter
    /// is restored afterwards).
    fn before_execute(&mut self, _sim: &mut Sim, _t: u32, _moves: [Option<Mv>; 2], _salts: [u128; 2]) {}
    /// After the turn executes.
    fn after_execute(&mut self, _sim: &mut Sim, _t: u32, _moves: [Option<Mv>; 2]) {}
}

/// No observation: the plain game.
struct NoHooks;
impl TurnHooks for NoHooks {}

/// Both seats decide one turn under the spec's information mode.
///
/// The seat without the reveal moves first; in blind mode neither is given
/// one, so order carries no information and only fixes the rng draw sequence.
fn decide_turn(
    sim: &mut Sim,
    seats: &mut [SeatState; 2],
    rngs: &mut GameRngs,
    peek_seat: Option<u8>,
    acts: [bool; 2],
    hooks: &mut impl TurnHooks,
) -> [Option<Mv>; 2] {
    let first = if peek_seat == Some(0) { 1usize } else { 0usize };
    let second = 1 - first;
    let mut moves: [Option<Mv>; 2] = [None, None];

    if acts[first] {
        moves[first] = Some(hooks.decide(sim, first, &mut seats[first], None, rngs.seat_mut(first)));
    }
    if acts[second] {
        let peek = if peek_seat == Some(second as u8) { moves[first] } else { None };
        moves[second] = Some(hooks.decide(sim, second, &mut seats[second], peek, rngs.seat_mut(second)));
    }
    moves
}

/// The turn loop every game variant runs — the one home of the seat/peek/salt discipline. Plays
/// the battle at the sim's live key for up to `max_turns` turns, recording submissions into
/// `trace` when given. Returns the winning seat (None on the turn cap) and the turns played.
fn run_turns(
    sim: &mut Sim,
    seats: &mut [SeatState; 2],
    rngs: &mut GameRngs,
    peek_seat: Option<u8>,
    max_turns: u32,
    mut trace: Option<&mut Vec<TurnTrace>>,
    hooks: &mut impl TurnHooks,
) -> (Option<u8>, u32) {
    for t in 0..max_turns {
        hooks.turn_start(sim, t);
        let winner = sim.winner_index();
        if winner != 2 {
            return (Some(winner), t);
        }

        let bk: B256 = sim.battle_key;
        let flag = Engine::getBattleContext(&mut sim.world, bk).playerSwitchForTurnFlag;
        hooks.before_decide(sim, t, flag, [rngs.p0, rngs.p1]);
        let moves = decide_turn(sim, seats, rngs, peek_seat, [flag != 1, flag != 0], hooks);
        let [p0_move, p1_move] = moves;

        if let Some(tr) = trace.as_deref_mut() {
            tr.push(TurnTrace { p0: p0_move, p1: p1_move });
        }

        // Salt only for an acting side, p0 before p1.
        let p0_salt = if p0_move.is_some() { random_salt(&mut rngs.salt) } else { 0 };
        let p1_salt = if p1_move.is_some() { random_salt(&mut rngs.salt) } else { 0 };
        let fc = sim.fork_counter();
        hooks.before_execute(sim, t, moves, [p0_salt, p1_salt]);
        sim.set_fork_counter(fc);
        seats[0].bot.observe(p0_move, p1_move, flag);
        seats[1].bot.observe(p1_move, p0_move, flag);
        sim.execute_turn(
            p0_move.map(|m| m.move_index).unwrap_or(NO_OP_INDEX),
            p0_salt,
            p0_move.map(|m| m.extra_data).unwrap_or(0),
            p1_move.map(|m| m.move_index).unwrap_or(NO_OP_INDEX),
            p1_salt,
            p1_move.map(|m| m.extra_data).unwrap_or(0),
        );
        hooks.after_execute(sim, t, moves);
    }
    let winner = sim.winner_index();
    (if winner != 2 { Some(winner) } else { None }, max_turns)
}

/// A fresh battle for `spec` played through [`run_turns`] with `hooks`.
fn play_game_with(spec: &GameSpec, book: &HashMap<String, Address>, trace: bool, hooks: &mut impl TurnHooks) -> GameOutcome {
    let mut rngs = GameRngs::new(spec.seed);
    let mut sim = Sim::new_with_field(
        spec.mons_per_team,
        spec.p0_team.clone(),
        spec.p1_team.clone(),
        spec.p0_ids.clone(),
        spec.p1_ids.clone(),
        book,
        spec.field,
    );
    let mut seats = init_seats(spec);
    let mut traces: Vec<TurnTrace> = Vec::new();
    let (winner_seat, turns) = run_turns(
        &mut sim,
        &mut seats,
        &mut rngs,
        spec.peek_seat,
        spec.max_turns,
        trace.then_some(&mut traces),
        hooks,
    );
    GameOutcome { winner_seat, turns, trace: traces }
}

pub fn play_game(spec: &GameSpec, book: &HashMap<String, Address>, trace: bool) -> GameOutcome {
    play_game_with(spec, book, trace, &mut NoHooks)
}

/// [`play_game`] with a callback after both seats decide and before the turn executes:
/// `(sim, turn, [p0, p1] moves, [p0, p1] salts)`. The callback may fork the live state but
/// must restore `sim.battle_key` and dispose what it creates.
pub fn play_game_hooked(
    spec: &GameSpec,
    book: &HashMap<String, Address>,
    trace: bool,
    hook: impl FnMut(&mut Sim, u32, [Option<Mv>; 2], [u128; 2]),
) -> GameOutcome {
    struct Callback<F>(F);
    impl<F: FnMut(&mut Sim, u32, [Option<Mv>; 2], [u128; 2])> TurnHooks for Callback<F> {
        fn before_execute(&mut self, sim: &mut Sim, t: u32, moves: [Option<Mv>; 2], salts: [u128; 2]) {
            (self.0)(sim, t, moves, salts)
        }
    }
    play_game_with(spec, book, trace, &mut Callback(hook))
}

/// Re-run one game printing the turn-by-turn story (each side's active mon, HP, chosen move) — the
/// qualitative counterpart to the trace. `name_mon`/`name_move` resolve a global mon-id (+ move lane)
/// to a display string; the caller wires them from the roster. Same result as play_game.
pub fn narrate_game(
    spec: &GameSpec,
    book: &HashMap<String, Address>,
    name_mon: impl Fn(u32) -> String,
    name_move: impl Fn(u32, u8) -> String,
) -> GameOutcome {
    let team_str = |ids: &[u32]| ids.iter().map(|&id| name_mon(id)).collect::<Vec<_>>().join(", ");
    println!(
        "seed {:#x}  p0({:?})=[{}]  vs  p1({:?})=[{}]",
        spec.seed, spec.p0.strategy, team_str(&spec.p0_ids), spec.p1.strategy, team_str(&spec.p1_ids)
    );
    let mut n = Narrator { spec, name_mon: &name_mon, name_move: &name_move, pre: Default::default(), greedy_cf: None, deviations: 0 };
    let out = play_game_with(spec, book, false, &mut n);
    let deviations = n.deviations;
    match out.winner_seat {
        Some(w) if out.turns < spec.max_turns => println!(
            "== {} wins after {} turns · p1 diverged from greedy on {deviations} turns ==",
            if w == 1 { "p1" } else { "p0" },
            out.turns
        ),
        w => println!(
            "== turn cap after {} turns (winner_index {}) · p1 diverged from greedy on {deviations} turns ==",
            spec.max_turns,
            w.unwrap_or(2)
        ),
    }
    out
}

/// [`narrate_game`]'s hook: one printed line per turn, flagging where p1 left the greedy baseline.
struct Narrator<'a, N: Fn(u32) -> String, M: Fn(u32, u8) -> String> {
    spec: &'a GameSpec,
    name_mon: &'a N,
    name_move: &'a M,
    /// Pre-decision actives and HP: (p0 active, p1 active, p0 hp, p1 hp, p0 max, p1 max).
    pre: (usize, usize, i64, i64, i64, i64),
    /// What greedy would have picked for p1 this turn (None when p1 is greedy or did not act).
    greedy_cf: Option<Mv>,
    /// p1 turns where it diverged from the greedy baseline.
    deviations: u32,
}

impl<N: Fn(u32) -> String, M: Fn(u32, u8) -> String> Narrator<'_, N, M> {
    /// A chosen move as a display label for the acting side.
    fn label(&self, mv: Mv, ids: &[u32], active: usize) -> String {
        if mv.move_index == SWITCH_MOVE_INDEX {
            format!("switch→{}", (self.name_mon)(ids[mv.extra_data as usize]))
        } else if mv.move_index == NO_OP_INDEX {
            "rest".to_string()
        } else {
            let base = (self.name_move)(ids[active], mv.move_index);
            if mv.extra_data != 0 { format!("{base}(tgt {})", mv.extra_data) } else { base }
        }
    }
}

impl<N: Fn(u32) -> String, M: Fn(u32, u8) -> String> TurnHooks for Narrator<'_, N, M> {
    fn before_decide(&mut self, sim: &mut Sim, _t: u32, _flag: u8, _rngs: [JsRng; 2]) {
        // Non-flipped observer seat: VOPP reads physical p0, VCPU reads physical p1.
        let obs = Seat { cpu: 1 };
        let bk = sim.battle_key;
        let (p0a, p1a) = active_mon_indices(sim, obs, bk);
        self.pre = (
            p0a,
            p1a,
            mon_current_hp(sim, obs, bk, VOPP, p0a),
            mon_current_hp(sim, obs, bk, VCPU, p1a),
            mon_max_hp(sim, obs, bk, VOPP, p0a),
            mon_max_hp(sim, obs, bk, VCPU, p1a),
        );
        self.greedy_cf = None;
    }

    fn decide(&mut self, sim: &mut Sim, i: usize, seat: &mut SeatState, peek: Option<Mv>, rng: &mut JsRng) -> Mv {
        // Counterfactual: what would greedy pick in this exact state, with the same reveal? A copied
        // rng + restored fork counter + greedy's own dispose_all leave the live decision fully
        // unperturbed. Run it for a search seat too (the search overrides the strategy), so
        // `⟂ greedy→` flags where the search diverges from the greedy baseline.
        if i == 1 && seat.bot.name() != bots::GREEDY {
            let cf_view = capture_view(sim, seat.seat, sim.battle_key);
            let mut cf_rng = *rng;
            let saved_fc = sim.fork_counter();
            self.greedy_cf = Some(greedy::decide(sim, seat.seat, &cf_view, peek, &mut cf_rng, &self.spec.p1.cfg.weights));
            sim.set_fork_counter(saved_fc);
        }
        decide_one(sim, seat, peek, rng)
    }

    fn before_execute(&mut self, _sim: &mut Sim, t: u32, moves: [Option<Mv>; 2], _salts: [u128; 2]) {
        let spec = self.spec;
        let (p0a, p1a, p0_hp, p1_hp, p0_mhp, p1_mhp) = self.pre;
        let [p0_move, p1_move] = moves;
        let p0_lbl = p0_move.map(|m| self.label(m, &spec.p0_ids, p0a)).unwrap_or_else(|| "—".into());
        let p1_lbl = p1_move.map(|m| self.label(m, &spec.p1_ids, p1a)).unwrap_or_else(|| "—".into());
        let cf_note = match (p1_move, self.greedy_cf) {
            (Some(h), Some(g)) if (h.move_index, h.extra_data) != (g.move_index, g.extra_data) => {
                self.deviations += 1;
                format!("  ⟂ greedy→{}", self.label(g, &spec.p1_ids, p1a))
            }
            _ => String::new(),
        };
        println!(
            "T{t:<3} p0 {:>10}({p0_hp:>4}/{p0_mhp:<4}) {p0_lbl:<26}| p1 {:>10}({p1_hp:>4}/{p1_mhp:<4}) {p1_lbl:<26}{cf_note}",
            (self.name_mon)(spec.p0_ids[p0a]),
            (self.name_mon)(spec.p1_ids[p1a]),
        );
    }
}

/// Run each item through `play`, serial or across `threads` scoped workers (each game owns its
/// whole world, so parallelism is trivially safe). Results come back in item order; a panicking
/// game yields `Err` instead of poisoning the batch. The crate's one thread pool: every batch
/// runner (singles, doubles, the diagnostics) schedules through it.
pub fn run_batch<S: Sync, T: Send>(
    specs: &[S],
    threads: usize,
    play: impl Fn(&S) -> T + Sync,
) -> Vec<Result<T, String>> {
    let run_one = |spec: &S| -> Result<T, String> {
        catch_unwind(AssertUnwindSafe(|| play(spec))).map_err(|e| {
            e.downcast_ref::<String>()
                .cloned()
                .or_else(|| e.downcast_ref::<&str>().map(|s| s.to_string()))
                .unwrap_or_else(|| "panic".to_string())
        })
    };
    if threads <= 1 || specs.len() <= 1 {
        return specs.iter().map(|spec| run_one(spec)).collect();
    }

    let n = threads.min(specs.len());
    let mut slots: Vec<Option<Result<T, String>>> = Vec::with_capacity(specs.len());
    slots.resize_with(specs.len(), || None);
    let slots = std::sync::Mutex::new(slots);
    let next = std::sync::atomic::AtomicUsize::new(0);

    std::thread::scope(|scope| {
        for _ in 0..n {
            scope.spawn(|| loop {
                let idx = next.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
                if idx >= specs.len() {
                    break;
                }
                let r = run_one(&specs[idx]);
                slots.lock().unwrap()[idx] = Some(r);
            });
        }
    });

    slots.into_inner().unwrap().into_iter().map(|r| r.expect("slot filled")).collect()
}

/// Run a batch of independent games (see `run_batch`).
pub fn run_games(
    specs: &[GameSpec],
    book: &HashMap<String, Address>,
    threads: usize,
    trace: bool,
) -> Vec<Result<GameOutcome, String>> {
    run_batch(specs, threads, |spec| play_game(spec, book, trace))
}

// ── Instrumented runner: per-mon KO attribution + active-turns (measure.md) ──
//
// Rides the exact seat/peek/salt RNG discipline of `play_game` so an instrumented
// batch draws the same games as the plain arena. Each turn we credit the fighters
// (active-turn count) and diff the ko-bitmap across `execute_turn`, attributing
// every fresh KO to the opponent's active mon that turn — the "which mon held the
// opposing active slot at the moment of KO" proxy [ruled 2026-07-08].

/// One attributed knockout.
#[derive(Clone, Copy, Debug)]
pub struct KoEvent {
    pub killer_seat: u8, // physical seat of the KOing mon (0 or 1)
    pub killer_id: u32,  // global mon-id that landed the KO (opponent-active proxy)
    pub victim_id: u32,  // global mon-id that was KOed
}

/// Per-game per-mon attribution, folded by `analysis`.
pub struct InstrRecord {
    pub winner_seat: Option<u8>, // 0 / 1, None = turn-cap draw
    pub p0_ids: Vec<u32>,
    pub p1_ids: Vec<u32>,
    /// Active-turn count per team slot (parallel to p0_ids / p1_ids).
    pub active_turns_p0: Vec<u32>,
    pub active_turns_p1: Vec<u32>,
    pub kos: Vec<KoEvent>,
}

pub fn play_game_instrumented(spec: &GameSpec, book: &HashMap<String, Address>) -> InstrRecord {
    let mut h = Instrumented { spec, kos: KoTally::new(spec) };
    let out = play_game_with(spec, book, false, &mut h);
    h.kos.record(spec, &out)
}

/// Active-turn credit and KO attribution for the instrumented loop.
struct KoTally {
    active_turns_p0: Vec<u32>,
    active_turns_p1: Vec<u32>,
    kos: Vec<KoEvent>,
    /// This turn's fighters and the KO bitmaps before it executed.
    pre: (usize, usize, u32, u32),
}

impl KoTally {
    fn new(spec: &GameSpec) -> Self {
        KoTally {
            active_turns_p0: vec![0; spec.p0_ids.len()],
            active_turns_p1: vec![0; spec.p1_ids.len()],
            kos: Vec::new(),
            pre: (0, 0, 0, 0),
        }
    }

    /// Credit the fighters and snapshot the KO bitmaps, just before the turn executes.
    fn before_execute(&mut self, sim: &mut Sim) {
        // Non-flipped observer: active_mon_indices → (p0_active, p1_active);
        // ko_bitmap(VOPP) = physical p0, ko_bitmap(VCPU) = physical p1.
        let (obs, bk) = (Seat { cpu: 1 }, sim.battle_key);
        let (p0a, p1a) = active_mon_indices(sim, obs, bk);
        if let Some(c) = self.active_turns_p0.get_mut(p0a) {
            *c += 1;
        }
        if let Some(c) = self.active_turns_p1.get_mut(p1a) {
            *c += 1;
        }
        self.pre = (p0a, p1a, ko_bitmap(sim, obs, bk, VOPP), ko_bitmap(sim, obs, bk, VCPU));
    }

    /// Attribute this turn's fresh KOs to the opposing active mon.
    fn after_execute(&mut self, sim: &mut Sim, spec: &GameSpec) {
        let (obs, bk) = (Seat { cpu: 1 }, sim.battle_key);
        let (p0a, p1a, ko_before_p0, ko_before_p1) = self.pre;
        let new_p0 = ko_bitmap(sim, obs, bk, VOPP) & !ko_before_p0;
        let new_p1 = ko_bitmap(sim, obs, bk, VCPU) & !ko_before_p1;
        for (fresh, killer_seat, killer, victims) in
            [(new_p0, 1u8, spec.p1_ids.get(p1a), &spec.p0_ids), (new_p1, 0u8, spec.p0_ids.get(p0a), &spec.p1_ids)]
        {
            let Some(&killer_id) = killer else { continue };
            for (slot, &victim_id) in victims.iter().enumerate() {
                if fresh & (1u32 << slot) != 0 {
                    self.kos.push(KoEvent { killer_seat, killer_id, victim_id });
                }
            }
        }
    }

    fn record(self, spec: &GameSpec, out: &GameOutcome) -> InstrRecord {
        InstrRecord {
            winner_seat: out.winner_seat,
            p0_ids: spec.p0_ids.clone(),
            p1_ids: spec.p1_ids.clone(),
            active_turns_p0: self.active_turns_p0,
            active_turns_p1: self.active_turns_p1,
            kos: self.kos,
        }
    }
}

/// [`play_game_instrumented`]'s hook: KO attribution.
struct Instrumented<'a> {
    spec: &'a GameSpec,
    kos: KoTally,
}

impl TurnHooks for Instrumented<'_> {
    fn before_execute(&mut self, sim: &mut Sim, _t: u32, _moves: [Option<Mv>; 2], _salts: [u128; 2]) {
        self.kos.before_execute(sim);
    }

    fn after_execute(&mut self, sim: &mut Sim, _t: u32, _moves: [Option<Mv>; 2]) {
        self.kos.after_execute(sim, self.spec);
    }
}

/// Threaded instrumented batch (see `run_batch`).
pub fn run_games_instrumented(
    specs: &[GameSpec],
    book: &HashMap<String, Address>,
    threads: usize,
) -> Vec<Result<InstrRecord, String>> {
    run_batch(specs, threads, |spec| play_game_instrumented(spec, book))
}
