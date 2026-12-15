//! Depth-limited simultaneous-move **maximin** search over the forward model.
//!
//! No-peek / production-faithful: at every ply the CPU maximizes and the
//! opponent minimizes the CPU-perspective value (a per-turn matrix game backed
//! up by its security value). Leaves score through the linear evaluator
//! (`score_state`, seat weights). Depth is capped at [`MAX_DEPTH`].
//!
//! Determinism: runs on a scratch rng copy + restored fork counter, disposes
//! every fork depth-first (only O(depth) live at once), and breaks ties by the
//! earliest candidate — so the choice is a pure function of the position.
//!
//! Combos: switches are enumerated at every node and never pruned by a 1-ply
//! score (which would hide a switch→attack line whose payoff is a turn away).

use std::panic::{catch_unwind, AssertUnwindSafe};

use chomp_rt::B256;

use crate::evaluator::{score_state, Weights};
use crate::jsrng::JsRng;
use crate::sim::{HypoMove, Sim};
use crate::shared::get_move_base_power;
use crate::view::{
    active_mon_indices, apply_hypothetical_from, calculate_valid_moves, capture_view,
    mon_current_stamina, move_slot, switch_flag, winner_index, BattleView, Mv, Seat, NO_OP_INDEX,
    VCPU,
};

/// Veto: drop rest while stamina-starved under a repeated revealed opponent move —
/// cross-turn opponent-model information no single-position search can derive.
pub const VETO_DRAIN_LOCK_REST: u32 = 1;

/// Root-only search shaping: candidate vetoes + leaf settlement. Zero-valued = the
/// shipped search, byte-identical.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct SearchOpts {
    pub vetoes: u32,
    /// Rest-vs-rest rounds applied at each leaf before scoring, so queued/periodic
    /// effects (Q5, burn ticks) materialize inside the eval. With a beam, settlement
    /// runs only in the deepened phase (guidance stays at today's cost).
    pub settle_rounds: u32,
    /// Consecutive turns the opponent has revealed the same move (bot-tracked).
    pub opp_streak: u32,
    /// Sparse deepening: value every root candidate at depth-1 (the shipped cost), then
    /// deepen only the top `beam_k` at full depth. 0 = full-width.
    pub beam_k: usize,
    /// Interior cap for the depth-1 GUIDANCE pass that ranks root rows. That pass runs over
    /// every root row, so it — not the deepened beam — is the floor on think time. 0 = full.
    pub guide_actions: usize,
    /// Interior-node candidate cap for the deepened phase (rest always kept). 0 = full.
    pub int_actions: usize,
    /// Cap for the DEEPEST interior ply (remaining depth 1). 0 = use `int_actions` —
    /// root-adjacent plies keep the wider list where pivot lines carry the value.
    pub int_actions_deep: usize,
    /// Rank a capped candidate list by base power instead of loadout order. Off = the
    /// shipped truncate, which keeps move slot 0 whatever it does.
    pub rank_capped: bool,
    /// Distinct salts the deepened phase averages each row over. 0/1 = today's single
    /// fixed-salt fork. Only worth >1 under a battlefield field, whose round-end roll is
    /// derived from the turn rng — with one salt the search plans on a stamina/status/drag
    /// outcome it does not actually control.
    pub salt_samples: u32,
    /// Interior opponent model when the CPU peeks every turn (production Hell): the opponent
    /// commits first and the CPU best-responds, so an interior node is valued min-over-opponent
    /// of max-over-CPU instead of the blind maximin. Off = maximin at every interior node.
    pub interior_peek: bool,
    /// Weight on the opponent's MEAN reply at interior nodes, blended with the worst case
    /// (0 = pure worst case). A nonzero weight disables the interior prune.
    pub opp_mean_w: f64,
    /// Stall breaker: once the position has repeated this many consecutive decisions with the
    /// CPU ahead on the static eval, the bot vetoes its last root action. 0 = off.
    pub stall_break: u32,
    /// Break loops whatever the static eval says (production: a stall ends on the duration
    /// timeout, which the human wins).
    pub stall_any: bool,
    /// The root action vetoed this decision (set by the bot from its history).
    pub stall_veto: Option<Mv>,
    /// Root dominance veto: drop a non-damaging root move that, against EVERY opponent reply,
    /// leaves exactly the position resting would (full-state compare) but with less stamina.
    /// Such a move is strictly worse than rest whatever the opponent does, so no search shape can
    /// justify it — this catches what capped interiors misprice (a cleanse with no statused
    /// teammate, re-casting a non-stacking setup).
    pub dominance_veto: bool,
    /// Root target enumeration: a move that takes a team-slot target (self-mon / opponent-mon
    /// input) is offered once per valid target instead of one arbitrary pick.
    pub root_targets: bool,
    /// When a capped node must drop moves, rank them by estimated damage against the opposing
    /// active (stats, boosts and type effectiveness; capped at its remaining HP so overkill does
    /// not outrank a cheaper KO; ties to the cheaper move) instead of raw base power. Fork-free.
    /// Only meaningful with `rank_capped`.
    pub rank_by_damage: bool,
}

/// Depth, shape and loop breaker munch ACTUALLY ships as the Hell tier (`DEFAULT_MAXIMIN_BEAM`). The arena's
/// default `SearchOpts` is full-width with no beam — an idealized search no player ever faces —
/// so any claim about the live CPU has to be measured against this, not against that.
pub const MUNCH_SINGLES_DEPTH: u32 = 3;
pub const MUNCH_SINGLES: SearchOpts = SearchOpts {
    vetoes: 0,
    settle_rounds: 0,
    opp_streak: 0,
    beam_k: 2,
    guide_actions: 0,
    int_actions: 4,
    int_actions_deep: 2,
    rank_capped: true,
    salt_samples: 0,
    interior_peek: false,
    opp_mean_w: 0.0,
    stall_break: 3,
    stall_any: true,
    stall_veto: None,
    dominance_veto: false,
    root_targets: false,
    rank_by_damage: false,
};

/// `MUNCH_SINGLES` plus the root dominance veto and root target enumeration (candidate fix).
pub const MUNCH_SINGLES_V2: SearchOpts = SearchOpts { dominance_veto: true, root_targets: true, ..MUNCH_SINGLES };

/// `MUNCH_SINGLES_V2` plus damage-estimate ranking at capped nodes (experiment).
pub const MUNCH_SINGLES_V3: SearchOpts = SearchOpts { rank_by_damage: true, ..MUNCH_SINGLES_V2 };

/// Capped-node ranking mode: 0 = loadout order, 1 = base power, 2 = estimated damage.
fn rank_mode(opts: &SearchOpts) -> u8 {
    match (opts.rank_capped, opts.rank_by_damage) {
        (false, _) => 0,
        (true, false) => 1,
        (true, true) => 2,
    }
}

/// Hard cap on search depth (ruled 2026-07-12).
pub const MAX_DEPTH: u32 = 3;
/// Branching cap per side per node — moves then switches (both combo-relevant)
/// are kept ahead of rest, so the cap trims trailing switches, never moves.
const MAX_ACTIONS: usize = 8; // 4 moves + 3 switches + rest — singles never truncates
const WIN: f64 = 1e9;
const LOSS: f64 = -1e9;
const SALT: u128 = 0;

/// Candidate enumeration draws payload targets from a NODE-LOCAL fixed-seed rng, so the tree
/// is independent of visit order — that's what makes the row prune truly argmax-invariant
/// (a shared stream would shift every later node's picks when a branch is skipped).
const ENUM_SEED: u32 = 0x5EED;

/// The action a side falls back to when it must act and has no legal candidate.
const REST_MV: Mv = Mv { move_index: NO_OP_INDEX, extra_data: 0 };

/// Base power of each candidate move for the seat's active mon. A non-attack decodes to
/// 0, so status and setup moves sort behind anything that deals damage.
fn move_base_powers(sim: &mut Sim, seat: Seat, key: B256, moves: &[Mv]) -> Vec<i64> {
    let (_, active) = active_mon_indices(sim, seat, key);
    let vp = if seat.flipped() { 1 - VCPU } else { VCPU };
    moves
        .iter()
        .map(|m| {
            move_slot(sim, seat, key, VCPU, active, m.move_index as usize)
                .map(|slot| get_move_base_power(sim, key, vp, active, slot))
                .unwrap_or(0)
        })
        .collect()
}

/// Ranking score per move for `rank_by_damage`: deterministic damage against the opposing active,
/// capped at its remaining HP (a KO is a KO), scaled so a cheaper move wins ties.
fn move_damage_scores(sim: &mut Sim, seat: Seat, key: B256, moves: &[Mv]) -> Vec<i64> {
    use crate::shared::{build_damage_calc_context, estimate_damage};
    let (opp_active, active) = active_mon_indices(sim, seat, key);
    let vp = if seat.flipped() { 1 - VCPU } else { VCPU };
    let opp_hp = crate::view::mon_current_hp(sim, seat, key, crate::view::VOPP, opp_active).max(1);
    let mut ctx = build_damage_calc_context(sim, seat, key, VCPU, active, crate::view::VOPP, opp_active);
    moves
        .iter()
        .map(|m| {
            let Some(slot) = move_slot(sim, seat, key, VCPU, active, m.move_index as usize) else { return 0 };
            let dmg = estimate_damage(sim, key, &mut ctx, vp, active, slot).min(opp_hp);
            let stam = crate::view::decode_meta(sim, key, vp, active, slot).stamina as i64;
            dmg * 16 - stam
        })
        .collect()
}

/// Candidate actions for `seat` at `key`: all moves + all switches + rest, capped at
/// `cap` (0 = [`MAX_ACTIONS`]). Rest is ALWAYS kept — banking stamina is a real line
/// (and the opponent model needs it too: greedy/heuristic rest); the cap then trims
/// trailing switches, and only after those the weakest moves.
fn candidates(sim: &mut Sim, seat: Seat, key: B256, cap: usize, rank: u8) -> Vec<Mv> {
    let cap = if cap == 0 { MAX_ACTIONS } else { cap.min(MAX_ACTIONS) };
    let mut local = JsRng::new(ENUM_SEED);
    let v = calculate_valid_moves(sim, seat, key, &mut local);
    let room = cap.saturating_sub(v.no_op.len()).max(1);
    // Enumeration order is LOADOUT order, so an unranked truncate keeps slot 0 — a heal as
    // readily as the mon's only KO, and an opponent column that can't reach its damage move
    // understates the threat this search exists to fear. Rank only when the cap actually
    // binds, so full-width nodes stay byte-identical; the stable sort keeps slot order on
    // ties, preserving visit-order independence.
    let mut moves = v.moves;
    if rank != 0 && moves.len() > room {
        let bp = if rank == 2 { move_damage_scores(sim, seat, key, &moves) } else { move_base_powers(sim, seat, key, &moves) };
        let mut order: Vec<usize> = (0..moves.len()).collect();
        order.sort_by(|&a, &b| bp[b].cmp(&bp[a]));
        moves = order.into_iter().map(|i| moves[i]).collect();
    }
    let mut out: Vec<Mv> = Vec::with_capacity(cap);
    out.extend(moves.iter().copied());
    out.extend(v.switches.iter().copied());
    out.truncate(room);
    out.extend(v.no_op.iter().copied());
    out.truncate(cap);
    out
}

fn to_hypo_salt(m: Option<Mv>, salt: u128) -> Option<HypoMove> {
    m.map(|m| HypoMove { move_index: m.move_index, salt, extra_data: m.extra_data })
}

fn to_hypo(m: Option<Mv>) -> Option<HypoMove> {
    to_hypo_salt(m, SALT)
}

/// Salt for sample `i` — spread apart so consecutive samples land on different
/// field-roll branches rather than neighbouring keccak inputs.
fn sample_salt(i: u32) -> u128 {
    (i as u128).wrapping_mul(0x9e37_79b9_7f4a_7c15)
}

/// Fork one ply from `key`: `my` is the CPU (VCPU) submission, `opp` the
/// opponent (VOPP); either is None on a forced-switch turn.
fn step(sim: &mut Sim, seat: Seat, key: B256, my: Option<Mv>, opp: Option<Mv>) -> B256 {
    apply_hypothetical_from(sim, seat, key, to_hypo(opp), to_hypo(my))
}

/// `step` with an explicit salt, so a caller can sample the field's round-end roll.
fn step_salt(sim: &mut Sim, seat: Seat, key: B256, my: Option<Mv>, opp: Option<Mv>, salt: u128) -> B256 {
    apply_hypothetical_from(sim, seat, key, to_hypo_salt(opp, salt), to_hypo_salt(my, salt))
}

/// The two sides' action lists at `key` given the (virtual) switch flag:
/// 0 = opp-only acts, 1 = CPU-only acts, 2 = both. A non-acting side is `[None]`.
fn action_lists(
    sim: &mut Sim, seat: Seat, key: B256, flag: u8, cap: usize, rank: u8,
) -> (Vec<Option<Mv>>, Vec<Option<Mv>>) {
    let my = if flag != 0 {
        candidates(sim, seat, key, cap, rank).into_iter().map(Some).collect::<Vec<_>>()
    } else {
        vec![None]
    };
    let opp = if flag != 1 {
        let opp_seat = Seat { cpu: 1 - seat.cpu };
        candidates(sim, opp_seat, key, cap, rank).into_iter().map(Some).collect::<Vec<_>>()
    } else {
        vec![None]
    };
    // Reached only for a side the flag says MUST act, so an empty list means "no legal action"
    // (its last live mon is already the active one and it owes a forced switch with nowhere to
    // go). Rest is what production falls back to there; `None` means "did not act", which the
    // engine cannot represent — it handles a zero move word and underflows storedMoveIndex.
    let my = if my.is_empty() { vec![Some(REST_MV)] } else { my };
    let opp = if opp.is_empty() { vec![Some(REST_MV)] } else { opp };
    (my, opp)
}

/// Score a leaf, optionally after `settle_rounds` rest-vs-rest turns (stops early on a
/// forced-switch flag or terminal — the settled score's HP/KO terms then carry the payoff).
fn leaf_score(sim: &mut Sim, seat: Seat, key: B256, w: &Weights, settle_rounds: u32) -> f64 {
    let rest = Mv { move_index: NO_OP_INDEX, extra_data: 0 };
    let mut at = key;
    let mut owned: Vec<B256> = Vec::new();
    for _ in 0..settle_rounds {
        if switch_flag(sim, seat, at) != 2 {
            break;
        }
        let child = step(sim, seat, at, Some(rest), Some(rest));
        owned.push(child);
        at = child;
        let v = capture_view(sim, seat, at);
        let cpu_dead = v.p1.len() as i64 - (v.cpu_ko & 0xff).count_ones() as i64 <= 0;
        let opp_dead = v.p0.len() as i64 - (v.opp_ko & 0xff).count_ones() as i64 <= 0;
        if cpu_dead || opp_dead {
            break;
        }
    }
    let score = {
        let view = capture_view(sim, seat, at);
        score_state(sim, seat, &view, w)
    };
    for f in owned.into_iter().rev() {
        sim.dispose_fork(f);
    }
    score
}

/// Per-search interior-node shape, threaded through the recursion.
#[derive(Clone, Copy)]
struct Node<'a> {
    w: &'a Weights,
    settle_rounds: u32,
    int_cap: usize,
    int_cap_deep: usize,
    rank: u8,
    interior_peek: bool,
    opp_mean_w: f64,
}

impl<'a> Node<'a> {
    fn new(w: &'a Weights, settle_rounds: u32, int_cap: usize, int_cap_deep: usize, opts: &SearchOpts) -> Self {
        Node {
            w,
            settle_rounds,
            int_cap,
            int_cap_deep,
            rank: rank_mode(opts),
            interior_peek: opts.interior_peek,
            opp_mean_w: opts.opp_mean_w,
        }
    }
}

/// Recursive value of the position at `key`, CPU-perspective. `int_cap` bounds interior
/// candidate lists (0 = full width). Fail-soft alpha-beta: a value outside `(alpha, beta)` is
/// only a bound on the side it fell, which is all the caller reads. The mean-blend model needs
/// exact child values, so it searches children with an open window and returns exact values.
/// Per-remaining-depth move-ordering hints shared by sibling nodes: the CPU row that last won a
/// node and the opponent reply that last refuted a row. Ordering never changes a node's value.
type Killers = [[Option<Mv>; 2]; MAX_DEPTH as usize + 1];

/// Move `hint` to the front of `list` if present, keeping the others in order.
fn hint_first(list: &mut [Option<Mv>], hint: Option<Mv>) {
    if hint.is_none() {
        return;
    }
    if let Some(p) = list.iter().position(|m| *m == hint) {
        list[..=p].rotate_right(1);
    }
}

fn value(sim: &mut Sim, seat: Seat, key: B256, n: &Node, depth: u32, alpha: f64, beta: f64, k: &mut Killers) -> f64 {
    let view = capture_view(sim, seat, key);
    let cpu_alive = view.p1.len() as i64 - (view.cpu_ko & 0xff).count_ones() as i64;
    let opp_alive = view.p0.len() as i64 - (view.opp_ko & 0xff).count_ones() as i64;
    // Mate-distance discounting: more remaining depth = terminal reached sooner.
    // Faster wins and later losses score strictly better — no dithering at the kill.
    if opp_alive <= 0 {
        return WIN + depth as f64;
    }
    if cpu_alive <= 0 {
        return LOSS - depth as f64;
    }
    // The KO counts can lag the engine's own verdict, and `_executeInternal` panics on a battle
    // it considers finished — so score a decided node here rather than forking one.
    let winner = winner_index(sim, key, seat);
    if winner != 2 {
        return if winner == VCPU { WIN + depth as f64 } else { LOSS - depth as f64 };
    }
    if depth == 0 {
        return leaf_score(sim, seat, key, n.w, n.settle_rounds);
    }

    let cap = if depth >= 2 || n.int_cap_deep == 0 { n.int_cap } else { n.int_cap_deep };
    let (my, opp) = action_lists(sim, seat, key, view.switch_flag, cap, n.rank);
    if n.opp_mean_w != 0.0 {
        let blend = |worst: f64, sum: f64, k: usize| (1.0 - n.opp_mean_w) * worst + n.opp_mean_w * sum / k as f64;
        if n.interior_peek {
            let (mut worst, mut sum) = (f64::INFINITY, 0.0f64);
            for o in &opp {
                let mut col_best = f64::NEG_INFINITY;
                for a in &my {
                    let child = step(sim, seat, key, *a, *o);
                    col_best = col_best.max(value(sim, seat, child, n, depth - 1, f64::NEG_INFINITY, f64::INFINITY, k));
                    sim.dispose_fork(child);
                }
                sum += col_best;
                worst = worst.min(col_best);
            }
            return blend(worst, sum, opp.len());
        }
        let mut best = f64::NEG_INFINITY;
        for a in &my {
            let (mut worst, mut sum) = (f64::INFINITY, 0.0f64);
            for o in &opp {
                let child = step(sim, seat, key, *a, *o);
                let v = value(sim, seat, child, n, depth - 1, f64::NEG_INFINITY, f64::INFINITY, k);
                sim.dispose_fork(child);
                sum += v;
                worst = worst.min(v);
            }
            best = best.max(blend(worst, sum, opp.len()));
        }
        return best;
    }
    if n.interior_peek {
        // The opponent commits, the CPU answers: min over columns of each column's best row.
        let mut worst = f64::INFINITY;
        for o in &opp {
            let hi = worst.min(beta);
            let mut col_best = f64::NEG_INFINITY;
            for a in &my {
                let lo = col_best.max(alpha);
                let child = step(sim, seat, key, *a, *o);
                let v = value(sim, seat, child, n, depth - 1, lo, hi, k);
                sim.dispose_fork(child);
                if v > col_best {
                    col_best = v;
                }
                if col_best >= hi {
                    break; // the opponent already holds a column at or below this
                }
            }
            if col_best < worst {
                worst = col_best;
            }
            if worst <= alpha {
                break; // the caller already holds a better row
            }
        }
        return worst;
    }
    let (mut my, mut opp) = (my, opp);
    let d = depth as usize;
    hint_first(&mut my, k[d][0]);
    hint_first(&mut opp, k[d][1]);
    let mut best = f64::NEG_INFINITY;
    for a in &my {
        let mut worst = f64::INFINITY;
        let mut refute = 0usize;
        for (j, o) in opp.iter().enumerate() {
            let lo = best.max(alpha);
            let child = step(sim, seat, key, *a, *o);
            let v = value(sim, seat, child, n, depth - 1, lo, worst.min(beta), k);
            sim.dispose_fork(child);
            if v < worst {
                worst = v;
                refute = j;
            }
            if worst <= lo {
                break; // row can no longer beat the best row (or the caller's floor)
            }
        }
        // The reply that refuted this row is tried first against the next.
        opp[..=refute].rotate_right(1);
        k[d][1] = opp[0];
        if worst > best {
            best = worst;
            k[d][0] = *a;
        }
        if best >= beta {
            break; // the caller already holds a reply at or below this
        }
    }
    best
}

/// Root-only candidate vetoes. Never empties the list — if every candidate would be
/// dropped, the original list stands.
fn apply_vetoes(sim: &mut Sim, seat: Seat, view: &BattleView, my: Vec<Option<Mv>>, opts: &SearchOpts) -> Vec<Option<Mv>> {
    if opts.vetoes & VETO_DRAIN_LOCK_REST == 0 || opts.opp_streak < 3 {
        return my;
    }
    let starved = mon_current_stamina(sim, seat, view.bk, VCPU, view.cpu_active) < 3;
    if !starved {
        return my;
    }
    let kept: Vec<Option<Mv>> = my
        .iter()
        .copied()
        .filter(|m| !matches!(m, Some(m) if m.move_index == NO_OP_INDEX))
        .collect();
    if kept.is_empty() { my } else { kept }
}

/// A safe legal move for the fallback path (first move → switch → rest).
fn fallback(sim: &mut Sim, seat: Seat, view: &BattleView, rng: &mut JsRng) -> Mv {
    if view.switch_flag == 0 {
        return Mv { move_index: NO_OP_INDEX, extra_data: 0 };
    }
    let v = calculate_valid_moves(sim, seat, view.bk, rng);
    v.moves
        .first()
        .or_else(|| v.switches.first())
        .or_else(|| v.no_op.first())
        .copied()
        .unwrap_or(Mv { move_index: NO_OP_INDEX, extra_data: 0 })
}

/// Nash mixed strategy of the row player in the zero-sum matrix game `g[i][j]` (row payoff), via
/// simultaneous regret matching for both players; the AVERAGE strategy converges to equilibrium.
/// Pure arithmetic on the already-computed grid — no forks. Dominant actions converge to pure.
fn nash_mix(g: &[Vec<f64>], iters: u32) -> Vec<f64> {
    let (n, m) = (g.len(), g[0].len());
    let positive = |r: &[f64]| -> Vec<f64> {
        let sum: f64 = r.iter().map(|&x| x.max(0.0)).sum();
        if sum > 0.0 {
            r.iter().map(|&x| x.max(0.0) / sum).collect()
        } else {
            vec![1.0 / r.len() as f64; r.len()]
        }
    };
    let (mut row_reg, mut col_reg) = (vec![0.0f64; n], vec![0.0f64; m]);
    let mut row_avg = vec![0.0f64; n];
    for _ in 0..iters {
        let (rs, cs) = (positive(&row_reg), positive(&col_reg));
        // Row action values vs the column mix; column action values vs the row mix (zero-sum).
        let row_u: Vec<f64> = (0..n).map(|i| (0..m).map(|j| cs[j] * g[i][j]).sum()).collect();
        let col_u: Vec<f64> = (0..m).map(|j| (0..n).map(|i| rs[i] * -g[i][j]).sum()).collect();
        let ru: f64 = (0..n).map(|i| rs[i] * row_u[i]).sum();
        let cu: f64 = (0..m).map(|j| cs[j] * col_u[j]).sum();
        for i in 0..n {
            row_reg[i] += row_u[i] - ru;
        }
        for j in 0..m {
            col_reg[j] += col_u[j] - cu;
        }
        for i in 0..n {
            row_avg[i] += rs[i];
        }
    }
    let sum: f64 = row_avg.iter().sum();
    row_avg.iter().map(|&x| x / sum.max(1e-12)).collect()
}

/// Choose the CPU's action by depth-`depth` search over the root my×opp payoff grid.
/// `mixed=false`: maximin argmax (pure, deterministic). `mixed=true`: solve the root matrix game
/// with regret matching and SAMPLE from the Nash mix (seeded rng — mind-games at yomi points,
/// pure automatically where an action dominates). A reverting hypothetical (checked-arithmetic
/// overflow deep in a fork — an unreachable state) would panic mid-search; we contain it to this
/// one decision and fall back to a legal move. Leaked forks are reclaimed when the world drops.
#[allow(clippy::too_many_arguments)]
pub fn decide(sim: &mut Sim, seat: Seat, view: &BattleView, pm: Mv, w: &Weights, depth: u32, peek: bool, mixed: bool, rng: &mut JsRng) -> Mv {
    decide_with(sim, seat, view, pm, w, depth, peek, mixed, rng, &SearchOpts::default())
}

#[allow(clippy::too_many_arguments)]
/// One root candidate per valid team-slot target for moves whose InputType takes one (the
/// enumeration otherwise offers a single arbitrary pick, so the useful target may never be seen).
fn expand_root_targets(sim: &mut Sim, seat: Seat, key: B256, my: Vec<Option<Mv>>) -> Vec<Option<Mv>> {
    use crate::roster::{input_type_of, InputType};
    use chomp_engine::moves::MoveSlotLib;
    let view = capture_view(sim, seat, key);
    let active = view.cpu_active;
    let mut out: Vec<Option<Mv>> = Vec::with_capacity(my.len() + 6);
    for m in my {
        let Some(mv) = m else {
            out.push(m);
            continue;
        };
        let slot = if mv.move_index < 4 {
            crate::view::move_slot(sim, seat, key, VCPU, active, mv.move_index as usize)
        } else {
            None
        };
        let kind = slot
            .filter(|w| !MoveSlotLib::isInline(*w))
            .map(|w| input_type_of(MoveSlotLib::toIMoveSet(w)))
            .unwrap_or(InputType::None);
        let targets: Vec<u16> = match kind {
            InputType::SelfMon => (0..view.p1.len())
                .filter(|&i| i != active && !view.p1[i].ko)
                .map(|i| i as u16)
                .collect(),
            InputType::OpponentMon => (0..view.p0.len()).filter(|&i| !view.p0[i].ko).map(|i| i as u16).collect(),
            InputType::None => {
                out.push(m);
                continue;
            }
        };
        let before = out.len();
        for t in targets {
            let cand = Mv { move_index: mv.move_index, extra_data: t };
            if !out.contains(&Some(cand)) && sim.validate_move(key, seat.phys(VCPU), cand.move_index, t) {
                out.push(Some(cand));
            }
        }
        if out.len() == before {
            out.push(m); // nothing validated: keep the original pick
        }
    }
    out
}

/// Root dominance veto (see `SearchOpts::dominance_veto`). Only non-damaging regular moves are
/// tested: a damaging move's no-op in the fork is a salt outcome (miss), not a property of the move.
/// Returns the kept list and the REST-EQUIVALENT moves that were kept: same outcome as resting
/// against every reply and no less stamina (a free no-op). The stall breaker treats those as rest.
fn dominance_veto(
    sim: &mut Sim, seat: Seat, key: B256, my: Vec<Option<Mv>>, opp: &[Option<Mv>],
) -> (Vec<Option<Mv>>, Vec<Option<Mv>>) {
    use crate::audit::signature;
    use chomp_engine::Enums::MoveClass;
    let rest = Some(Mv { move_index: NO_OP_INDEX, extra_data: 0 });
    if !my.contains(&rest) {
        return (my, Vec::new());
    }
    let obs = Seat { cpu: 1 };
    let phys = seat.cpu as usize; // physical side of the CPU
    let view = capture_view(sim, seat, key);
    // The mon that acts this turn. Its stamina is the one quantity allowed to differ, and it is
    // keyed by the ACTING mon, not the post-turn active: a forced switch or KO in the reply moves
    // the active slot, and the mover's own stamina must not then read as a state difference.
    let mover = view.cpu_active;
    // Rest's outcome per opponent reply, computed once.
    let mut rest_rows: Vec<(Vec<u8>, i64)> = Vec::with_capacity(opp.len());
    for o in opp {
        let c = step(sim, seat, key, rest, *o);
        rest_rows.push((signature(sim, c, Some((phys as u8, mover))), mon_current_stamina(sim, obs, c, phys as u8, mover)));
        sim.dispose_fork(c);
    }
    let mut kept = Vec::with_capacity(my.len());
    let mut equivalents = Vec::new();
    for m in my {
        let test = match m {
            Some(mv) if mv.move_index < 4 => crate::view::move_slot(sim, seat, key, VCPU, view.cpu_active, mv.move_index as usize)
                .map(|w| !matches!(crate::view::slot_move_class(sim, key, w), MoveClass::Physical | MoveClass::Special))
                .unwrap_or(false),
            _ => false,
        };
        if !test {
            kept.push(m);
            continue;
        }
        let mut dominated = true;
        let mut strictly = false;
        for (j, o) in opp.iter().enumerate() {
            let c = step(sim, seat, key, m, *o);
            let sig = signature(sim, c, Some((phys as u8, mover)));
            let sta = mon_current_stamina(sim, obs, c, phys as u8, mover);
            sim.dispose_fork(c);
            if sig != rest_rows[j].0 || sta > rest_rows[j].1 {
                dominated = false;
                break;
            }
            if sta < rest_rows[j].1 {
                strictly = true;
            }
        }
        if dominated && strictly {
            continue;
        }
        if dominated {
            equivalents.push(m);
        }
        kept.push(m);
    }
    (kept, equivalents)
}

/// Diagnostic for `dominance_veto`: for root move `m`, list the opponent replies under which it
/// does NOT match resting (signature differs, or it keeps at least as much stamina), as text.
pub fn dominance_breakers(sim: &mut Sim, seat: Seat, key: B256, m: Mv) -> String {
    use crate::audit::signature;
    let saved_fc = sim.fork_counter();
    let view = capture_view(sim, seat, key);
    let (_, opp) = action_lists(sim, seat, key, view.switch_flag, 0, 1);
    let obs = Seat { cpu: 1 };
    let phys = seat.cpu as usize;
    let mut out = Vec::new();
    for o in &opp {
        let mut r = Vec::new();
        for a in [Some(m), Some(REST_MV)] {
            let c = step(sim, seat, key, a, *o);
            let act = view.cpu_active; // the acting mon (see dominance_veto)
            r.push((signature(sim, c, Some((phys as u8, act))), mon_current_stamina(sim, obs, c, phys as u8, act)));
            sim.dispose_fork(c);
        }
        let tag = o.map(|o| format!("{}:{}", o.move_index, o.extra_data)).unwrap_or("-".into());
        if r[0].0 != r[1].0 {
            let ca = step(sim, seat, key, Some(m), *o);
            let cb = step(sim, seat, key, Some(REST_MV), *o);
            let why = crate::audit::explain_diff(sim, ca, cb);
            sim.dispose_fork(ca);
            sim.dispose_fork(cb);
            out.push(format!("{tag}=state[{}]", why.join("; ")));
        } else if r[0].1 >= r[1].1 {
            out.push(format!("{tag}=stamina({}>={})", r[0].1, r[1].1));
        }
    }
    sim.set_fork_counter(saved_fc);
    if out.is_empty() { format!("dominated vs all {} replies", opp.len()) } else { out.join(" ") }
}

/// Diagnostic: each root row's guidance value computed in ISOLATION — fresh killer table, full
/// (-inf, +inf) window — so it is the row's exact value at that shape, independent of which rows
/// were searched before it. Same row set and node shape as the beam's guidance pass.
pub fn isolated_guidance(
    sim: &mut Sim, seat: Seat, view: &BattleView, w: &Weights, depth: u32, opts: &SearchOpts,
) -> Vec<(Option<Mv>, f64)> {
    let saved_fc = sim.fork_counter();
    let key = view.bk;
    let depth = depth.clamp(1, MAX_DEPTH);
    let (my, opp) = action_lists(sim, seat, key, view.switch_flag, 0, rank_mode(opts));
    let my = apply_vetoes(sim, seat, view, my, opts);
    let mut out = Vec::new();
    for a in &my {
        let mut worst = f64::INFINITY;
        for o in &opp {
            let mut k: Killers = [[None; 2]; MAX_DEPTH as usize + 1];
            let child = step(sim, seat, key, *a, *o);
            let v = value(
                sim, seat, child, &Node::new(w, 0, opts.guide_actions, 0, opts), depth.saturating_sub(2),
                f64::NEG_INFINITY, f64::INFINITY, &mut k,
            );
            sim.dispose_fork(child);
            worst = worst.min(v);
        }
        out.push((*a, worst));
    }
    sim.set_fork_counter(saved_fc);
    out
}

/// Diagnostic: each root row's FULL-depth value in isolation (fresh killers, full window), with
/// the shipped interior caps (`full_width = false`) or with every interior node full-width.
pub fn isolated_deep(
    sim: &mut Sim, seat: Seat, view: &BattleView, w: &Weights, depth: u32, opts: &SearchOpts, full_width: bool,
) -> Vec<(Option<Mv>, f64)> {
    let saved_fc = sim.fork_counter();
    let key = view.bk;
    let depth = depth.clamp(1, MAX_DEPTH);
    let (my, opp) = action_lists(sim, seat, key, view.switch_flag, 0, rank_mode(opts));
    let my = apply_vetoes(sim, seat, view, my, opts);
    let (ia, iad) = if full_width { (0, 0) } else { (opts.int_actions, opts.int_actions_deep) };
    let mut out = Vec::new();
    for a in &my {
        let mut worst = f64::INFINITY;
        for o in &opp {
            let mut k: Killers = [[None; 2]; MAX_DEPTH as usize + 1];
            let child = step(sim, seat, key, *a, *o);
            let v = value(
                sim, seat, child, &Node::new(w, opts.settle_rounds, ia, iad, opts), depth - 1,
                f64::NEG_INFINITY, f64::INFINITY, &mut k,
            );
            sim.dispose_fork(child);
            worst = worst.min(v);
        }
        out.push((*a, worst));
    }
    sim.set_fork_counter(saved_fc);
    out
}

/// Root-row value trace for diagnostics: `(action, phase, value)` per evaluated root row, where
/// phase 0 = beam guidance value, 1 = deepened value, 2 = plain maximin value. Off (None) unless a
/// caller installs a Vec; the search only pushes, never reads it.
pub mod trace {
    use crate::view::Mv;
    use std::cell::RefCell;
    thread_local! {
        pub static ROOT: RefCell<Option<Vec<(Option<Mv>, u8, f64)>>> = const { RefCell::new(None) };
    }
    pub fn push(a: Option<Mv>, phase: u8, v: f64) {
        ROOT.with(|r| {
            if let Some(t) = r.borrow_mut().as_mut() {
                t.push((a, phase, v));
            }
        });
    }
}

pub fn decide_with(
    sim: &mut Sim, seat: Seat, view: &BattleView, pm: Mv, w: &Weights, depth: u32, peek: bool, mixed: bool,
    rng: &mut JsRng, opts: &SearchOpts,
) -> Mv {
    let saved_fc = sim.fork_counter();
    match catch_unwind(AssertUnwindSafe(|| decide_inner(sim, seat, view, pm, w, depth, peek, mixed, rng, opts))) {
        Ok(mv) => mv,
        Err(_) => {
            // The panic escaped mid-`_executeInternal`, so its trailing reset never ran; clear the
            // write-gates here or the next decide inherits a dirty world.
            sim.world.reset_transient();
            sim.set_fork_counter(saved_fc);
            fallback(sim, seat, view, rng)
        }
    }
}

#[allow(clippy::too_many_arguments)]
fn decide_inner(
    sim: &mut Sim, seat: Seat, view: &BattleView, pm: Mv, w: &Weights, depth: u32, peek: bool, mixed: bool,
    rng: &mut JsRng, opts: &SearchOpts,
) -> Mv {
    let depth = depth.clamp(1, MAX_DEPTH);
    let saved_fc = sim.fork_counter();
    let key = view.bk;

    // CPU passive (opp forced-switch) — nothing to choose.
    if view.switch_flag == 0 {
        sim.set_fork_counter(saved_fc);
        return Mv { move_index: NO_OP_INDEX, extra_data: 0 };
    }

    let mut k: Killers = [[None; 2]; MAX_DEPTH as usize + 1];
    let (my, opp_full) = action_lists(sim, seat, key, view.switch_flag, 0, rank_mode(opts));
    let my = apply_vetoes(sim, seat, view, my, opts);
    // Peek-at-root: the opponent's move IS revealed this turn (`pm`) → best-respond to it (a single
    // opponent action), maximin only deeper. Without peek, the full no-peek grid at the root too.
    let opp = if peek && view.switch_flag != 1 { vec![Some(pm)] } else { opp_full };
    let my = if opts.root_targets && view.switch_flag == 2 { expand_root_targets(sim, seat, key, my) } else { my };
    // The dominance veto runs BEFORE the stall veto: it needs rest in the list as its reference, and
    // the stall veto may remove rest.
    let (my, rest_like) = if opts.dominance_veto && view.switch_flag == 2 {
        dominance_veto(sim, seat, key, my, &opp)
    } else {
        (my, Vec::new())
    };
    // Stall veto. A move with exactly rest's outcome is rest in disguise, so vetoing rest (or one of
    // them) vetoes the whole group — otherwise the loop "breaks" with a move that changes nothing.
    let rest = Some(Mv { move_index: NO_OP_INDEX, extra_data: 0 });
    let my = match opts.stall_veto {
        Some(v) if my.iter().any(|m| *m != Some(v)) => {
            let group = Some(v) == rest || rest_like.contains(&Some(v));
            let vetoed = |m: &Option<Mv>| *m == Some(v) || (group && (*m == rest || rest_like.contains(m)));
            if my.iter().any(|m| !vetoed(m)) {
                my.into_iter().filter(|m| !vetoed(m)).collect()
            } else {
                my.into_iter().filter(|m| *m != Some(v)).collect()
            }
        }
        _ => my,
    };

    // Sparse deepening: guidance-value every root row at depth-1 (interiors capped by
    // `guide_actions`, no settlement), then re-value only the top `beam_k`
    // rows at full depth with lean interiors + settlement. The guidance argmax is always
    // in the beam, and the final pick is the argmax among deepened rows only.
    if opts.beam_k > 0 && depth >= 2 && !mixed {
        // A row at or below the K-th best completed row can never enter the beam (the stable
        // sort keeps the earlier of equal rows), so its guidance value only needs to be a bound.
        let beam_k = opts.beam_k.max(1);
        let mut top_vals: Vec<f64> = Vec::with_capacity(beam_k + 1);
        let mut guided: Vec<(usize, f64)> = Vec::with_capacity(my.len());
        for (i, a) in my.iter().enumerate() {
            let bound = if top_vals.len() >= beam_k { top_vals[beam_k - 1] } else { f64::NEG_INFINITY };
            let mut worst = f64::INFINITY;
            for o in &opp {
                let child = step(sim, seat, key, *a, *o);
                let v = value(sim, seat, child, &Node::new(w, 0, opts.guide_actions, 0, opts), depth - 2, bound, worst, &mut k);
                sim.dispose_fork(child);
                if v < worst {
                    worst = v;
                }
                if worst <= bound {
                    break;
                }
            }
            if worst > bound {
                top_vals.push(worst);
                top_vals.sort_by(|a, b| b.total_cmp(a));
                top_vals.truncate(beam_k);
            }
            trace::push(*a, 0, worst);
            guided.push((i, worst));
        }
        guided.sort_by(|a, b| b.1.total_cmp(&a.1));
        guided.truncate(beam_k);

        let mut best = my[guided[0].0].unwrap_or(Mv { move_index: NO_OP_INDEX, extra_data: 0 });
        let mut best_val = f64::NEG_INFINITY;
        let samples = opts.salt_samples.max(1);
        for &(i, _) in &guided {
            let mut worst = f64::INFINITY;
            for o in &opp {
                // Mean over sampled salts: under a field the row's value is a distribution,
                // and picking one salt is picking the roll rather than pricing it.
                // A mean of bounds is not a bound, so only a single sample searches windowed.
                let (lo, hi) = if samples == 1 { (best_val, worst) } else { (f64::NEG_INFINITY, f64::INFINITY) };
                let mut acc = 0.0f64;
                for s in 0..samples {
                    let child = step_salt(sim, seat, key, my[i], *o, sample_salt(s));
                    acc += value(
                        sim, seat, child,
                        &Node::new(w, opts.settle_rounds, opts.int_actions, opts.int_actions_deep, opts),
                        depth - 1, lo, hi, &mut k,
                    );
                    sim.dispose_fork(child);
                }
                let v = acc / samples as f64;
                if v < worst {
                    worst = v;
                }
                if worst <= best_val {
                    break; // argmax-invariant row prune
                }
            }
            trace::push(my[i], 1, worst);
            if worst > best_val {
                best_val = worst;
                if let Some(m) = my[i] {
                    best = m;
                }
            }
        }
        sim.set_fork_counter(saved_fc);
        return best;
    }

    // Mixed play needs the FULL root grid (Nash weighs every cell) — no pruning here.
    if mixed && my.len() > 1 && opp.len() > 1 {
        let mut grid = vec![vec![0.0f64; opp.len()]; my.len()];
        for (i, a) in my.iter().enumerate() {
            for (j, o) in opp.iter().enumerate() {
                let child = step(sim, seat, key, *a, *o);
                grid[i][j] = value(sim, seat, child, &Node::new(w, opts.settle_rounds, 0, 0, opts), depth - 1, f64::NEG_INFINITY, f64::INFINITY, &mut k);
                sim.dispose_fork(child);
            }
        }
        sim.set_fork_counter(saved_fc);
        let mix = nash_mix(&grid, 1000);
        let r = rng.next(); // the LIVE stream — a real, seeded decision
        let mut acc = 0.0;
        for (i, &p) in mix.iter().enumerate() {
            acc += p;
            if r < acc {
                return my[i].unwrap_or(Mv { move_index: NO_OP_INDEX, extra_data: 0 });
            }
        }
        return my[my.len() - 1].unwrap_or(Mv { move_index: NO_OP_INDEX, extra_data: 0 });
    }

    // Pure maximin argmax (strict >: ties keep the earliest candidate — deterministic), with the
    // argmax-invariant row prune (a row whose running min can't beat the best row stops early).
    let mut best = my[0].unwrap_or(Mv { move_index: NO_OP_INDEX, extra_data: 0 });
    let mut best_val = f64::NEG_INFINITY;
    for a in &my {
        let mut worst = f64::INFINITY;
        for o in &opp {
            let child = step(sim, seat, key, *a, *o);
            let v = value(sim, seat, child, &Node::new(w, opts.settle_rounds, 0, 0, opts), depth - 1, best_val, worst, &mut k);
            sim.dispose_fork(child);
            if v < worst {
                worst = v;
            }
            if worst <= best_val {
                break; // this action can no longer win the argmax — prune
            }
        }
        trace::push(*a, 2, worst);
        if worst > best_val {
            best_val = worst;
            if let Some(m) = a {
                best = *m;
            }
        }
    }
    sim.set_fork_counter(saved_fc);
    best
}
