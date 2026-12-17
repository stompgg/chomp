//! The built-in policies' [`Bot`] implementations. Each wraps a decision module: the modules keep
//! the logic, the bots own the per-game state. [`crate::config::Policy::build`] constructs them.

use crate::bot::{Action, Bot, DecisionCtx};
use crate::doubles::{self, Difficulty, DoublesEvalW, SparseCfg};
use crate::evaluator::Weights;
use crate::greedy;
use crate::heuristic::{self, HeuristicState};
use crate::nopeek;
use crate::override_cpu::{self, OverrideState};
use crate::search;
use crate::view::{calculate_valid_moves, pick_uniform, Mv};

/// Epsilon-greedy per slot; the difficulty is how often it takes the best option.
pub struct DoublesGreedyBot {
    pub difficulty: Difficulty,
}

impl Bot for DoublesGreedyBot {
    fn decide(&mut self, ctx: &mut DecisionCtx<'_>) -> Action {
        let bk = ctx.sim.battle_key;
        let (a, b) = doubles::pick_side_moves(ctx.sim, bk, ctx.seat.cpu, self.difficulty, ctx.rng);
        Action::Slots([a, b])
    }
}

/// Joint maximin search over both of the side's slots.
pub struct DoublesSearchBot {
    pub depth: u32,
    pub eval: DoublesEvalW,
    pub move_used_bitmap: u32,
}

impl Bot for DoublesSearchBot {
    fn decide(&mut self, ctx: &mut DecisionCtx<'_>) -> Action {
        let bk = ctx.sim.battle_key;
        let (a, b) = doubles::search_side_moves(ctx.sim, bk, ctx.seat.cpu, self.depth, &self.eval, &mut self.move_used_bitmap);
        Action::Slots([a, b])
    }
}

/// Sparse depth-2: d1 guidance matrix, then a top-K beam deepened to d2.
pub struct DoublesSparseBot {
    pub cfg: SparseCfg,
    pub eval: DoublesEvalW,
    pub move_used_bitmap: u32,
}

impl Bot for DoublesSparseBot {
    fn decide(&mut self, ctx: &mut DecisionCtx<'_>) -> Action {
        let bk = ctx.sim.battle_key;
        let (a, b) = doubles::search_side_moves_sparse(ctx.sim, bk, ctx.seat.cpu, &self.eval, self.cfg, &mut self.move_used_bitmap);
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

/// 1-ply best response on the forward model + linear evaluator.
pub struct GreedyBot {
    pub weights: Weights,
}

impl Bot for GreedyBot {
    fn decide(&mut self, ctx: &mut DecisionCtx<'_>) -> Action {
        Action::Single(greedy::decide(ctx.sim, ctx.seat, ctx.singles_view(), ctx.peek, ctx.rng, &self.weights))
    }
}

/// The on-chain heuristic ladder.
pub struct HeuristicBot {
    pub weights: Weights,
    pub state: HeuristicState,
}

impl Bot for HeuristicBot {
    fn decide(&mut self, ctx: &mut DecisionCtx<'_>) -> Action {
        let v = ctx.singles_view();
        Action::Single(heuristic::decide(ctx.sim, ctx.seat, v, ctx.peek, ctx.rng, &mut self.state, &self.weights))
    }
}

/// Scripted per-mon overrides, falling back to the heuristic.
pub struct OverrideBot {
    pub weights: Weights,
    pub state: OverrideState,
}

impl Bot for OverrideBot {
    fn decide(&mut self, ctx: &mut DecisionCtx<'_>) -> Action {
        let v = ctx.singles_view();
        Action::Single(override_cpu::decide(ctx.sim, ctx.seat, v, ctx.peek, ctx.rng, &mut self.state, &self.weights))
    }
}

/// Greedy that never reads the reveal, aggregating over the opponent's replies (mean, or the
/// worst case).
pub struct NoPeekBot {
    pub weights: Weights,
    pub worst_case: bool,
}

impl Bot for NoPeekBot {
    fn decide(&mut self, ctx: &mut DecisionCtx<'_>) -> Action {
        let v = ctx.singles_view();
        Action::Single(if self.worst_case {
            nopeek::decide_worst(ctx.sim, ctx.seat, v, ctx.rng, &self.weights)
        } else {
            nopeek::decide_expect(ctx.sim, ctx.seat, v, ctx.rng, &self.weights)
        })
    }
}

/// Simultaneous-move maximin search over the evaluator.
#[derive(Clone)]
pub struct SearchBot {
    pub(crate) weights: Weights,
    pub(crate) depth: u32,
    peek: bool,
    pub(crate) opts: crate::search::SearchOpts,
    /// Position signatures of recent decisions and the action taken at each.
    history: Vec<(u64, Mv)>,
    /// The own active at the previous decision (None = none yet), for `SearchOpts::fresh_entry`.
    last_active: Option<usize>,
}

impl SearchBot {
    pub fn new(weights: Weights, depth: u32, peek: bool, opts: crate::search::SearchOpts) -> Self {
        SearchBot { weights, depth, peek, opts, history: Vec::new(), last_active: None }
    }
}

/// Cheap position signature: actives, every mon's HP and both actives' stamina.
fn position_sig(ctx: &mut DecisionCtx<'_>) -> u64 {
    let v = ctx.singles_view();
    let mut h: u64 = 0xcbf2_9ce4_8422_2325;
    let mut mix = |x: i64| {
        h ^= x as u64;
        h = h.wrapping_mul(0x100_0000_01b3);
    };
    mix(v.cpu_active as i64);
    mix(v.opp_active as i64);
    for m in v.p0.iter().chain(v.p1.iter()) {
        mix(m.hp);
    }
    let bk = v.bk;
    mix(crate::view::mon_current_stamina(ctx.sim, ctx.seat, bk, crate::view::VCPU, v.cpu_active));
    mix(crate::view::mon_current_stamina(ctx.sim, ctx.seat, bk, crate::view::VOPP, v.opp_active));
    h
}

impl SearchBot {
    /// Per-decision prelude shared with the persona CPUs: loop-breaker history, revealed-move streak.
    /// Returns the revealed move (placeholder when blind), whether to peek at the root, and the
    /// decision's search options.
    pub(crate) fn prepare(&mut self, ctx: &mut DecisionCtx<'_>) -> (Mv, bool, crate::search::SearchOpts) {
        let mut stall_veto = None;
        if self.opts.stall_break > 0 {
            // A position that keeps recurring (any cycle period) within the recent window is a
            // loop: veto the action taken the last time it occurred.
            let sig = position_sig(ctx);
            let k = self.opts.stall_break as usize;
            let n = self.history.len();
            let window = &self.history[n.saturating_sub(12)..];
            let seen = window.iter().filter(|(s, _)| *s == sig).count();
            if seen >= k {
                let ahead = self.opts.stall_any || {
                    let view = ctx.singles_view();
                    crate::evaluator::score_state(ctx.sim, ctx.seat, view, &self.weights) > 0.0
                };
                if ahead {
                    stall_veto = window.iter().rev().find(|(s, _)| *s == sig).map(|(_, m)| *m);
                }
            }
            self.history.push((sig, Mv::NO_OP));
        }
        let pm = ctx.peek.unwrap_or_else(|| Mv { move_index: 0, extra_data: 0 });
        let active = ctx.singles_view().cpu_active;
        let fresh_entry = self.last_active != Some(active);
        self.last_active = Some(active);
        let opts = crate::search::SearchOpts { stall_veto, fresh_entry, ..self.opts };
        // Peek-at-root needs a revealed move: in blind play `pm` is a placeholder (slot 0), and
        // best-responding to it would plan against a move the opponent never committed.
        (pm, self.peek && ctx.peek.is_some(), opts)
    }

    /// Record the action taken at the position `prepare` saw (the loop breaker's history).
    pub(crate) fn record(&mut self, mv: Mv) {
        if let Some(last) = self.history.last_mut() {
            last.1 = mv;
        }
    }
}

impl Bot for SearchBot {
    fn decide(&mut self, ctx: &mut DecisionCtx<'_>) -> Action {
        let (pm, peek, opts) = self.prepare(ctx);
        let mv = search::decide_with(ctx.sim, ctx.seat, ctx.singles_view(), pm, &self.weights, self.depth, peek, ctx.rng, &opts);
        self.record(mv);
        Action::Single(mv)
    }
}
