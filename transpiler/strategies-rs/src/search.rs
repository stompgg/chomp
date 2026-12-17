//! Depth-limited simultaneous-move **maximin** search over the forward model.
//!
//! At every interior ply the CPU maximizes and the opponent minimizes the CPU-perspective value
//! (a per-turn matrix game backed up by its security value, searched fail-soft alpha-beta). With
//! `peek` the root instead best-responds to the revealed opponent move. Leaves score through the
//! linear evaluator (`score_state`, seat weights). Depth is capped at [`MAX_DEPTH`].
//!
//! Determinism: runs on a scratch rng copy + restored fork counter, disposes
//! every fork depth-first (only O(depth) live at once), and breaks ties by the
//! earliest candidate — so the choice is a pure function of the position.
//!
//! Width: the default [`SearchOpts`] is full width — every node offers all moves, switches and
//! rest. The shipped shape ([`MUNCH_SINGLES`]) is not: a depth-1 guidance pass ranks the root rows
//! and only the top `beam_k` are deepened, and interior candidate lists are capped
//! (`int_actions` / `int_actions_deep`), which drops trailing switches and then the weakest moves
//! while always keeping rest.

use std::panic::{catch_unwind, AssertUnwindSafe};

use chomp_rt::B256;

use crate::evaluator::{score_state, Weights};
use crate::jsrng::JsRng;
use crate::sim::{HypoMove, Sim};
use crate::shared::get_move_base_power;
use crate::view::{
    active_mon_indices, apply_hypothetical_from, calculate_valid_moves, capture_view,
    mon_current_stamina, move_slot, winner_index, BattleView, Mv, Seat, NO_OP_INDEX,
    VCPU,
};

/// Search shape: beam, interior caps, leaf settlement and root shaping. Zero-valued = the
/// full-width search; [`MUNCH_SINGLES`] is the shipped shape.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct SearchOpts {
    /// Rest-vs-rest rounds applied at each leaf before scoring, so queued/periodic
    /// effects (Q5, burn ticks) materialize inside the eval. With a beam, settlement
    /// runs only in the deepened phase (guidance stays at today's cost).
    pub settle_rounds: u32,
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
    /// Root tie-break toward rest over non-damaging actions: rest is valued before any status
    /// move or switch, so those must beat it STRICTLY to be picked. The fitted eval saturates
    /// stamina (`F_STAM_SAT` clamps at 5) and regen caps wash a spent point out within a ply or
    /// two, so a stamina-burning no-op ties rest exactly and the old first-row rule took it.
    /// Damaging moves keep winning their ties (resting ahead of them too lost h2h). Interior
    /// nodes only return values, so order can't matter there.
    pub rest_first: bool,
    /// The CPU's active just entered (its first decision this stint). Set by the bot per decision;
    /// feeds Preordain's blind call.
    pub fresh_entry: bool,
}

/// Depth, shape and loop breaker munch ACTUALLY ships as the Hell tier (`DEFAULT_MAXIMIN_BEAM`). The arena's
/// default `SearchOpts` is full-width with no beam — an idealized search no player ever faces —
/// so any claim about the live CPU has to be measured against this, not against that.
/// `dominance_veto` and `root_targets` are ahead of munch here until they are ported there.
pub const MUNCH_SINGLES_DEPTH: u32 = 3;
pub const MUNCH_SINGLES: SearchOpts = SearchOpts {
    settle_rounds: 0,
    beam_k: 2,
    guide_actions: 0,
    int_actions: 4,
    int_actions_deep: 2,
    rank_capped: true,
    salt_samples: 0,
    stall_break: 3,
    stall_any: true,
    stall_veto: None,
    dominance_veto: true,
    root_targets: true,
    rest_first: true,
    fresh_entry: false,
};

/// Hard cap on search depth (ruled 2026-07-12).
pub const MAX_DEPTH: u32 = 3;
/// Branching cap per side per node when no tighter cap is set.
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
    moves
        .iter()
        .map(|m| {
            move_slot(sim, seat, key, VCPU, active, m.move_index as usize)
                .map(|slot| get_move_base_power(sim, seat, key, VCPU, active, slot))
                .unwrap_or(0)
        })
        .collect()
}

/// Candidate actions for `seat` at `key`: all moves + all switches + rest, capped at
/// `cap` (0 = [`MAX_ACTIONS`]). Rest is ALWAYS kept — banking stamina is a real line
/// (and the opponent model needs it too: greedy/heuristic rest); the cap then trims
/// trailing switches, and only after those the weakest moves.
fn candidates(sim: &mut Sim, seat: Seat, key: B256, cap: usize, rank: bool) -> Vec<Mv> {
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
    if rank && moves.len() > room {
        let bp = move_base_powers(sim, seat, key, &moves);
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
    sim: &mut Sim, seat: Seat, key: B256, flag: u8, cap: usize, rank: bool,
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

/// Live mons per side, `(cpu, opp)`, from a view's KO bitmaps.
fn alive(view: &BattleView) -> (i64, i64) {
    (
        view.p1.len() as i64 - (view.cpu_ko & 0xff).count_ones() as i64,
        view.p0.len() as i64 - (view.opp_ko & 0xff).count_ones() as i64,
    )
}

/// Score a leaf after up to `settle_rounds` rest-vs-rest turns (stops early on a forced-switch
/// flag or terminal — the settled score's HP/KO terms then carry the payoff). `view` is the
/// leaf's own view, already captured by the caller.
fn leaf_score(sim: &mut Sim, seat: Seat, mut view: BattleView, w: &Weights, settle_rounds: u32) -> f64 {
    let mut owned: Vec<B256> = Vec::new();
    for _ in 0..settle_rounds {
        // The KO counts below can lag the engine's verdict, and the engine panics on a battle it
        // considers finished, so test the winner before every settling step (as `value` does).
        if winner_index(sim, view.bk, seat) != 2 || view.switch_flag != 2 {
            break;
        }
        let child = step(sim, seat, view.bk, Some(REST_MV), Some(REST_MV));
        owned.push(child);
        view = capture_view(sim, seat, child);
        let (cpu_alive, opp_alive) = alive(&view);
        if cpu_alive <= 0 || opp_alive <= 0 {
            break;
        }
    }
    let score = score_state(sim, seat, &view, w);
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
    rank: bool,
}

impl<'a> Node<'a> {
    fn new(w: &'a Weights, settle_rounds: u32, int_cap: usize, int_cap_deep: usize, opts: &SearchOpts) -> Self {
        Node { w, settle_rounds, int_cap, int_cap_deep, rank: opts.rank_capped }
    }
}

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

/// Recursive value of the position at `key`, CPU-perspective. `int_cap` bounds interior
/// candidate lists (0 = full width). Fail-soft alpha-beta: a value outside `(alpha, beta)` is
/// only a bound on the side it fell, which is all the caller reads.
fn value(sim: &mut Sim, seat: Seat, key: B256, n: &Node, depth: u32, alpha: f64, beta: f64, k: &mut Killers) -> f64 {
    let view = capture_view(sim, seat, key);
    let (cpu_alive, opp_alive) = alive(&view);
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
        return leaf_score(sim, seat, view, n.w, n.settle_rounds);
    }

    let cap = if depth >= 2 || n.int_cap_deep == 0 { n.int_cap } else { n.int_cap_deep };
    let (mut my, mut opp) = action_lists(sim, seat, key, view.switch_flag, cap, n.rank);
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

/// A safe legal move for the fallback path (first move → switch → rest).
fn fallback(sim: &mut Sim, seat: Seat, view: &BattleView, rng: &mut JsRng) -> Mv {
    if view.switch_flag == 0 {
        return REST_MV;
    }
    let v = calculate_valid_moves(sim, seat, view.bk, rng);
    v.moves
        .first()
        .or_else(|| v.switches.first())
        .or_else(|| v.no_op.first())
        .copied()
        .unwrap_or(REST_MV)
}

/// One root candidate per valid team-slot target for moves whose InputType takes one (the
/// enumeration otherwise offers a single arbitrary pick, so the useful target may never be seen).
fn expand_root_targets(sim: &mut Sim, seat: Seat, view: &BattleView, my: Vec<Option<Mv>>) -> Vec<Option<Mv>> {
    let key = view.bk;
    let mut out: Vec<Option<Mv>> = Vec::with_capacity(my.len() + 6);
    for m in my {
        let targets = match m {
            Some(mv) if mv.move_index < 4 => move_slot(sim, seat, key, VCPU, view.cpu_active, mv.move_index as usize)
                .and_then(|slot| crate::view::move_targets(sim, seat, key, view.cpu_active, slot)),
            _ => None,
        };
        let (Some(mv), Some(targets)) = (m, targets) else {
            out.push(m);
            continue;
        };
        let before = out.len();
        for t in targets {
            let cand = Some(Mv { move_index: mv.move_index, extra_data: t });
            if !out.contains(&cand) && sim.validate_move(key, seat.phys(VCPU), mv.move_index, t) {
                out.push(cand);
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
    sim: &mut Sim, seat: Seat, view: &BattleView, my: Vec<Option<Mv>>, opp: &[Option<Mv>],
) -> (Vec<Option<Mv>>, Vec<Option<Mv>>) {
    use crate::audit::signature;
    let key = view.bk;
    // The mon that acts this turn. Its stamina is the one quantity allowed to differ, and it is
    // keyed by the ACTING mon, not the post-turn active: a forced switch or KO in the reply moves
    // the active slot, and the mover's own stamina must not then read as a state difference.
    let mover = view.cpu_active;
    let skip = Some((seat.cpu, mover)); // signature() reads physical sides
    let tested: Vec<bool> = my
        .iter()
        .map(|m| match m {
            Some(mv) if mv.move_index < 4 => move_slot(sim, seat, key, VCPU, mover, mv.move_index as usize)
                .map(|slot| !crate::view::slot_is_damaging(sim, key, slot))
                .unwrap_or(false),
            _ => false,
        })
        .collect();
    if !my.contains(&Some(REST_MV)) || !tested.contains(&true) {
        return (my, Vec::new());
    }
    // Rest's outcome per opponent reply, computed once.
    let mut rest_rows: Vec<(Vec<u8>, i64)> = Vec::with_capacity(opp.len());
    for o in opp {
        let c = step(sim, seat, key, Some(REST_MV), *o);
        rest_rows.push((signature(sim, c, skip), mon_current_stamina(sim, seat, c, VCPU, mover)));
        sim.dispose_fork(c);
    }
    let mut kept = Vec::with_capacity(my.len());
    let mut equivalents = Vec::new();
    for (m, test) in my.into_iter().zip(tested) {
        if !test {
            kept.push(m);
            continue;
        }
        let (mut dominated, mut strictly) = (true, false);
        for (o, (rest_sig, rest_sta)) in opp.iter().zip(&rest_rows) {
            let c = step(sim, seat, key, m, *o);
            let sta = mon_current_stamina(sim, seat, c, VCPU, mover);
            // Stamina first: a move that keeps more stamina than rest can't be dominated, and the
            // full signature is the expensive read.
            dominated = sta <= *rest_sta && signature(sim, c, skip) == *rest_sig;
            sim.dispose_fork(c);
            if !dominated {
                break;
            }
            strictly |= sta < *rest_sta;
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

/// A regular move whose slot deals damage (false for rest, switches and status moves).
fn is_damaging(sim: &mut Sim, seat: Seat, view: &BattleView, m: Option<Mv>) -> bool {
    match m {
        Some(mv) if mv.move_index < 4 => move_slot(sim, seat, view.bk, VCPU, view.cpu_active, mv.move_index as usize)
            .map(|slot| crate::view::slot_is_damaging(sim, view.bk, slot))
            .unwrap_or(false),
        _ => false,
    }
}

/// Tie-break order for root rows: damaging moves, then rest, then everything else (status moves,
/// switches), each group in its original order. The argmax keeps the earliest of equal rows.
fn tie_rank(m: Option<Mv>, damaging: bool) -> u8 {
    if damaging {
        0
    } else if m == Some(REST_MV) {
        1
    } else {
        2
    }
}

/// Choose the CPU's action by depth-`depth` maximin search over the root my×opp payoff grid,
/// shaped by `opts`. A reverting hypothetical (checked-arithmetic
/// overflow deep in a fork — an unreachable state) would panic mid-search; we contain it to this
/// one decision and fall back to a legal move. Leaked forks are reclaimed when the world drops.
#[allow(clippy::too_many_arguments)]
pub fn decide_with(
    sim: &mut Sim, seat: Seat, view: &BattleView, pm: Mv, w: &Weights, depth: u32, peek: bool,
    rng: &mut JsRng, opts: &SearchOpts,
) -> Mv {
    let saved_fc = sim.fork_counter();
    match catch_unwind(AssertUnwindSafe(|| decide_inner(sim, seat, view, pm, w, depth, peek, opts))) {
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

/// Guidance value of root row `a` (depth-1 shape, no settlement): exact above `bound`, else
/// only an upper bound. The reply that refuted the row moves to the front of `opp`. A blind row
/// is the exact prior-weighted mean over its replies instead.
#[allow(clippy::too_many_arguments)]
fn guide_row(
    sim: &mut Sim, seat: Seat, key: B256, w: &Weights, depth: u32, opts: &SearchOpts, a: Option<Mv>,
    opp: &mut [Option<Mv>], blind: Option<&Blind>, bound: f64, k: &mut Killers,
) -> f64 {
    let node = Node::new(w, 0, opts.guide_actions, 0, opts);
    if let Some(b) = blind {
        return b.value(sim, seat, key, a, &node, depth - 2, 1, k);
    }
    let mut worst = f64::INFINITY;
    let mut refute = 0usize;
    for (j, o) in opp.iter().enumerate() {
        let child = step(sim, seat, key, a, *o);
        let v = value(sim, seat, child, &node, depth - 2, bound, worst, k);
        sim.dispose_fork(child);
        if v < worst {
            worst = v;
            refute = j;
        }
        if worst <= bound {
            break;
        }
    }
    opp[..=refute].rotate_right(1);
    worst
}

/// Full-depth value of root row `a` (lean interiors + settlement): exact above `floor`, else only
/// an upper bound. The reply that refuted the row moves to the front of `opp`. A blind row is the
/// exact prior-weighted mean over its replies instead.
#[allow(clippy::too_many_arguments)]
fn deep_row(
    sim: &mut Sim, seat: Seat, key: B256, w: &Weights, depth: u32, opts: &SearchOpts, a: Option<Mv>,
    opp: &mut [Option<Mv>], blind: Option<&Blind>, floor: f64, k: &mut Killers,
) -> f64 {
    let samples = opts.salt_samples.max(1);
    let node = Node::new(w, opts.settle_rounds, opts.int_actions, opts.int_actions_deep, opts);
    if let Some(b) = blind {
        return b.value(sim, seat, key, a, &node, depth - 1, samples, k);
    }
    let mut worst = f64::INFINITY;
    let mut refute = 0usize;
    for (j, o) in opp.iter().enumerate() {
        // Mean over sampled salts: under a field the row's value is a distribution,
        // and picking one salt is picking the roll rather than pricing it.
        // A mean of bounds is not a bound, so only a single sample searches windowed.
        let (lo, hi) = if samples == 1 { (floor, worst) } else { (f64::NEG_INFINITY, f64::INFINITY) };
        let mut acc = 0.0f64;
        for s in 0..samples {
            let child = step_salt(sim, seat, key, a, *o, sample_salt(s));
            acc += value(sim, seat, child, &node, depth - 1, lo, hi, k);
            sim.dispose_fork(child);
        }
        let v = acc / samples as f64;
        if v < worst {
            worst = v;
            refute = j;
        }
        if worst <= floor {
            break; // argmax-invariant row prune
        }
    }
    opp[..=refute].rotate_right(1);
    worst
}

/// The beam: the top `beam_k` rows by guidance value (stable, so the earlier of equal rows), with
/// `rest_first`'s status rows that out-guided rest moved behind it.
fn beam_order(my: &[Option<Mv>], mut guided: Vec<(usize, f64)>, beam_k: usize, rest_first: bool) -> Vec<(usize, f64)> {
    guided.sort_by(|a, b| b.1.total_cmp(&a.1));
    guided.truncate(beam_k);
    if rest_first {
        // `my` is already in tie order, so a lower index wins a tie. Status rows that out-guided
        // rest move behind it (damaging rows keep their place), so such a row must beat it strictly.
        if let Some(p) = guided.iter().position(|&(i, _)| my[i] == Some(REST_MV)) {
            let rest = guided[p].0;
            guided[..=p].sort_by_key(|&(i, _)| i > rest);
        }
    }
    guided
}

/// Preordain's call never peeks. On a peeking root its row is valued as the mean over every
/// opponent reply, weighted by the blind prior of the reply's action class (split evenly within a
/// class), instead of against the revealed move; its call comes from public state.
struct Blind {
    opp: Vec<Option<Mv>>,
    wts: Vec<f64>,
}

impl Blind {
    /// Exact prior-weighted mean value of row `a` over every reply, each averaged over `samples` salts.
    #[allow(clippy::too_many_arguments)]
    fn value(
        &self, sim: &mut Sim, seat: Seat, key: B256, a: Option<Mv>, node: &Node, depth: u32, samples: u32, k: &mut Killers,
    ) -> f64 {
        let mut acc = 0.0f64;
        for (o, wt) in self.opp.iter().zip(&self.wts) {
            for s in 0..samples {
                let child = step_salt(sim, seat, key, a, *o, sample_salt(s));
                acc += wt * value(sim, seat, child, node, depth, f64::NEG_INFINITY, f64::INFINITY, k);
                sim.dispose_fork(child);
            }
        }
        acc / samples as f64
    }
}

/// Whether root candidate `m` is the active's Preordain.
fn is_preordain_row(sim: &mut Sim, seat: Seat, view: &BattleView, m: Option<Mv>) -> bool {
    match m {
        Some(mv) if mv.move_index < 4 => move_slot(sim, seat, view.bk, VCPU, view.cpu_active, mv.move_index as usize)
            .is_some_and(crate::view::is_preordain),
        _ => false,
    }
}

/// The root rows after every root-only veto, the opponent columns, and the blind valuation for
/// Preordain rows on a peeking root. Shared by the shipped argmax and the styled pick ([`decide_styled`]).
struct Root {
    my: Vec<Option<Mv>>,
    opp: Vec<Option<Mv>>,
    blind: Option<Blind>,
    blind_rows: Vec<bool>,
}

impl Root {
    fn blind_for(&self, i: usize) -> Option<&Blind> {
        self.blind.as_ref().filter(|_| self.blind_rows[i])
    }
}

fn root_rows(sim: &mut Sim, seat: Seat, view: &BattleView, pm: Mv, peek: bool, opts: &SearchOpts) -> Root {
    let (my, opp_full) = action_lists(sim, seat, view.bk, view.switch_flag, 0, opts.rank_capped);
    let blind_opp = if peek && view.switch_flag == 2 { Some(opp_full.clone()) } else { None };
    // Peek-at-root: the opponent's move IS revealed this turn (`pm`) → best-respond to it (a single
    // opponent action), maximin only deeper. Without peek, the full no-peek grid at the root too.
    let opp = if peek && view.switch_flag != 1 { vec![Some(pm)] } else { opp_full };
    let my = if opts.root_targets && view.switch_flag == 2 { expand_root_targets(sim, seat, view, my) } else { my };
    let call = |sim: &mut Sim| crate::view::preordain_call(sim, seat, view.bk, opts.fresh_entry);
    let my: Vec<Option<Mv>> = my
        .into_iter()
        .map(|m| match m {
            Some(mv) if is_preordain_row(sim, seat, view, m) => Some(Mv { extra_data: call(sim), ..mv }),
            _ => m,
        })
        .collect();
    // The dominance veto runs BEFORE the stall veto: it needs rest in the list as its reference, and
    // the stall veto may remove rest.
    let (my, rest_like) = if opts.dominance_veto && view.switch_flag == 2 {
        dominance_veto(sim, seat, view, my, &opp)
    } else {
        (my, Vec::new())
    };
    // Stall veto. A move with exactly rest's outcome is rest in disguise, so vetoing rest (or one of
    // them) vetoes the whole group — otherwise the loop "breaks" with a move that changes nothing.
    let my = match opts.stall_veto {
        Some(v) => {
            let v = Some(v);
            let rest_group = |m: &Option<Mv>| *m == Some(REST_MV) || rest_like.contains(m);
            let group = rest_group(&v);
            let vetoed = |m: &Option<Mv>| *m == v || (group && rest_group(m));
            // Never empty the list: fall back to vetoing just `v`, then to no veto at all.
            let kept: Vec<Option<Mv>> = my.iter().copied().filter(|m| !vetoed(m)).collect();
            let single: Vec<Option<Mv>> = my.iter().copied().filter(|m| *m != v).collect();
            if !kept.is_empty() { kept } else if !single.is_empty() { single } else { my }
        }
        None => my,
    };
    // Ties go to rest over status moves and switches (see `SearchOpts::rest_first`): rows are
    // ordered damaging / rest / other, the guidance sort is stable and both argmax loops replace
    // only on a strictly better row, so the row valued first keeps every tie.
    let my = if opts.rest_first {
        let mut keyed: Vec<(u8, Option<Mv>)> =
            my.into_iter().map(|m| (tie_rank(m, is_damaging(sim, seat, view, m)), m)).collect();
        keyed.sort_by_key(|k| k.0); // stable
        keyed.into_iter().map(|k| k.1).collect()
    } else {
        my
    };
    let blind_rows: Vec<bool> = my.iter().map(|m| blind_opp.is_some() && is_preordain_row(sim, seat, view, *m)).collect();
    let blind = blind_opp.filter(|_| blind_rows.contains(&true)).map(|opp| {
        let prior = crate::view::preordain_prior(sim, seat, view.bk, opts.fresh_entry);
        let class = |m: &Option<Mv>| m.map_or(0, |mv| crate::view::preordain_class(mv) as usize);
        let mut counts = [0usize; 3];
        for m in &opp {
            counts[class(m)] += 1;
        }
        let mass: f64 = (0..3).filter(|&c| counts[c] > 0).map(|c| prior[c]).sum();
        let wts = opp.iter().map(|m| prior[class(m)] / counts[class(m)] as f64 / mass.max(1e-12)).collect();
        Blind { opp, wts }
    });
    Root { my, opp, blind, blind_rows }
}

#[allow(clippy::too_many_arguments)]
fn decide_inner(
    sim: &mut Sim, seat: Seat, view: &BattleView, pm: Mv, w: &Weights, depth: u32, peek: bool, opts: &SearchOpts,
) -> Mv {
    let depth = depth.clamp(1, MAX_DEPTH);
    let saved_fc = sim.fork_counter();
    let key = view.bk;

    // CPU passive (opp forced-switch) — nothing to choose.
    if view.switch_flag == 0 {
        sim.set_fork_counter(saved_fc);
        return REST_MV;
    }

    let mut k: Killers = [[None; 2]; MAX_DEPTH as usize + 1];
    let root = root_rows(sim, seat, view, pm, peek, opts);
    let my = &root.my;

    // Sparse deepening: guidance-value every root row at depth-1 (interiors capped by
    // `guide_actions`, no settlement), then re-value only the top `beam_k`
    // rows at full depth with lean interiors + settlement. The guidance argmax is always
    // in the beam, and the final pick is the argmax among deepened rows only.
    if my.len() == 1 {
        // One legal row: the search can only return it.
        sim.set_fork_counter(saved_fc);
        return my[0].unwrap_or(REST_MV);
    }

    if opts.beam_k > 0 && depth >= 2 {
        // A row at or below the K-th best completed row can never enter the beam (the stable
        // sort keeps the earlier of equal rows), so its guidance value only needs to be a bound.
        let beam_k = opts.beam_k.max(1);
        let mut top_vals: Vec<f64> = Vec::with_capacity(beam_k + 1);
        let mut guided: Vec<(usize, f64)> = Vec::with_capacity(my.len());
        // The reply that refuted a row is tried first against the next (as interior nodes do), so
        // the argmax-invariant row prune fires sooner. Values are unchanged.
        let mut opp = root.opp.clone();
        for (i, a) in my.iter().enumerate() {
            let bound = if top_vals.len() >= beam_k { top_vals[beam_k - 1] } else { f64::NEG_INFINITY };
            let worst = guide_row(sim, seat, key, w, depth, opts, *a, &mut opp, root.blind_for(i), bound, &mut k);
            if worst > bound {
                top_vals.push(worst);
                top_vals.sort_by(|a, b| b.total_cmp(a));
                top_vals.truncate(beam_k);
            }
            guided.push((i, worst));
        }
        let guided = beam_order(my, guided, beam_k, opts.rest_first);

        let mut best = my[guided[0].0].unwrap_or(REST_MV);
        let mut best_val = f64::NEG_INFINITY;
        for &(i, _) in &guided {
            let worst = deep_row(sim, seat, key, w, depth, opts, my[i], &mut opp, root.blind_for(i), best_val, &mut k);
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

    // Pure maximin argmax (strict >: ties keep the earliest candidate — deterministic), with the
    // argmax-invariant row prune (a row whose running min can't beat the best row stops early).
    let mut best = my[0].unwrap_or(REST_MV);
    let mut best_val = f64::NEG_INFINITY;
    let node = Node::new(w, opts.settle_rounds, 0, 0, opts);
    for (i, a) in my.iter().enumerate() {
        if let Some(b) = root.blind_for(i) {
            let v = b.value(sim, seat, key, *a, &node, depth - 1, 1, &mut k);
            if v > best_val {
                best_val = v;
                if let Some(m) = a {
                    best = *m;
                }
            }
            continue;
        }
        let mut worst = f64::INFINITY;
        for o in &root.opp {
            let child = step(sim, seat, key, *a, *o);
            let v = value(sim, seat, child, &node, depth - 1, best_val, worst, &mut k);
            sim.dispose_fork(child);
            if v < worst {
                worst = v;
            }
            if worst <= best_val {
                break; // this action can no longer win the argmax — prune
            }
        }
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

/// Root rows valued by the shipped beam shape, for a policy that picks among near-best rows
/// ([`decide_styled`]). Every value a policy compares is a FULL-depth value; guidance values only
/// gate which rows are worth deepening beyond the shipped beam.
pub struct RootValues<'w> {
    seat: Seat,
    key: B256,
    w: &'w Weights,
    depth: u32,
    opts: SearchOpts,
    opp: Vec<Option<Mv>>,
    blind: Option<Blind>,
    blind_rows: Vec<bool>,
    k: Killers,
    /// Root candidates after every root veto.
    pub rows: Vec<Mv>,
    /// Guidance value per row: exact within the requested band of the best guidance value, else
    /// only an upper bound.
    pub guide: Vec<f64>,
    /// Full-depth value per deepened row and the floor it was searched under (a value at or below
    /// its floor is only an upper bound).
    deep: Vec<Option<(f64, f64)>>,
    /// The row the shipped search picks.
    pub hell: usize,
    /// Rows deepened beyond the shipped beam.
    pub extra: u32,
}

impl RootValues<'_> {
    pub fn guide_best(&self) -> f64 {
        self.guide.iter().copied().fold(f64::NEG_INFINITY, f64::max)
    }

    /// Full-depth value of the shipped pick (always exact).
    pub fn hell_value(&self) -> f64 {
        self.deep[self.hell].map(|(v, _)| v).unwrap_or(f64::NEG_INFINITY)
    }

    /// Full-depth value of row `i`, exact above `floor`.
    pub fn deepen(&mut self, sim: &mut Sim, i: usize, floor: f64) -> f64 {
        if let Some((v, f)) = self.deep[i] {
            if v > f || f <= floor {
                return v; // exact, or already a bound at or below `floor`
            }
        } else {
            self.extra += 1;
        }
        let blind = self.blind.as_ref().filter(|_| self.blind_rows[i]);
        let v = deep_row(sim, self.seat, self.key, self.w, self.depth, &self.opts, Some(self.rows[i]), &mut self.opp, blind, floor, &mut self.k);
        self.deep[i] = Some((v, floor));
        v
    }
}

/// Value the root like the shipped beam search, keeping every row's value instead of only the
/// argmax. Rows within `band` of the best stay exact at both the guidance and the deepened pass;
/// the shipped pick is unchanged. None when the position is not a free beam decision.
#[allow(clippy::too_many_arguments)]
fn root_values<'w>(
    sim: &mut Sim, seat: Seat, view: &BattleView, pm: Mv, w: &'w Weights, depth: u32, peek: bool,
    opts: &SearchOpts, band: f64,
) -> Option<RootValues<'w>> {
    let depth = depth.clamp(1, MAX_DEPTH);
    if view.switch_flag != 2 || opts.beam_k == 0 || depth < 2 {
        return None;
    }
    let key = view.bk;
    let mut k: Killers = [[None; 2]; MAX_DEPTH as usize + 1];
    let root = root_rows(sim, seat, view, pm, peek, opts);
    let my = &root.my;
    let mut opp = root.opp.clone();
    if my.len() < 2 {
        return None; // one legal row: the shipped search returns it without valuing
    }
    let beam_k = opts.beam_k.max(1);
    let mut top_vals: Vec<f64> = Vec::with_capacity(beam_k + 1);
    let mut guide = Vec::with_capacity(my.len());
    for (i, a) in my.iter().enumerate() {
        let bound = if top_vals.len() >= beam_k { top_vals[beam_k - 1] - band } else { f64::NEG_INFINITY };
        let v = guide_row(sim, seat, key, w, depth, opts, *a, &mut opp, root.blind_for(i), bound, &mut k);
        if v > bound {
            top_vals.push(v);
            top_vals.sort_by(|a, b| b.total_cmp(a));
            top_vals.truncate(beam_k);
        }
        guide.push(v);
    }
    let guided = beam_order(my, guide.iter().copied().enumerate().collect(), beam_k, opts.rest_first);
    let mut deep = vec![None; my.len()];
    let (mut hell, mut best_val) = (guided[0].0, f64::NEG_INFINITY);
    for &(i, _) in &guided {
        let floor = best_val - band;
        let v = deep_row(sim, seat, key, w, depth, opts, my[i], &mut opp, root.blind_for(i), floor, &mut k);
        deep[i] = Some((v, floor));
        if v > best_val {
            best_val = v;
            hell = i;
        }
    }
    let rows = my.iter().map(|m| m.unwrap_or(REST_MV)).collect();
    let Root { blind, blind_rows, .. } = root;
    Some(RootValues { seat, key, w, depth, opts: *opts, opp, blind, blind_rows, k, rows, guide, deep, hell, extra: 0 })
}

/// [`decide_with`], except that on a free beam decision `policy` picks the row from the root
/// values (returning its index into `rows`). Every other position plays the shipped search.
#[allow(clippy::too_many_arguments)]
pub fn decide_styled(
    sim: &mut Sim, seat: Seat, view: &BattleView, pm: Mv, w: &Weights, depth: u32, peek: bool, rng: &mut JsRng,
    opts: &SearchOpts, band: f64, policy: &mut dyn FnMut(&mut Sim, &mut RootValues) -> usize,
) -> Mv {
    let saved_fc = sim.fork_counter();
    let run = catch_unwind(AssertUnwindSafe(|| match root_values(sim, seat, view, pm, w, depth, peek, opts, band) {
        Some(mut rv) => {
            let i = policy(sim, &mut rv);
            sim.set_fork_counter(saved_fc);
            Some(rv.rows[i])
        }
        None => None,
    }));
    match run {
        Ok(Some(mv)) => mv,
        Ok(None) => decide_with(sim, seat, view, pm, w, depth, peek, rng, opts),
        Err(_) => {
            sim.world.reset_transient();
            sim.set_fork_counter(saved_fc);
            fallback(sim, seat, view, rng)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::arena::build_team_mon;
    use crate::game::{play_game_hooked, GameSpec};
    use crate::roster::{address_book, load_roster};
    use crate::study::{HellCfg, Pilot};
    use crate::view::active_mon_indices;
    use std::path::PathBuf;

    /// Leaf settlement must not step a battle the engine has already decided. Seed 11229 (an
    /// Embursa draft) reaches, at its turn-14 decision, a settled leaf whose KO counts lag the
    /// engine's verdict; settling it used to fork the finished battle and panic with
    /// GameAlreadyOver. `decide_inner` has no panic fallback, so the bug fails this test.
    #[test]
    fn settled_search_does_not_step_a_decided_battle() {
        let root = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("..").join("..").join("..");
        let root = std::env::var("CHOMP_ROOT").map(PathBuf::from).unwrap_or(root);
        let roster = load_roster(&root);
        let book = address_book();
        let cfg = HellCfg::parse("settle=5");
        let seat = Pilot::Hell(cfg).seat();
        let team = |ids: &[u32]| ids.iter().map(|&i| build_team_mon(roster.mon_by_id(i).unwrap())).collect::<Vec<_>>();
        let (p0_ids, p1_ids) = (vec![11, 0, 4, 8], vec![7, 2, 8, 14]);
        let spec = GameSpec {
            seed: 11229,
            max_turns: 15,
            mons_per_team: 4,
            p0_team: team(&p0_ids),
            p1_team: team(&p1_ids),
            p0_ids,
            p1_ids,
            field: crate::sim::Field::None,
            p0: seat,
            p1: seat,
            peek_seat: None,
        };
        let mut reached = false;
        play_game_hooked(&spec, &book, false, |sim, t, moves, _| {
            if t != 14 {
                return;
            }
            reached = true;
            let bk = sim.battle_key;
            let _ = active_mon_indices(sim, Seat { cpu: 1 }, bk);
            for side in 0..2u8 {
                if moves[side as usize].is_none() {
                    continue;
                }
                let seat = Seat { cpu: side };
                let view = capture_view(sim, seat, bk);
                decide_inner(sim, seat, &view, Mv { move_index: 0, extra_data: 0 }, &cfg.weights, cfg.depth, false, &cfg.opts);
            }
        });
        assert!(reached, "the game ended before turn 14; the regression position moved");
    }

    /// `decide_styled`'s root values name the shipped pick as `hell` at any band, so a persona that
    /// keeps `hell` plays exactly the shipped search.
    #[test]
    fn root_values_name_the_shipped_pick() {
        let root = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("..").join("..").join("..");
        let root = std::env::var("CHOMP_ROOT").map(PathBuf::from).unwrap_or(root);
        let roster = load_roster(&root);
        let book = address_book();
        let ship = crate::bots::SEARCH_SHIPPED;
        let (specs, _) = crate::arena::build_specs_with(&roster, 6, 0xbeefcafe, 10_000, &[(ship, ship)]);
        let w = crate::evaluator::HELL_WEIGHTS;
        let mut checked = 0;
        for spec in &specs {
            play_game_hooked(spec, &book, false, |sim, _, moves, _| {
                let bk = sim.battle_key;
                for side in 0..2usize {
                    let (Some(_), Some(pm)) = (moves[side], moves[1 - side]) else { continue };
                    let seat = Seat { cpu: side as u8 };
                    let view = capture_view(sim, seat, bk);
                    let mut rng = JsRng::new(1);
                    let want = decide_with(sim, seat, &view, pm, &w, MUNCH_SINGLES_DEPTH, true, &mut rng, &MUNCH_SINGLES);
                    for band in [0.0, 40.0, 200.0] {
                        let got = decide_styled(sim, seat, &view, pm, &w, MUNCH_SINGLES_DEPTH, true, &mut rng, &MUNCH_SINGLES, band, &mut |_, rv| rv.hell);
                        assert_eq!(got, want, "seed {} band {band}", spec.seed);
                    }
                    checked += 1;
                }
            });
        }
        assert!(checked > 100, "too few decisions checked: {checked}");
    }
}
