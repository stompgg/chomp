//! The match runner: one turn loop for every mode and every instrumentation.
//!
//! A [`Match`] is plain data — mode, teams, pilots, seed, information mode. [`play`] stands up a
//! fresh battle for it and runs [`run_turns`], emitting each turn's events to an [`Observer`].
//! Observers are generic and every hook defaults to nothing, so `play(m, book, &mut ())` compiles
//! to the bare loop: no per-turn allocation or dispatch when nobody listens.
//!
//! RNG stream discipline (the seating/peek/salt semantics munch's arena also implements): each
//! seat draws from its own stream; the seat without the reveal decides first (p0 in blind mode),
//! then the other, given the reveal only if it is the match's peek seat; then salts are drawn ONLY
//! for acting sides, p0 before p1. Singles sides act unless the switch flag excludes them; both
//! 2-slot sides always act (their bots rest the slots that need not move).

use std::collections::HashMap;
use std::panic::{catch_unwind, AssertUnwindSafe};

use chomp_engine::Structs::Mon;
use chomp_rt::Address;

use crate::bot::{Action, BattleMode, Bot, DecisionCtx};
pub use crate::config::Pilot;
use crate::draft::Draft;
use crate::jsrng::{derive, random_salt, JsRng, STREAM_P0, STREAM_P1, STREAM_SALT};
use crate::sim::{Field, Sim};
use crate::view::{capture_view, Mv, Seat};

/// One game, as data.
#[derive(Clone)]
pub struct Match {
    pub seed: u32,
    pub max_turns: u32,
    pub mode: BattleMode,
    /// Battlefield field installed by the battle's ruleset (daily-challenge shape).
    pub field: Field,
    /// Physical p0 / p1 teams, and the global mon-id of each team slot (lets the CPU look up
    /// per-mon config by identity).
    pub teams: [Vec<Mon>; 2],
    pub ids: [Vec<u32>; 2],
    pub pilots: [Pilot; 2],
    /// Which seat sees the opponent's move this game. `None` is blind mode — genuinely
    /// simultaneous, and what production play looks like.
    pub peek_seat: Option<u8>,
}

/// Turn cap for arena games.
pub const MAX_TURNS: u32 = 300;

impl Match {
    /// A blind, fieldless game capped at [`MAX_TURNS`].
    pub fn new(seed: u32, mode: BattleMode, draft: Draft, pilots: [Pilot; 2]) -> Match {
        Match { seed, max_turns: MAX_TURNS, mode, field: Field::None, teams: draft.teams, ids: draft.ids, pilots, peek_seat: None }
    }

    /// The side whose team holds `mon_id` (p0 checked first).
    pub fn side_of(&self, mon_id: u32) -> Option<usize> {
        (0..2).find(|&s| self.ids[s].contains(&mon_id))
    }
}

/// How a game ended: the winning physical seat (None on the turn cap) and the turns played.
#[derive(Clone, Copy, Debug)]
pub struct Outcome {
    pub winner: Option<u8>,
    pub turns: u32,
}

/// One turn's events so far — filled in as the loop advances, read by observers.
#[derive(Clone, Copy)]
pub struct Turn {
    pub t: u32,
    /// The engine's switch flag at decision time (singles 0/1/2; 2-slot `0x80 | mask` or 2).
    pub flag: u8,
    /// Copies of the two seat streams before either decides (draw from a copy to stay unperturbed).
    pub rngs: [JsRng; 2],
    /// Physical p0 / p1 submissions (None = that side does not act this turn).
    pub moves: [Option<Action>; 2],
    pub salts: [u128; 2],
}

impl Turn {
    /// Side `i`'s singles move.
    pub fn mv(&self, i: usize) -> Option<Mv> {
        self.moves[i].map(Action::single)
    }
}

/// The turn loop's event stream. Every hook defaults to doing nothing, so an observer implements
/// only what it records. A hook may fork the live state but must restore `sim.battle_key` and
/// dispose what it creates (the fork counter is restored after [`Observer::after_execute`]);
/// only [`Observer::decide`] may draw from a seat's stream.
pub trait Observer {
    /// Top of every turn, before the winner check (so also on the turn that finds the game over).
    fn turn_start(&mut self, _sim: &mut Sim, _turn: &Turn) {}
    /// After the winner check, before either seat decides. May write live state the pilots
    /// should see this turn.
    fn before_decide(&mut self, _sim: &mut Sim, _turn: &Turn) {}
    /// Intervene in side `side`'s decision: `Some` replaces the bot's answer. Runs with exactly
    /// the reveal the match's peek seat entitles the side to.
    fn decide(
        &mut self,
        _sim: &mut Sim,
        _turn: &Turn,
        _side: usize,
        _bot: &mut dyn Bot,
        _peek: Option<Mv>,
        _rng: &mut JsRng,
    ) -> Option<Action> {
        None
    }
    /// After both sides decide and the salts are drawn, before the turn executes.
    fn before_execute(&mut self, _sim: &mut Sim, _turn: &Turn) {}
    /// After the turn executes.
    fn after_execute(&mut self, _sim: &mut Sim, _turn: &Turn) {}
}

/// No observation: the plain game.
impl Observer for () {}

/// Observers compose as tuples: each hook runs left to right; the first intervention wins.
macro_rules! tuple_observer {
    ($($n:tt $t:ident),+) => {
        impl<$($t: Observer),+> Observer for ($($t,)+) {
            fn turn_start(&mut self, sim: &mut Sim, turn: &Turn) { $(self.$n.turn_start(sim, turn);)+ }
            fn before_decide(&mut self, sim: &mut Sim, turn: &Turn) { $(self.$n.before_decide(sim, turn);)+ }
            fn decide(&mut self, sim: &mut Sim, turn: &Turn, side: usize, bot: &mut dyn Bot, peek: Option<Mv>, rng: &mut JsRng) -> Option<Action> {
                $(if let Some(a) = self.$n.decide(sim, turn, side, bot, peek, rng) { return Some(a); })+
                None
            }
            fn before_execute(&mut self, sim: &mut Sim, turn: &Turn) { $(self.$n.before_execute(sim, turn);)+ }
            fn after_execute(&mut self, sim: &mut Sim, turn: &Turn) { $(self.$n.after_execute(sim, turn);)+ }
        }
    };
}
tuple_observer!(0 A, 1 B);

/// A closure on [`Observer::before_execute`] — the common one-off instrumentation.
pub struct OnExecute<F>(pub F);
impl<F: FnMut(&mut Sim, &Turn)> Observer for OnExecute<F> {
    fn before_execute(&mut self, sim: &mut Sim, turn: &Turn) {
        (self.0)(sim, turn)
    }
}

/// One game's generators: one per seat plus the engine's salt stream. Seats draw from their own
/// stream so a bot's draw count cannot shift the battle or its opponent.
#[derive(Clone, Copy)]
struct GameRngs {
    seats: [JsRng; 2],
    salt: JsRng,
}

impl GameRngs {
    fn new(seed: u32) -> GameRngs {
        GameRngs { seats: [derive(seed, STREAM_P0), derive(seed, STREAM_P1)], salt: derive(seed, STREAM_SALT) }
    }
}

/// Ask `bot` for side `side`'s action: the singles view is captured for it; 2-slot bots read
/// `sim` directly.
pub fn ask(sim: &mut Sim, side: usize, bot: &mut dyn Bot, peek: Option<Mv>, rng: &mut JsRng) -> Action {
    let seat = Seat { cpu: side as u8 };
    let mode = sim.mode();
    let view = (mode == BattleMode::Singles).then(|| capture_view(sim, seat, sim.battle_key));
    let mut ctx = DecisionCtx { sim, seat, mode, view: view.as_ref(), peek, rng };
    bot.decide(&mut ctx)
}

/// The turn loop — the one home of the seat/peek/salt discipline. Plays the battle at the sim's
/// live key for up to `max_turns` turns. Returns the winning seat (None on the turn cap) and the
/// turns played.
fn run_turns(
    sim: &mut Sim,
    bots: [&mut dyn Bot; 2],
    rngs: &mut GameRngs,
    peek_seat: Option<u8>,
    max_turns: u32,
    obs: &mut impl Observer,
) -> Outcome {
    let singles = sim.mode() == BattleMode::Singles;
    let first = if peek_seat == Some(0) { 1usize } else { 0usize };
    for t in 0..max_turns {
        let mut turn = Turn { t, flag: 0, rngs: rngs.seats, moves: [None; 2], salts: [0; 2] };
        obs.turn_start(sim, &turn);
        let winner = sim.winner_index();
        if winner != 2 {
            return Outcome { winner: Some(winner), turns: t };
        }
        turn.flag = sim.world.Engine.battleData.read(&sim.battle_key, |d| d.playerSwitchForTurnFlag);
        obs.before_decide(sim, &turn);

        // The seat without the reveal moves first; in blind mode order carries no information and
        // only fixes the rng draw sequence.
        let acts = if singles { [turn.flag != 1, turn.flag != 0] } else { [true, true] };
        for side in [first, 1 - first] {
            if !acts[side] {
                continue;
            }
            let peek = if side != first && peek_seat == Some(side as u8) { turn.mv(first) } else { None };
            let bot = &mut *bots[side];
            let rng = &mut rngs.seats[side];
            let action = match obs.decide(sim, &turn, side, bot, peek, rng) {
                Some(a) => a,
                None => ask(sim, side, bot, peek, rng),
            };
            turn.moves[side] = Some(action);
        }

        // Salt only for an acting side, p0 before p1.
        for side in 0..2 {
            if turn.moves[side].is_some() {
                turn.salts[side] = random_salt(&mut rngs.salt);
            }
        }
        // Forks the execute hooks make (a pre-turn snapshot, say) are theirs to dispose; the
        // counter is restored after them, so the pilots' next forks get the keys they would have.
        let fc = sim.fork_counter();
        obs.before_execute(sim, &turn);
        let (m0, m1) = (turn.mv(0), turn.mv(1));
        bots[0].observe(m0, m1, turn.flag);
        bots[1].observe(m1, m0, turn.flag);
        sim.execute(turn.moves, turn.salts);
        obs.after_execute(sim, &turn);
        sim.set_fork_counter(fc);
    }
    let winner = sim.winner_index();
    Outcome { winner: (winner != 2).then_some(winner), turns: max_turns }
}

/// A fresh battle for `m`, played to the end with `obs` listening.
pub fn play(m: &Match, book: &HashMap<String, Address>, obs: &mut impl Observer) -> Outcome {
    let mut sim = Sim::new(m.mode, m.teams.clone(), m.ids.clone(), book, m.field);
    let [mut b0, mut b1] = [m.pilots[0].build(), m.pilots[1].build()];
    run_turns(&mut sim, [&mut *b0, &mut *b1], &mut GameRngs::new(m.seed), m.peek_seat, m.max_turns, obs)
}

/// Play the battle at `sim`'s live key forward on a scratch fork: up to `turns` turns between
/// `bots` (physical p0, p1) under `peek_seat`, on the given seat and salt streams, then `score` the
/// position reached. `None` if a turn panicked. The live key, block timestamp and fork counter
/// are restored, so the live battle is untouched.
pub fn rollout<R>(
    sim: &mut Sim,
    bots: [&mut dyn Bot; 2],
    peek_seat: Option<u8>,
    seats: [JsRng; 2],
    salt: JsRng,
    turns: u32,
    score: impl FnOnce(&mut Sim) -> R,
) -> Option<R> {
    let live = sim.battle_key;
    let fc = sim.fork_counter();
    let ts = sim.world.env.block_timestamp;
    let fork = sim.snapshot(live);
    sim.battle_key = fork;
    let r = catch_unwind(AssertUnwindSafe(|| {
        run_turns(sim, bots, &mut GameRngs { seats, salt }, peek_seat, turns, &mut ());
        score(sim)
    }));
    if r.is_err() {
        sim.world.reset_transient();
    }
    sim.battle_key = live;
    sim.world.env.block_timestamp = ts;
    sim.dispose_fork(fork);
    sim.set_fork_counter(fc);
    r.ok()
}

/// Run `f` over every item, serial or across `threads` scoped workers (each game owns its whole
/// world, so parallelism is trivially safe). Results come back in item order whatever the thread
/// count; a panicking item yields `Err` instead of poisoning the batch.
pub fn run_batch<'a, S: Sync, T: Send>(items: &'a [S], threads: usize, f: impl Fn(&'a S) -> T + Sync) -> Vec<Result<T, String>> {
    let message = |e: Box<dyn std::any::Any + Send>| match e.downcast::<String>() {
        Ok(s) => *s,
        Err(e) => e.downcast_ref::<&str>().map_or("panic".to_string(), |s| s.to_string()),
    };
    let run_one = |s: &'a S| catch_unwind(AssertUnwindSafe(|| f(s))).map_err(message);
    if threads <= 1 || items.len() <= 1 {
        return items.iter().map(run_one).collect();
    }
    let next = std::sync::atomic::AtomicUsize::new(0);
    let mut parts: Vec<Vec<(usize, Result<T, String>)>> = std::thread::scope(|scope| {
        let workers: Vec<_> = (0..threads.min(items.len()))
            .map(|_| {
                scope.spawn(|| {
                    let mut out = Vec::new();
                    loop {
                        let i = next.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
                        if i >= items.len() {
                            break out;
                        }
                        out.push((i, run_one(&items[i])));
                    }
                })
            })
            .collect();
        workers.into_iter().map(|w| w.join().expect("batch worker")).collect()
    });
    let mut slots: Vec<Option<Result<T, String>>> = (0..items.len()).map(|_| None).collect();
    for (i, r) in parts.iter_mut().flat_map(std::mem::take) {
        slots[i] = Some(r);
    }
    slots.into_iter().map(|r| r.expect("every item ran")).collect()
}
