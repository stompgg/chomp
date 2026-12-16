//! GREEDY (eval) — 1-ply best response on the forward model + evaluator
//! (salts=1, default weights). The risk-aware multi-salt mode is absent:
//! the arena's `greedy` never enables it, and with one sample the
//! risk-adjusted score IS the sample (mean of one, exact in f64).
//!
//! Blind (no reveal): the reply is unknown, so greedy maximizes its EXPECTED 1-ply score over the
//! opponent's legal replies — exactly the `nopeek` pilot. It used to best-respond to a fake
//! "slot 0" reply, planning against a move the opponent never committed.

use crate::evaluator::Weights;
use crate::jsrng::JsRng;
use crate::native::ForkCache;
use crate::sim::{HypoMove, Sim};
use crate::view::{calculate_valid_moves, pick_uniform, BattleView, Mv, Seat, NO_OP_INDEX};

pub fn decide(sim: &mut Sim, seat: Seat, view: &BattleView, pm: Option<Mv>, rng: &mut JsRng, w: &Weights) -> Mv {
    // The reply only matters when the opponent acts (virtual switch flag != 1).
    let pm = match pm {
        Some(pm) => pm,
        None if view.switch_flag != 1 => return crate::nopeek::decide_expect(sim, seat, view, rng, w),
        None => Mv { move_index: NO_OP_INDEX, extra_data: 0 },
    };
    let bk = view.bk;
    // Candidate CPU actions — rng draws Self/Opponent-index targets in the
    // shared enumeration order.
    let valid = calculate_valid_moves(sim, seat, bk, rng);
    let candidates: Vec<Mv> = valid
        .moves
        .iter()
        .chain(valid.switches.iter())
        .chain(valid.no_op.iter())
        .copied()
        .collect();
    if candidates.is_empty() {
        let mi = valid.no_op.first().map(|m| m.move_index).unwrap_or(NO_OP_INDEX);
        return Mv { move_index: mi, extra_data: 0 };
    }

    // Single-sample default keeps the original fixed salt (0).
    let salt: u128 = 0;

    // On a forced-switch turn (switchFlag === 1) p0 does not act.
    let p0_acts = view.switch_flag != 1;

    let mut fc = ForkCache::new(*w);
    let mut best: Vec<Mv> = Vec::new();
    let mut best_score = f64::NEG_INFINITY;
    for cand in candidates {
        let p0_move = if p0_acts {
            Some(HypoMove { move_index: pm.move_index, salt, extra_data: pm.extra_data })
        } else {
            None
        };
        let child = fc.fork(
            sim, seat,
            p0_move,
            HypoMove { move_index: cand.move_index, salt, extra_data: cand.extra_data },
        );
        let score = fc.score(sim, seat, child);

        if score > best_score {
            best_score = score;
            best = vec![cand];
        } else if score == best_score {
            best.push(cand);
        }
    }
    fc.dispose_all(sim);

    pick_uniform(best.len(), rng).map(|i| best[i]).unwrap_or(best[0])
}

/// Like `decide` (same pick, same draws), but also returns greedy's forward-model score for every
/// candidate action — the substrate for the breadth (dominance / dead-slot margin) and close-call
/// metrics. Blind, a candidate's score is its expectation over the opponent's replies, which is
/// what the blind pick maximizes. Kept separate so the hot arena path stays allocation-free.
pub fn decide_scored(sim: &mut Sim, seat: Seat, view: &BattleView, pm: Option<Mv>, rng: &mut JsRng, w: &Weights) -> (Mv, Vec<(Mv, f64)>) {
    let pm = match pm {
        Some(pm) => pm,
        None if view.switch_flag != 1 => return crate::nopeek::decide_expect_scored(sim, seat, view, rng, w),
        None => Mv { move_index: NO_OP_INDEX, extra_data: 0 },
    };
    let bk = view.bk;
    let valid = calculate_valid_moves(sim, seat, bk, rng);
    let candidates: Vec<Mv> = valid
        .moves
        .iter()
        .chain(valid.switches.iter())
        .chain(valid.no_op.iter())
        .copied()
        .collect();
    if candidates.is_empty() {
        let mi = valid.no_op.first().map(|m| m.move_index).unwrap_or(NO_OP_INDEX);
        return (Mv { move_index: mi, extra_data: 0 }, Vec::new());
    }

    let salt: u128 = 0;
    let p0_acts = view.switch_flag != 1;

    let mut fc = ForkCache::new(*w);
    let mut scored: Vec<(Mv, f64)> = Vec::with_capacity(candidates.len());
    for cand in &candidates {
        let p0_move = if p0_acts {
            Some(HypoMove { move_index: pm.move_index, salt, extra_data: pm.extra_data })
        } else {
            None
        };
        let child = fc.fork(
            sim, seat, p0_move,
            HypoMove { move_index: cand.move_index, salt, extra_data: cand.extra_data },
        );
        scored.push((*cand, fc.score(sim, seat, child)));
    }
    fc.dispose_all(sim);

    let best_score = scored.iter().map(|(_, s)| *s).fold(f64::NEG_INFINITY, f64::max);
    let best: Vec<Mv> = scored.iter().filter(|(_, s)| *s == best_score).map(|(m, _)| *m).collect();
    let chosen = pick_uniform(best.len(), rng).map(|i| best[i]).unwrap_or(best[0]);
    (chosen, scored)
}
