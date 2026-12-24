//! The built-in policies' [`Bot`] implementations. Each wraps a decision module: the modules keep
//! the logic, the bots own the per-game state. [`crate::config::Policy::build`] constructs them.

use crate::bot::{Action, Bot, DecisionCtx};
use crate::doubles::{self, Difficulty};
use crate::evaluator::{DEFAULT_WEIGHTS, HELL_WEIGHTS};
use crate::heuristic::{self, HeuristicState};
use crate::greedy;
use crate::config::Tier;
use crate::search;
use crate::tiers;
use crate::view::{calculate_valid_moves, pick_uniform, Mv};

/// Epsilon-greedy per slot; the difficulty is how often it takes the best option.
pub struct DoublesGreedyBot {
    pub difficulty: Difficulty,
}

/// The game's Easy and Medium in doubles and Multi: the best pair of attacks with this probability.
pub struct JointAttackBot(pub f64);

impl Bot for JointAttackBot {
    fn decide(&mut self, ctx: &mut DecisionCtx<'_>) -> Action {
        let bk = ctx.sim.battle_key;
        let (a, b) = doubles::pick_joint_attack(ctx.sim, bk, ctx.seat.cpu, self.0, ctx.rng);
        Action::Slots([a, b])
    }
}

impl Bot for DoublesGreedyBot {
    fn decide(&mut self, ctx: &mut DecisionCtx<'_>) -> Action {
        let bk = ctx.sim.battle_key;
        let (a, b) = doubles::pick_side_moves(ctx.sim, bk, ctx.seat.cpu, self.difficulty, ctx.rng);
        Action::Slots([a, b])
    }
}

/// The doubles search: depth-1 joint maximin over both slots, or (`sparse`) the depth-2 sparse beam.
pub struct DoublesSearchBot {
    pub sparse: bool,
    /// One-shot setups played this stint (the engine blocks a re-cast until the mon switches out).
    pub move_used_bitmap: u32,
}

impl Bot for DoublesSearchBot {
    fn decide(&mut self, ctx: &mut DecisionCtx<'_>) -> Action {
        let (bk, side) = (ctx.sim.battle_key, ctx.seat.cpu);
        let (a, b) = if self.sparse {
            doubles::search_side_moves_sparse(ctx.sim, bk, side, &mut self.move_used_bitmap)
        } else {
            doubles::search_side_moves(ctx.sim, bk, side, &mut self.move_used_bitmap)
        };
        Action::Slots([a, b])
    }
}

/// Uniform over the legal actions — the floor a real entrant must clear.
pub struct RandomBot;

impl Bot for RandomBot {
    fn decide(&mut self, ctx: &mut DecisionCtx<'_>) -> Action {
        let valid = calculate_valid_moves(ctx.sim, ctx.seat, ctx.singles_view().bk, ctx.rng);
        let all: Vec<Mv> = valid.moves.iter().chain(valid.switches.iter()).chain(valid.no_op.iter()).copied().collect();
        Action::Single(pick_uniform(all.len(), ctx.rng).map(|i| all[i]).unwrap_or(Mv::NO_OP))
    }
}

/// The singles tiers (`tiers.rs`): none keeps anything between turns.
pub struct TierBot(pub Tier);

impl Bot for TierBot {
    fn decide(&mut self, ctx: &mut DecisionCtx<'_>) -> Action {
        let v = ctx.singles_view();
        let (sim, seat, peek, rng) = (&mut *ctx.sim, ctx.seat, ctx.peek, &mut *ctx.rng);
        Action::Single(match self.0 {
            Tier::Easy => tiers::decide_easy(sim, seat, v, rng),
            Tier::Medium => tiers::decide_medium(sim, seat, v, rng),
            Tier::GreedyRisk => tiers::decide_greedy_risk(sim, seat, v, peek, rng),
            Tier::Planner => tiers::decide_planner(sim, seat, v, peek, rng),
            Tier::Mirror => tiers::decide_mirror(sim, seat, v, peek, rng),
        })
    }
}

/// 1-ply best response on the forward model + linear evaluator.
pub struct GreedyBot;

impl Bot for GreedyBot {
    fn decide(&mut self, ctx: &mut DecisionCtx<'_>) -> Action {
        Action::Single(greedy::decide_greedy(ctx.sim, ctx.seat, ctx.singles_view(), ctx.peek, ctx.rng, &DEFAULT_WEIGHTS))
    }
}

/// The on-chain heuristic ladder.
#[derive(Default)]
pub struct HeuristicBot {
    pub state: HeuristicState,
}

impl Bot for HeuristicBot {
    fn decide(&mut self, ctx: &mut DecisionCtx<'_>) -> Action {
        let v = ctx.singles_view();
        Action::Single(heuristic::decide(ctx.sim, ctx.seat, v, ctx.peek, ctx.rng, &mut self.state, &DEFAULT_WEIGHTS))
    }
}

/// The peeking Hell search in munch's shipped shape (`search.rs`), over the Hell evaluator.
#[derive(Clone)]
pub struct SearchBot {
    /// Search depth: the shipped 3, or 2 inside a plan persona's selection rollouts.
    pub(crate) depth: u32,
    /// Position signatures of recent decisions and the action taken at each (the stall breaker).
    history: Vec<(u64, Mv)>,
    /// The own active at the previous decision (None = none yet), for `SearchOpts::fresh_entry`.
    last_active: Option<usize>,
}

/// A position that recurs this many times within the last [`STALL_WINDOW`] decisions is a loop
/// (the singles search's loop breaker, and the doubles personas', `persona::StallGuard`).
pub(crate) const STALL_REPEATS: usize = 3;
pub(crate) const STALL_WINDOW: usize = 12;

/// FNV-1a over `xs`: the loop breakers' cheap position signature.
pub(crate) fn fnv(xs: impl IntoIterator<Item = i64>) -> u64 {
    xs.into_iter().fold(0xcbf2_9ce4_8422_2325, |h, x| (h ^ x as u64).wrapping_mul(0x100_0000_01b3))
}

impl SearchBot {
    pub fn new(depth: u32) -> Self {
        SearchBot { depth, history: Vec::new(), last_active: None }
    }

    /// Per-decision prelude shared with the persona CPUs: the stall breaker and the fresh-entry
    /// flag. Returns the revealed move (placeholder when blind), whether to peek at the root, and
    /// the decision's search options.
    pub(crate) fn prepare(&mut self, ctx: &mut DecisionCtx<'_>) -> (Mv, bool, crate::search::SearchOpts) {
        // A position that keeps recurring (any cycle period) within the recent window is a loop:
        // veto the action taken the last time it occurred (production ends a stall on the duration
        // timeout, which the human wins, so whatever the eval says).
        let sig = position_sig(ctx.singles_view());
        let n = self.history.len();
        let window = &self.history[n.saturating_sub(STALL_WINDOW)..];
        let seen = window.iter().filter(|(s, _)| *s == sig).count();
        let stall_veto = if seen >= STALL_REPEATS { window.iter().rev().find(|(s, _)| *s == sig).map(|(_, m)| *m) } else { None };
        self.history.push((sig, Mv::NO_OP));
        let active = ctx.singles_view().cpu_active;
        let fresh_entry = self.last_active != Some(active);
        self.last_active = Some(active);
        // Peek-at-root needs a revealed move: in blind play `pm` is a placeholder (slot 0), and
        // best-responding to it would plan against a move the opponent never committed.
        let pm = ctx.peek.unwrap_or(Mv { move_index: 0, extra_data: 0 });
        (pm, ctx.peek.is_some(), crate::search::SearchOpts { stall_veto, fresh_entry })
    }

    /// Record the action taken at the position `prepare` saw (the loop breaker's history).
    pub(crate) fn record(&mut self, mv: Mv) {
        if let Some(last) = self.history.last_mut() {
            last.1 = mv;
        }
    }
}

/// Cheap position signature: actives, every mon's HP and both actives' stamina.
fn position_sig(v: &crate::view::BattleView) -> u64 {
    let hp = v.p0.iter().chain(v.p1.iter()).map(|m| m.hp);
    let stamina = [v.p1[v.cpu_active].stamina(), v.p0[v.opp_active].stamina()];
    fnv([v.cpu_active as i64, v.opp_active as i64].into_iter().chain(hp).chain(stamina))
}

impl Bot for SearchBot {
    fn decide(&mut self, ctx: &mut DecisionCtx<'_>) -> Action {
        let (pm, peek, opts) = self.prepare(ctx);
        let mv = search::decide_with(ctx.sim, ctx.seat, ctx.singles_view(), pm, &HELL_WEIGHTS, self.depth, peek, ctx.rng, &opts);
        self.record(mv);
        Action::Single(mv)
    }
}
