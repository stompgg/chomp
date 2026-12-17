//! One-ply pilots over the my-action × their-action grid: greedy and the no-peek family.
//!
//! Each pilot scores its actions on the forward model + evaluator against the opponent's replies:
//! the revealed one when it has it (greedy), else every legal reply, aggregated by expectation
//! (mean: `nopeek`, and blind `greedy`) or worst case (min: `nopeek-wc`). With one reply the mean
//! is that reply's score exactly, so greedy is the same pilot handed the reveal. The grid is also
//! the yomi substrate: yomi tension is the value of knowing the reply (EVPI over it).
//!
//! GREEDY keeps the arena's shape: one fixed salt (0), default weights, ties broken uniformly.

use crate::evaluator::Weights;
use crate::jsrng::JsRng;
use crate::native::ForkCache;
use crate::sim::{HypoMove, Sim};
use crate::view::{calculate_valid_moves, pick_uniform, BattleView, Mv, Seat, NO_OP_INDEX};

const SALT: u128 = 0;

/// My candidates, the opponent's replies (None = opponent doesn't act this turn; `reveal` = the one
/// it committed, else every legal reply), and the score grid[my][opp] from MY seat's perspective.
/// Compute-heavy: |my| × |opp| forks.
pub fn action_grid(
    sim: &mut Sim,
    seat: Seat,
    view: &BattleView,
    reveal: Option<Mv>,
    rng: &mut JsRng,
    fc: &mut ForkCache,
) -> (Vec<Mv>, Vec<Option<Mv>>, Vec<Vec<f64>>) {
    let bk = view.bk;
    let mv = calculate_valid_moves(sim, seat, bk, rng);
    let my: Vec<Mv> = mv.moves.iter().chain(mv.switches.iter()).chain(mv.no_op.iter()).copied().collect();

    // The opponent acts unless I'm on a forced-switch turn (virtual switch_flag == 1 = CPU-only).
    let opp_options: Vec<Option<Mv>> = if view.switch_flag == 1 {
        vec![None]
    } else if let Some(pm) = reveal {
        vec![Some(pm)]
    } else {
        let opp_seat = Seat { cpu: 1 - seat.cpu };
        let ov = calculate_valid_moves(sim, opp_seat, bk, rng);
        let v: Vec<Mv> = ov.moves.iter().chain(ov.switches.iter()).chain(ov.no_op.iter()).copied().collect();
        if v.is_empty() {
            vec![None]
        } else {
            v.into_iter().map(Some).collect()
        }
    };

    let mut grid = vec![vec![f64::NEG_INFINITY; opp_options.len()]; my.len()];
    for (i, a) in my.iter().enumerate() {
        for (j, o) in opp_options.iter().enumerate() {
            let p0 = o.map(|m| HypoMove { move_index: m.move_index, salt: SALT, extra_data: m.extra_data });
            let child = fc.fork(sim, seat, p0, HypoMove { move_index: a.move_index, salt: SALT, extra_data: a.extra_data });
            grid[i][j] = fc.score(sim, seat, child);
        }
    }
    (my, opp_options, grid)
}

/// Each candidate's aggregate score over the opponent's replies (mean, or min when `worst_case`)
/// and the pick: the best aggregate, ties broken uniformly on `rng`.
fn scored_agg(
    sim: &mut Sim, seat: Seat, view: &BattleView, reveal: Option<Mv>, rng: &mut JsRng, w: &Weights, worst_case: bool,
) -> (Mv, Vec<(Mv, f64)>) {
    let mut fc = ForkCache::new(*w);
    let (my, _opp, grid) = action_grid(sim, seat, view, reveal, rng, &mut fc);
    fc.dispose_all(sim);
    if my.is_empty() {
        return (Mv { move_index: NO_OP_INDEX, extra_data: 0 }, Vec::new());
    }
    let scored: Vec<(Mv, f64)> = my
        .iter()
        .zip(&grid)
        .map(|(a, row)| {
            let agg = if worst_case {
                row.iter().copied().fold(f64::INFINITY, f64::min)
            } else {
                row.iter().sum::<f64>() / row.len().max(1) as f64
            };
            (*a, agg)
        })
        .collect();
    let mut best: Vec<Mv> = Vec::new();
    let mut best_score = f64::NEG_INFINITY;
    for &(a, agg) in &scored {
        if agg > best_score {
            best_score = agg;
            best = vec![a];
        } else if agg == best_score {
            best.push(a);
        }
    }
    let pick = pick_uniform(best.len(), rng).map(|i| best[i]).unwrap_or(best[0]);
    (pick, scored)
}

/// Greedy: the best 1-ply response to the revealed move, or blind (no reveal) the best mean over the
/// opponent's replies.
pub fn decide_greedy(sim: &mut Sim, seat: Seat, view: &BattleView, reveal: Option<Mv>, rng: &mut JsRng, w: &Weights) -> Mv {
    scored_agg(sim, seat, view, reveal, rng, w, false).0
}

/// No-peek greedy, expectation variant: maximize the mean score over the opponent's replies.
pub fn decide_expect(sim: &mut Sim, seat: Seat, view: &BattleView, rng: &mut JsRng, w: &Weights) -> Mv {
    scored_agg(sim, seat, view, None, rng, w, false).0
}

/// No-peek greedy, worst-case variant: maximin over the opponent's replies (a counter-play pilot).
pub fn decide_worst(sim: &mut Sim, seat: Seat, view: &BattleView, rng: &mut JsRng, w: &Weights) -> Mv {
    scored_agg(sim, seat, view, None, rng, w, true).0
}

/// Blind stand-in for a revealed move, for pilots whose logic branches on one (heuristic,
/// override): the opponent's legal reply that leaves THIS seat worst off if it rests — the most
/// threatening thing they can do, rather than an arbitrary placeholder. Enumerates on a fixed-seed
/// local rng so the seat's own stream is untouched; ties keep the first reply. Off a two-sided
/// turn (a forced switch) the reveal is never read, and rest is returned.
pub fn worst_reply(sim: &mut Sim, seat: Seat, view: &BattleView, w: &Weights) -> Mv {
    let rest = Mv { move_index: NO_OP_INDEX, extra_data: 0 };
    if view.switch_flag != 2 {
        return rest;
    }
    let opp_seat = Seat { cpu: 1 - seat.cpu };
    let mut local = JsRng::new(0x5EED);
    let ov = calculate_valid_moves(sim, opp_seat, view.bk, &mut local);
    let replies: Vec<Mv> = ov.moves.iter().chain(ov.switches.iter()).chain(ov.no_op.iter()).copied().collect();
    let mut fc = ForkCache::new(*w);
    let mut best = rest;
    let mut best_score = f64::INFINITY;
    for o in replies {
        let p0 = Some(HypoMove { move_index: o.move_index, salt: SALT, extra_data: o.extra_data });
        let child = fc.fork(sim, seat, p0, HypoMove { move_index: NO_OP_INDEX, salt: SALT, extra_data: 0 });
        let s = fc.score(sim, seat, child);
        if s < best_score {
            best_score = s;
            best = o;
        }
    }
    fc.dispose_all(sim);
    best
}
