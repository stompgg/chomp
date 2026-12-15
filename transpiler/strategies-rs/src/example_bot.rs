//! A worked example — copy this file to start your own bot.
//!
//! It plays a one-ply search: try every legal action against the opponent's
//! possible replies, simulate each pair on a fork of the real engine, score the
//! resulting positions, keep the action with the best average. That is the
//! whole shape of a bot, and it is already enough to beat `random` badly and
//! play `greedy` even.
//!
//! To enter your own:
//!   1. copy this file to `src/my_bot.rs` and rename the struct
//!   2. add `pub mod my_bot;` to `src/lib.rs`
//!   3. add a name constant and one `build` arm in `src/bots.rs`
//!   4. `./bench.sh run --bot my-bot`

use crate::bot::{Action, Bot, DecisionCtx};
use crate::evaluator::Weights;
use crate::native::ForkCache;
use crate::sim::HypoMove;
use crate::view::{calculate_valid_moves, Mv, Seat, NO_OP_INDEX};

pub struct ExampleBot {
    /// Weights the position evaluator scores with. Yours can score however you
    /// like — this is just what the built-in evaluator needs.
    pub weights: Weights,
}

impl ExampleBot {
    pub fn new(weights: Weights) -> Self {
        ExampleBot { weights }
    }
}

impl Bot for ExampleBot {
    fn name(&self) -> &'static str {
        "example"
    }

    fn decide(&mut self, ctx: &mut DecisionCtx<'_>) -> Action {
        let view = ctx.singles_view();

        // Every legal action this turn: moves, switches, and resting. Draw from
        // ctx.rng and nothing else — that is what keeps your games comparable
        // to everyone else's on the same seed.
        let valid = calculate_valid_moves(ctx.sim, ctx.seat, view.bk, ctx.rng);
        let candidates: Vec<Mv> = valid
            .moves
            .iter()
            .chain(valid.switches.iter())
            .chain(valid.no_op.iter())
            .copied()
            .collect();
        if candidates.is_empty() {
            return Action::Single(Mv { move_index: NO_OP_INDEX, extra_data: 0 });
        }

        // The opponent's possible replies. In peek mode ctx.peek is their real move; in blind
        // mode it is None and we don't know it, so we consider every legal reply and score each
        // of our actions by its AVERAGE over them. Reading it through ctx.peek is the only way to
        // see it, so a blind-mode bot cannot accidentally cheat. On a forced-switch turn the
        // opponent does not act at all.
        let replies: Vec<Option<Mv>> = if view.switch_flag == 1 {
            vec![None]
        } else if let Some(revealed) = ctx.peek {
            vec![Some(revealed)]
        } else {
            let opponent = Seat { cpu: 1 - ctx.seat.cpu };
            let theirs = calculate_valid_moves(ctx.sim, opponent, view.bk, ctx.rng);
            theirs.moves.iter().chain(theirs.switches.iter()).chain(theirs.no_op.iter()).map(|m| Some(*m)).collect()
        };

        let mut forks = ForkCache::new(self.weights);
        let mut best = candidates[0];
        let mut best_score = f64::NEG_INFINITY;

        for candidate in &candidates {
            let mut total = 0.0;
            for reply in &replies {
                let their_move = reply.map(|m| HypoMove { move_index: m.move_index, salt: 0, extra_data: m.extra_data });
                // Fork the live battle and play both moves onto the copy. This is the real
                // engine, so anything that would happen in a game happens here: damage rolls,
                // abilities, effects, KOs.
                let child = forks.fork(
                    ctx.sim,
                    ctx.seat,
                    their_move,
                    HypoMove { move_index: candidate.move_index, salt: 0, extra_data: candidate.extra_data },
                );
                total += forks.score(ctx.sim, ctx.seat, child);
            }
            let score = total / replies.len().max(1) as f64;
            if score > best_score {
                best_score = score;
                best = *candidate;
            }
        }
        // Always release forks — they stay resident in the world until disposed.
        forks.dispose_all(ctx.sim);

        Action::Single(best)
    }
}
