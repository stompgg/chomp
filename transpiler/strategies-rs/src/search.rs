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
//! Shape (munch's shipped Hell, `DEFAULT_MAXIMIN_BEAM`): a guidance pass values every root row at
//! depth-1 over full-width interiors, and only the top [`BEAM_K`] rows are deepened to full depth
//! with capped interiors ([`INT_CAP`], [`INT_CAP_DEEP`] at the last ply), which drop trailing
//! switches and then the weakest moves by base power while always keeping rest. Root shaping:
//! one row per valid team-slot target, the dominance veto, the stall veto and rest-first ties.

use std::cell::RefCell;

use chomp_rt::B256;

use crate::evaluator::{score_state, score_value, ValueSpec, Weights};
use crate::fizzle::Dead;
use crate::jsrng::JsRng;
use crate::persona::{budget_fallback, deepen_prologue, Band, ForkBudget};
use crate::sim::{HypoMove, Sim};
use crate::shared::get_move_base_power;
use crate::view::{
    active_mon_indices, apply_hypothetical_from, calculate_valid_moves, capture_view,
    mon_current_stamina, move_slot, winner_index, BattleView, Mv, Seat, NO_OP_INDEX,
    VCPU,
};

/// What a decision passes the search besides the position: set by the bot per decision.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct SearchOpts {
    /// The root action vetoed this decision (the stall breaker, from the bot's history).
    pub stall_veto: Option<Mv>,
    /// The CPU's active just entered (its first decision this stint); feeds Preordain's blind call.
    pub fresh_entry: bool,
}

/// The shipped depth. Plan personas' selection rollouts search at depth 2.
pub const MUNCH_SINGLES_DEPTH: u32 = 3;
/// Root rows deepened to full depth after the guidance pass.
pub const BEAM_K: usize = 2;
/// Interior candidate cap in the deepened rows, and at their last ply (rest always kept).
const INT_CAP: usize = 4;
const INT_CAP_DEEP: usize = 2;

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
/// trailing switches, and only after those the weakest moves. `lean` builds the same list without
/// validating switches the cap drops anyway (the risk nodes' lists; the shipped nodes keep the
/// full enumeration).
fn candidates(sim: &mut Sim, seat: Seat, key: B256, cap: usize, lean: bool) -> Vec<Mv> {
    let cap = if cap == 0 { MAX_ACTIONS } else { cap.min(MAX_ACTIONS) };
    let mut local = JsRng::new(ENUM_SEED);
    // On a turn with moves the no-op takes one place, leaving `cap - 1` for moves then switches.
    let v = if lean {
        crate::view::valid_moves_within(sim, seat, key, &mut local, cap.saturating_sub(1).max(1))
    } else {
        calculate_valid_moves(sim, seat, key, &mut local)
    };
    let room = cap.saturating_sub(v.no_op.len()).max(1);
    // Enumeration order is LOADOUT order, so an unranked truncate keeps slot 0 — a heal as
    // readily as the mon's only KO, and an opponent column that can't reach its damage move
    // understates the threat this search exists to fear. Rank only when the cap actually
    // binds, so full-width nodes stay byte-identical; the stable sort keeps slot order on
    // ties, preserving visit-order independence.
    let mut moves = v.moves;
    if moves.len() > room {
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

fn to_hypo(m: Option<Mv>) -> Option<HypoMove> {
    m.map(|m| HypoMove { move_index: m.move_index, salt: SALT, extra_data: m.extra_data })
}

/// Fork one ply from `key`: `my` is the CPU (VCPU) submission, `opp` the
/// opponent (VOPP); either is None on a forced-switch turn.
fn step(sim: &mut Sim, seat: Seat, key: B256, my: Option<Mv>, opp: Option<Mv>) -> B256 {
    apply_hypothetical_from(sim, seat, key, to_hypo(opp), to_hypo(my))
}

/// The two sides' action lists at `key` given the (virtual) switch flag:
/// 0 = opp-only acts, 1 = CPU-only acts, 2 = both. A non-acting side is `[None]`.
fn action_lists(sim: &mut Sim, seat: Seat, key: B256, flag: u8, cap: usize, lean: bool) -> (Vec<Option<Mv>>, Vec<Option<Mv>>) {
    let my = if flag != 0 {
        candidates(sim, seat, key, cap, lean).into_iter().map(Some).collect::<Vec<_>>()
    } else {
        vec![None]
    };
    let opp = if flag != 1 {
        let opp_seat = Seat { cpu: 1 - seat.cpu };
        candidates(sim, opp_seat, key, cap, lean).into_iter().map(Some).collect::<Vec<_>>()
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

/// The leaf evaluator a search scores positions with: the linear evaluator under a weight vector
/// (every shipped bot), or a value persona's value system (`values.rs`).
#[derive(Clone, Copy)]
pub enum Leaf<'a> {
    Linear(&'a Weights),
    Value(&'a ValueSpec),
}

impl Leaf<'_> {
    fn score(self, sim: &mut Sim, seat: Seat, view: &BattleView) -> f64 {
        match self {
            Leaf::Linear(w) => score_state(sim, seat, view, w),
            Leaf::Value(v) => score_value(sim, seat, view, v),
        }
    }

    /// The risk attitude of the deepened rows' interior opponent nodes (0 = maximin).
    fn risk(self) -> f64 {
        match self {
            Leaf::Linear(_) => 0.0,
            Leaf::Value(v) => v.risk,
        }
    }
}

/// Per-search interior-node shape, threaded through the recursion: the evaluator and the interior
/// candidate cap (0 = full width), with its own cap at the last ply.
#[derive(Clone, Copy)]
struct Node<'a> {
    w: Leaf<'a>,
    int_cap: usize,
    int_cap_deep: usize,
    /// 0: the opponent minimises (maximin). λ > 0: a row is worth (1-λ)·worst + λ·mean over the
    /// opponent's replies, every reply valued exactly ([`risk_value`]).
    risk: f64,
    keep: Keep<'a>,
}

/// The forks the guidance pass makes two plies below the root, kept for the deepened rows' risk
/// nodes ([`risk_value`]). At depth 3 a risk node sits where the guidance node of the same root row
/// and reply does, and its children are that node's children: the same moves forked from the same
/// state, so a kept fork IS the risk node's child. Only searches with a risk node keep anything
/// (the shipped searches never do). The forks of a row that leaves the beam are disposed at once
/// (only a beam row is deepened unasked, and live forks slow every fork), the rest with the root
/// values ([`RootValues::release`]).
#[derive(Default)]
struct Kept {
    /// The root row and reply the node being searched hangs under.
    path: Pair,
    /// The current guidance node's children a risk node would ask for: its candidates on each side,
    /// capped as there.
    wanted: (Vec<Option<Mv>>, Vec<Option<Mv>>),
    /// Per root row and reply, its guidance node's kept children by their own moves.
    forks: Vec<(Pair, Vec<(Pair, B256)>)>,
}

/// A CPU move and an opponent move (either None for a side that does not act).
type Pair = (Option<Mv>, Option<Mv>);

impl Kept {
    /// Dispose every fork kept under root row `a`.
    fn release_row(&mut self, sim: &mut Sim, a: Option<Mv>) {
        self.forks.retain(|(path, kids)| {
            if path.0 != a {
                return true;
            }
            for &(_, fork) in kids {
                sim.dispose_fork(fork);
            }
            false
        });
    }
}

/// What a node does with its children's forks: dispose them (`Off`), keep them under the current
/// root path (`Store`: the guidance node one ply below the root), or look its risk node's children
/// up first (`Load`: a deepened row's node there).
#[derive(Clone, Copy)]
enum Keep<'a> {
    Off,
    Store(&'a RefCell<Kept>),
    Load(&'a RefCell<Kept>),
}

impl Keep<'_> {
    /// Mark the root row and reply the next node hangs under.
    fn at(self, a: Option<Mv>, o: Option<Mv>) {
        if let Keep::Store(kept) | Keep::Load(kept) = self {
            kept.borrow_mut().path = (a, o);
        }
    }

    /// Entering a node at `key`: a `Store` node notes which children to keep.
    fn enter(self, sim: &mut Sim, seat: Seat, key: B256, flag: u8) {
        if let Keep::Store(kept) = self {
            kept.borrow_mut().wanted = action_lists(sim, seat, key, flag, INT_CAP, true);
        }
    }

    /// Done with the current node's child `(a, o)`: kept if a risk node would ask for it, else
    /// disposed.
    fn done(self, sim: &mut Sim, a: Option<Mv>, o: Option<Mv>, child: B256) {
        if let Keep::Store(kept) = self {
            let kept = &mut *kept.borrow_mut();
            if kept.wanted.0.contains(&a) && kept.wanted.1.contains(&o) {
                match kept.forks.iter_mut().find(|(p, _)| *p == kept.path) {
                    Some((_, kids)) => kids.push(((a, o), child)),
                    None => kept.forks.push((kept.path, vec![((a, o), child)])),
                }
                return;
            }
        }
        sim.dispose_fork(child);
    }

    /// The kept child `(a, o)` of the current node, if any.
    fn find(self, a: Option<Mv>, o: Option<Mv>) -> Option<B256> {
        let Keep::Load(kept) = self else { return None };
        let kept = kept.borrow();
        let (_, kids) = kept.forks.iter().find(|(p, _)| *p == kept.path)?;
        kids.iter().find(|&&(p, _)| p == (a, o)).map(|&(_, fork)| fork)
    }
}

impl Node<'_> {
    /// The candidate cap of a node at `depth`: `int_cap`, or `int_cap_deep` at the last ply.
    fn cap(&self, depth: u32) -> usize {
        if depth >= 2 || self.int_cap_deep == 0 { self.int_cap } else { self.int_cap_deep }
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

/// A decided position's value (None while the battle is on): a win or a loss, discounted by mate
/// distance (more remaining depth = terminal reached sooner, so faster wins and later losses
/// score strictly better: no dithering at the kill).
fn decided(sim: &mut Sim, seat: Seat, key: B256, view: &BattleView, depth: u32) -> Option<f64> {
    let (cpu_alive, opp_alive) = alive(view);
    if opp_alive <= 0 {
        return Some(WIN + depth as f64);
    }
    if cpu_alive <= 0 {
        return Some(LOSS - depth as f64);
    }
    // The KO counts can lag the engine's own verdict, and `_executeInternal` panics on a battle
    // it considers finished — so score a decided node here rather than forking one.
    match winner_index(sim, key, seat) {
        2 => None,
        w if w == VCPU => Some(WIN + depth as f64),
        _ => Some(LOSS - depth as f64),
    }
}

/// Recursive value of the position at `key`, CPU-perspective. `int_cap` bounds interior
/// candidate lists (0 = full width). Fail-soft alpha-beta: a value outside `(alpha, beta)` is
/// only a bound on the side it fell, which is all the caller reads.
#[allow(clippy::too_many_arguments)]
fn value(sim: &mut Sim, seat: Seat, key: B256, n: &Node, depth: u32, alpha: f64, beta: f64, k: &mut Killers) -> f64 {
    let view = capture_view(sim, seat, key);
    if let Some(v) = decided(sim, seat, key, &view, depth) {
        return v;
    }
    if depth == 0 {
        return n.w.score(sim, seat, &view);
    }

    let cap = n.cap(depth);
    // A risk node builds its lists lean (the same lists); every other node as it always has.
    let (mut my, mut opp) = action_lists(sim, seat, key, view.switch_flag, cap, n.risk > 0.0);
    let d = depth as usize;
    hint_first(&mut my, k[d][0]);
    hint_first(&mut opp, k[d][1]);
    if n.risk > 0.0 {
        return risk_value(sim, seat, key, n, depth, &my, &opp, alpha, k);
    }
    let (keep, below) = (n.keep, Node { keep: Keep::Off, ..*n });
    let n = &below;
    keep.enter(sim, seat, key, view.switch_flag);
    let mut best = f64::NEG_INFINITY;
    for a in &my {
        let mut worst = f64::INFINITY;
        let mut refute = 0usize;
        for (j, o) in opp.iter().enumerate() {
            let lo = best.max(alpha);
            let child = step(sim, seat, key, *a, *o);
            let v = value(sim, seat, child, n, depth - 1, lo, worst.min(beta), k);
            keep.done(sim, *a, *o, child);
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

/// [`value`]'s node under a risk attitude: each row is (1-λ)·worst + λ·mean over every reply, each
/// reply valued exactly; the CPU takes the best row. Only this node mixes: the plies below it are
/// plain maximin, so the attitude applies to the opponent's first reply.
///
/// Fail-soft like [`value`]: exact above `alpha`, else an upper bound at or below `alpha`. The rows
/// are bounded before they are valued ([`RiskKid`]), the most promising row is valued first, and a
/// row whose bound cannot beat the best row (or `alpha`) is never finished. A finished row sums its
/// replies in candidate order, so every exact value is bit-for-bit the unpruned node's.
#[allow(clippy::too_many_arguments)]
fn risk_value(
    sim: &mut Sim, seat: Seat, key: B256, n: &Node, depth: u32, my: &[Option<Mv>], opp: &[Option<Mv>], alpha: f64,
    k: &mut Killers,
) -> f64 {
    let lam = n.risk;
    let keep = n.keep;
    let below = Node { risk: 0.0, keep: Keep::Off, ..*n };
    let n = &below;
    let width = opp.len() as f64;
    // Phase 1: every reply's child (kept by the guidance pass, or forked), bounded from above.
    let mut kids: Vec<Vec<RiskKid>> = my
        .iter()
        .map(|a| opp.iter().map(|o| RiskKid::bound(sim, seat, key, *a, *o, keep.find(*a, *o), n, depth - 1, k)).collect())
        .collect();
    let row_value = |row: &[RiskKid]| -> f64 {
        let (mut worst, mut sum) = (f64::INFINITY, 0.0f64);
        for kid in row {
            let v = kid.upper();
            worst = worst.min(v);
            sum += v;
        }
        (1.0 - lam) * worst + lam * sum / width
    };
    // Phase 2: rows by bound, best first; finish a row's replies only while it can still win.
    let mut order: Vec<(usize, f64)> = kids.iter().enumerate().map(|(i, row)| (i, row_value(row))).collect();
    order.sort_by(|a, b| b.1.total_cmp(&a.1));
    let (mut best, mut cut) = (f64::NEG_INFINITY, f64::NEG_INFINITY);
    for (i, ub) in order {
        let bar = best.max(alpha);
        let row = &mut kids[i];
        let mut v = ub;
        if v > bar {
            for j in 0..row.len() {
                row[j].finish(sim, seat, n, k);
                v = row_value(row);
                if v <= bar {
                    break;
                }
            }
        }
        if v <= bar {
            cut = cut.max(v);
        } else {
            best = v; // every reply exact: the row's exact value
        }
    }
    for row in kids {
        for kid in row {
            kid.dispose(sim);
        }
    }
    if best > alpha { best } else { best.max(cut) }
}

/// One reply's child under a risk node, at depth 1 or deeper: its exact value once finished, and
/// before that an upper bound. At depth 1 the bound is each CPU row's value against the first
/// opponent reply (the max over rows of a row's first reply bounds the maximin from above), and
/// finishing reuses those leaves, so a finished child costs the leaves plain maximin visits.
struct RiskKid {
    key: B256,
    /// The fork is this node's own (not a kept guidance fork).
    owned: bool,
    exact: Option<f64>,
    my: Vec<Option<Mv>>,
    opp: Vec<Option<Mv>>,
    /// Each CPU row's value against `opp[0]` (depth 1).
    first: Vec<f64>,
}

impl RiskKid {
    #[allow(clippy::too_many_arguments)]
    fn bound(
        sim: &mut Sim, seat: Seat, key: B256, a: Option<Mv>, o: Option<Mv>, kept: Option<B256>, n: &Node, depth: u32,
        k: &mut Killers,
    ) -> RiskKid {
        let (child, owned) = match kept {
            Some(child) => (child, false),
            None => (step(sim, seat, key, a, o), true),
        };
        let mut kid = RiskKid { key: child, owned, exact: None, my: Vec::new(), opp: Vec::new(), first: Vec::new() };
        if depth != 1 {
            let v = value(sim, seat, child, n, depth, f64::NEG_INFINITY, f64::INFINITY, k);
            kid.exact = Some(v);
            return kid;
        }
        // `value`'s depth-1 node.
        let view = capture_view(sim, seat, child);
        kid.exact = decided(sim, seat, child, &view, depth);
        if kid.exact.is_some() {
            return kid;
        }
        let (mut my, mut opp) = action_lists(sim, seat, child, view.switch_flag, n.cap(depth), true);
        hint_first(&mut my, k[1][0]);
        hint_first(&mut opp, k[1][1]);
        kid.first = my.iter().map(|a| leaf(sim, seat, child, *a, opp[0], n, k)).collect();
        if opp.len() == 1 {
            kid.exact = Some(kid.first.iter().copied().fold(f64::NEG_INFINITY, f64::max));
        }
        (kid.my, kid.opp) = (my, opp);
        kid
    }

    /// The exact value, or the bound while unfinished.
    fn upper(&self) -> f64 {
        self.exact.unwrap_or_else(|| self.first.iter().copied().fold(f64::NEG_INFINITY, f64::max))
    }

    /// Value the child exactly: `value`'s depth-1 maximin over the leaves, the first replies reused.
    fn finish(&mut self, sim: &mut Sim, seat: Seat, n: &Node, k: &mut Killers) {
        if self.exact.is_some() {
            return;
        }
        let mut best = f64::NEG_INFINITY;
        for (i, a) in self.my.iter().enumerate() {
            let mut worst = self.first[i];
            for o in &self.opp[1..] {
                if worst <= best {
                    break;
                }
                let v = leaf(sim, seat, self.key, *a, *o, n, k);
                if v < worst {
                    worst = v;
                    k[1][1] = *o;
                }
            }
            if worst > best {
                best = worst;
                k[1][0] = *a;
            }
        }
        self.exact = Some(best);
    }

    fn dispose(self, sim: &mut Sim) {
        if self.owned {
            sim.dispose_fork(self.key);
        }
    }
}

/// A leaf under `key`: one ply forked and scored.
fn leaf(sim: &mut Sim, seat: Seat, key: B256, a: Option<Mv>, o: Option<Mv>, n: &Node, k: &mut Killers) -> f64 {
    let child = step(sim, seat, key, a, o);
    let v = value(sim, seat, child, n, 0, f64::NEG_INFINITY, f64::INFINITY, k);
    sim.dispose_fork(child);
    v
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
    decide_leaf(sim, seat, view, pm, Leaf::Linear(w), depth, peek, rng, opts)
}

/// [`decide_with`] over any leaf evaluator.
#[allow(clippy::too_many_arguments)]
pub fn decide_leaf(
    sim: &mut Sim, seat: Seat, view: &BattleView, pm: Mv, w: Leaf, depth: u32, peek: bool,
    rng: &mut JsRng, opts: &SearchOpts,
) -> Mv {
    match sim.contained(|sim| decide_inner(sim, seat, view, pm, w, depth, peek, opts)) {
        Some(mv) => mv,
        None => fallback(sim, seat, view, rng),
    }
}

/// Guidance value of root row `a` (depth-1 shape, no settlement): exact above `bound`, else
/// only an upper bound. The reply that refuted the row moves to the front of `opp`. A blind row
/// is the exact prior-weighted mean over its replies instead.
#[allow(clippy::too_many_arguments)]
fn guide_row(
    sim: &mut Sim, seat: Seat, key: B256, w: Leaf, depth: u32, a: Option<Mv>, opp: &mut [Option<Mv>],
    blind: Option<&Blind>, bound: f64, k: &mut Killers, kept: Option<&RefCell<Kept>>,
) -> f64 {
    let node = Node { w, int_cap: 0, int_cap_deep: 0, risk: 0.0, keep: kept.map_or(Keep::Off, Keep::Store) };
    row_value(sim, seat, key, a, opp, blind, &node, depth - 2, bound, k)
}

/// Full-depth value of root row `a` (capped interiors): exact above `floor`, else only an upper
/// bound. The reply that refuted the row moves to the front of `opp`. A blind row is the exact
/// prior-weighted mean over its replies instead.
#[allow(clippy::too_many_arguments)]
fn deep_row(
    sim: &mut Sim, seat: Seat, key: B256, w: Leaf, depth: u32, a: Option<Mv>, opp: &mut [Option<Mv>],
    blind: Option<&Blind>, floor: f64, k: &mut Killers, kept: Option<&RefCell<Kept>>,
) -> f64 {
    let node = Node { w, int_cap: INT_CAP, int_cap_deep: INT_CAP_DEEP, risk: w.risk(), keep: kept.map_or(Keep::Off, Keep::Load) };
    row_value(sim, seat, key, a, opp, blind, &node, depth - 1, floor, k)
}

/// Root row `a` against each reply in `opp` under `node`, `depth` more plies: the min, exact above
/// `floor` (a row stops once it cannot beat it: the argmax-invariant row prune), the refuting reply
/// moved to the front of `opp`; a blind row is the prior-weighted mean instead.
#[allow(clippy::too_many_arguments)]
fn row_value(
    sim: &mut Sim, seat: Seat, key: B256, a: Option<Mv>, opp: &mut [Option<Mv>], blind: Option<&Blind>, node: &Node, depth: u32,
    floor: f64, k: &mut Killers,
) -> f64 {
    if let Some(b) = blind {
        return b.value(sim, seat, key, a, node, depth, k);
    }
    let mut worst = f64::INFINITY;
    let mut refute = 0usize;
    for (j, o) in opp.iter().enumerate() {
        let child = step(sim, seat, key, a, *o);
        node.keep.at(a, *o);
        let v = value(sim, seat, child, node, depth, floor, worst, k);
        sim.dispose_fork(child);
        if v < worst {
            worst = v;
            refute = j;
        }
        if worst <= floor {
            break;
        }
    }
    opp[..=refute].rotate_right(1);
    worst
}

/// The beam: the top [`BEAM_K`] rows by guidance value (stable, so the earlier of equal rows), with
/// status rows that out-guided rest moved behind it (rest-first ties).
fn beam_order(my: &[Option<Mv>], mut guided: Vec<(usize, f64)>) -> Vec<(usize, f64)> {
    guided.sort_by(|a, b| b.1.total_cmp(&a.1));
    guided.truncate(BEAM_K);
    // `my` is already in tie order, so a lower index wins a tie. Status rows that out-guided rest
    // move behind it (damaging rows keep their place), so such a row must beat it strictly.
    if let Some(p) = guided.iter().position(|&(i, _)| my[i] == Some(REST_MV)) {
        let rest = guided[p].0;
        guided[..=p].sort_by_key(|&(i, _)| i > rest);
    }
    guided
}

/// Preordain's call never peeks. On a peeking root its row is valued as the mean over every
/// opponent reply, weighted by the blind odds of the call it answers to (split evenly among replies
/// sharing a call), instead of against the revealed move; its call comes from public state.
struct Blind {
    opp: Vec<Option<Mv>>,
    wts: Vec<f64>,
}

impl Blind {
    /// Exact prior-weighted mean value of row `a` over every reply.
    #[allow(clippy::too_many_arguments)]
    fn value(&self, sim: &mut Sim, seat: Seat, key: B256, a: Option<Mv>, node: &Node, depth: u32, k: &mut Killers) -> f64 {
        let mut acc = 0.0f64;
        for (o, wt) in self.opp.iter().zip(&self.wts) {
            let child = step(sim, seat, key, a, *o);
            node.keep.at(a, *o);
            acc += wt * value(sim, seat, child, node, depth, f64::NEG_INFINITY, f64::INFINITY, k);
            sim.dispose_fork(child);
        }
        acc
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
    /// The revealed opposing move the root best-responds to (None = blind).
    reveal: Option<Mv>,
}

impl Root {
    fn blind_for(&self, i: usize) -> Option<&Blind> {
        self.blind.as_ref().filter(|_| self.blind_rows[i])
    }
}

fn root_rows(sim: &mut Sim, seat: Seat, view: &BattleView, pm: Mv, peek: bool, opts: &SearchOpts) -> Root {
    let (my, opp_full) = action_lists(sim, seat, view.bk, view.switch_flag, 0, false);
    let blind_opp = if peek && view.switch_flag == 2 { Some(opp_full.clone()) } else { None };
    // Peek-at-root: the opponent's move IS revealed this turn (`pm`) → best-respond to it (a single
    // opponent action), maximin only deeper. Without peek, the full no-peek grid at the root too.
    let opp = if peek && view.switch_flag != 1 { vec![Some(pm)] } else { opp_full };
    let my = if view.switch_flag == 2 { expand_root_targets(sim, seat, view, my) } else { my };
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
    let (my, rest_like) = if view.switch_flag == 2 {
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
    // Ties go to rest over status moves and switches: the fitted eval saturates stamina
    // (`F_STAM_SAT` clamps at 5) and regen caps wash a spent point out within a ply or two, so a
    // stamina-burning no-op ties rest exactly. Rows are ordered damaging / rest / other, the
    // guidance sort is stable and both argmax passes replace only on a strictly better row, so the
    // row valued first keeps every tie (damaging moves keep winning theirs).
    let my: Vec<Option<Mv>> = {
        let mut keyed: Vec<(u8, Option<Mv>)> =
            my.into_iter().map(|m| (tie_rank(m, is_damaging(sim, seat, view, m)), m)).collect();
        keyed.sort_by_key(|k| k.0); // stable
        keyed.into_iter().map(|k| k.1).collect()
    };
    let blind_rows: Vec<bool> = my.iter().map(|m| blind_opp.is_some() && is_preordain_row(sim, seat, view, *m)).collect();
    let blind = blind_opp.filter(|_| blind_rows.contains(&true)).map(|opp| {
        let prior = crate::view::preordain_prior(sim, seat, view.bk, opts.fresh_entry);
        let odds = crate::view::preordain_slot_odds(sim, seat, view.bk);
        let call = |m: &Option<Mv>| m.map_or(crate::view::CALL_REST, crate::view::preordain_class) as usize;
        let mut counts = [0usize; 6];
        for m in &opp {
            counts[call(m)] += 1;
        }
        let mass_of = |c: usize| crate::view::preordain_call_mass(&prior, &odds, c as u16);
        let mass: f64 = (0..6).filter(|&c| counts[c] > 0).map(mass_of).sum();
        let wts = opp.iter().map(|m| mass_of(call(m)) / counts[call(m)] as f64 / mass.max(1e-12)).collect();
        Blind { opp, wts }
    });
    let reveal = (peek && view.switch_flag != 1).then_some(pm);
    Root { my, opp, blind, blind_rows, reveal }
}

#[allow(clippy::too_many_arguments)]
fn decide_inner(
    sim: &mut Sim, seat: Seat, view: &BattleView, pm: Mv, w: Leaf, depth: u32, peek: bool, opts: &SearchOpts,
) -> Mv {
    let depth = depth.clamp(2, MAX_DEPTH);
    let saved_fc = sim.fork_counter();
    let key = view.bk;

    // CPU passive (opp forced-switch) — nothing to choose.
    if view.switch_flag == 0 {
        sim.set_fork_counter(saved_fc);
        return REST_MV;
    }

    // The beam: guidance-value every root row at depth-1 over full-width interiors, then re-value
    // only the top `BEAM_K` rows at full depth with capped interiors. The guidance argmax is
    // always in the beam, and the pick is the argmax among deepened rows only.
    let root = root_rows(sim, seat, view, pm, peek, opts);
    let mv = if root.my.len() == 1 {
        root.my[0].unwrap_or(REST_MV) // one legal row: the search can only return it
    } else {
        let mut rv = beam_values(sim, seat, key, w, depth, root, Reach { band: 0.0, of_best: false });
        rv.release(sim);
        rv.rows[rv.hell]
    };
    sim.set_fork_counter(saved_fc);
    mv
}

/// Root rows valued by the shipped beam shape, for a policy that picks among near-best rows
/// ([`decide_styled`]). Every value a policy compares is a FULL-depth value; guidance values only
/// gate which rows are worth deepening beyond the shipped beam.
pub struct RootValues<'w> {
    seat: Seat,
    key: B256,
    w: Leaf<'w>,
    depth: u32,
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
    /// The guidance pass's kept forks (searches with a risk node only).
    kept: Option<RefCell<Kept>>,
    /// The revealed opposing move (None = blind), for [`Self::dead`].
    reveal: Option<Mv>,
    /// Rows already checked by [`Self::dead`].
    verdicts: crate::fizzle::Verdicts,
    /// A persona's own-work budget for the decision ([`EXTRA_FORKS`]).
    pub(crate) budget: ForkBudget,
}

/// Forks a singles persona's own work may spend per decision beyond its root (the search valuing
/// the root rows): selection rollouts and landing probes before the root, then deepens, dead checks
/// and next-board forks. Work asked for past it is refused and the decision plays
/// [`Band::fallback`]; work already under way finishes, so a decision can overshoot by one
/// deepen, check or rollout. Count, not time, so the pick is the same on any machine (munch must
/// mirror it exactly), as `doubles::EXTRA_FORKS` in doubles. At 800 it binds on under 0.4% of
/// decisions blind (0.06% peeking, the Ramp's) and moves no persona's strength or novelty beyond
/// noise; at 400 it cost the Explorer and the Ramp a fifth to a half of their board novelty
/// (notes/PERSONAS.md, "Fork budgets").
pub const EXTRA_FORKS: u64 = 800;

impl RootValues<'_> {
    /// Dispose the forks kept for the deepened rows. Call once the policy has picked.
    pub fn release(&mut self, sim: &mut Sim) {
        if let Some(kept) = self.kept.take() {
            for (_, kids) in kept.into_inner().forks {
                for (_, fork) in kids {
                    sim.dispose_fork(fork);
                }
            }
        }
    }
}

impl Band for RootValues<'_> {
    fn guide(&self) -> &[f64] {
        &self.guide
    }
    fn hell(&self) -> usize {
        self.hell
    }
    fn hell_value(&self) -> f64 {
        self.deep[self.hell].map_or(f64::NEG_INFINITY, |(v, _)| v)
    }
    fn extra(&self) -> u32 {
        self.extra
    }
    fn fallback(&self) -> usize {
        budget_fallback(self.hell, &self.verdicts, &self.deep)
    }

    /// Full-depth value of row `i`, exact above `floor`.
    fn deepen(&mut self, sim: &mut Sim, i: usize, floor: f64) -> f64 {
        if let Some(v) = deepen_prologue(&self.deep, i, floor, &mut self.budget, sim, &mut self.extra) {
            return v;
        }
        let blind = self.blind.as_ref().filter(|_| self.blind_rows[i]);
        let v = deep_row(sim, self.seat, self.key, self.w, self.depth, Some(self.rows[i]), &mut self.opp, blind, floor, &mut self.k, self.kept.as_ref());
        self.deep[i] = Some((v, floor));
        v
    }

    /// Whether row `i` is dead (`fizzle.rs`: a move or a capped rest that changes nothing), against
    /// the revealed move or, blind, every reply that stays in. Each row is checked once per decision.
    fn dead(&mut self, sim: &mut Sim, i: usize) -> Dead {
        let (seat, key, mv, reveal) = (self.seat, self.key, self.rows[i], self.reveal);
        if let Some(d) = self.verdicts.get(i) {
            return d;
        }
        if !self.budget.afford(sim) {
            return Dead::Move; // unchecked: not known live
        }
        self.verdicts.get_or(i, || match crate::fizzle::singles_dead(sim, seat, key, mv, reveal) {
            false => Dead::Live,
            true if mv == Mv::NO_OP => Dead::Rest,
            true => Dead::Move,
        })
    }

    fn rested(&mut self, _: &mut Sim, _: usize) -> Option<usize> {
        self.rows.iter().position(|m| *m == Mv::NO_OP)
    }
}

/// How much of the root a styled policy reads exactly ([`decide_styled_leaf`]).
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Reach {
    /// Rows within `band` of the best stay exact at both the guidance and the deepened pass.
    pub band: f64,
    /// Guidance values are exact only within `band` of the best guidance value (else within it of
    /// the [`BEAM_K`]-th best, a wider set): enough for a `band_pick` gated at `band` itself (no
    /// catastrophe margin), which reads no other row's guidance value.
    pub of_best: bool,
}

/// Value the root like the shipped beam search, keeping every row's value instead of only the
/// argmax (exact as `reach` asks); the shipped pick is unchanged. None when the position is not a
/// free beam decision.
#[allow(clippy::too_many_arguments)]
fn root_values<'w>(
    sim: &mut Sim, seat: Seat, view: &BattleView, pm: Mv, w: Leaf<'w>, depth: u32, peek: bool,
    opts: &SearchOpts, reach: Reach,
) -> Option<RootValues<'w>> {
    if view.switch_flag != 2 {
        return None;
    }
    let root = root_rows(sim, seat, view, pm, peek, opts);
    if root.my.len() < 2 {
        return None; // one legal row: the shipped search returns it without valuing
    }
    Some(beam_values(sim, seat, view.bk, w, depth.clamp(2, MAX_DEPTH), root, reach))
}

/// The shipped beam over `root`: every row's guidance value (depth-1 shape; exact above the
/// [`BEAM_K`]-th best minus `band`, or with `of_best` within `band` of the best, else an upper
/// bound), then the beam rows deepened to full depth (exact above the running best minus `band`).
/// `hell` is the beam's pick; `band` 0 is exactly the shipped search.
fn beam_values<'w>(sim: &mut Sim, seat: Seat, key: B256, w: Leaf<'w>, depth: u32, root: Root, reach: Reach) -> RootValues<'w> {
    let band = reach.band;
    let mut k: Killers = [[None; 2]; MAX_DEPTH as usize + 1];
    let my = &root.my;
    // A risk node's children are the guidance node's children of the same root row and reply
    // (depth 3: both sit two plies below the root), so the guidance pass keeps them.
    let kept = (w.risk() > 0.0 && depth == MAX_DEPTH).then(RefCell::<Kept>::default);
    // The reply that refuted a row is tried first against the next (as interior nodes do), so the
    // argmax-invariant row prune fires sooner. Values are unchanged.
    let mut opp = root.opp.clone();
    // A row at or below the K-th best completed row can never enter the beam (the stable sort
    // keeps the earlier of equal rows), so its guidance value only needs to be a bound.
    let mut top_vals: Vec<f64> = Vec::with_capacity(BEAM_K + 1);
    let mut guide = Vec::with_capacity(my.len());
    // The rows in the beam so far (by value, the earlier of equal rows first): only their kept
    // forks can be revisited by the beam's deepened rows, so a row leaving it releases its forks.
    let mut beam: Vec<(f64, usize)> = Vec::with_capacity(BEAM_K + 1);
    for (i, a) in my.iter().enumerate() {
        // With `of_best`, the bound rises to just under the running best minus `band` (a row at the
        // final best minus `band` stays exact) where that is below the K-th best.
        let bound = match top_vals.get(BEAM_K - 1) {
            None => f64::NEG_INFINITY,
            Some(&kth) if reach.of_best => kth.min((top_vals[0] - band).next_down()),
            Some(&kth) => kth - band,
        };
        let v = guide_row(sim, seat, key, w, depth, *a, &mut opp, root.blind_for(i), bound, &mut k, kept.as_ref());
        if v > bound {
            top_vals.push(v);
            top_vals.sort_by(|a, b| b.total_cmp(a));
            top_vals.truncate(BEAM_K);
        }
        if let Some(kept) = &kept {
            beam.push((v, i));
            beam.sort_by(|a, b| b.0.total_cmp(&a.0));
            if beam.len() > BEAM_K {
                let (_, out) = beam.pop().expect("beam over capacity");
                kept.borrow_mut().release_row(sim, my[out]);
            }
        }
        guide.push(v);
    }
    let guided = beam_order(my, guide.iter().copied().enumerate().collect());
    let mut deep = vec![None; my.len()];
    let (mut hell, mut best_val) = (guided[0].0, f64::NEG_INFINITY);
    for &(i, _) in &guided {
        let floor = best_val - band;
        let v = deep_row(sim, seat, key, w, depth, my[i], &mut opp, root.blind_for(i), floor, &mut k, kept.as_ref());
        deep[i] = Some((v, floor));
        if v > best_val {
            best_val = v;
            hell = i;
        }
    }
    let rows = my.iter().map(|m| m.unwrap_or(REST_MV)).collect();
    let Root { blind, blind_rows, reveal, .. } = root;
    RootValues {
        seat, key, w, depth, opp, blind, blind_rows, k, rows, guide, deep, hell, extra: 0, kept, reveal,
        verdicts: Default::default(), budget: ForkBudget::default(),
    }
}

/// [`decide_with`], except that on a free beam decision `policy` picks the row from the root
/// values (returning its index into `rows`). Every other position plays the shipped search.
#[allow(clippy::too_many_arguments)]
pub fn decide_styled(
    sim: &mut Sim, seat: Seat, view: &BattleView, pm: Mv, w: &Weights, depth: u32, peek: bool, rng: &mut JsRng,
    opts: &SearchOpts, band: f64, policy: &mut dyn FnMut(&mut Sim, &mut RootValues) -> usize,
) -> Mv {
    let reach = Reach { band, of_best: false };
    decide_styled_leaf(sim, seat, view, pm, Leaf::Linear(w), depth, peek, rng, opts, reach, policy)
}

/// [`decide_styled`] over any leaf evaluator, reading the root as far as `reach`.
#[allow(clippy::too_many_arguments)]
pub fn decide_styled_leaf(
    sim: &mut Sim, seat: Seat, view: &BattleView, pm: Mv, w: Leaf, depth: u32, peek: bool, rng: &mut JsRng,
    opts: &SearchOpts, reach: Reach, policy: &mut dyn FnMut(&mut Sim, &mut RootValues) -> usize,
) -> Mv {
    let saved_fc = sim.fork_counter();
    let root_from = sim.forks();
    let run = sim.contained(|sim| match root_values(sim, seat, view, pm, w, depth, peek, opts, reach) {
        Some(mut rv) => {
            // The budget: what the decision spent before its root counts against it.
            let before = sim.decision_forks().map(|d| d - (sim.forks() - root_from));
            rv.budget.limit = before.map(|b| sim.forks() + EXTRA_FORKS.saturating_sub(b));
            let i = policy(sim, &mut rv);
            let i = if rv.budget.exhausted { rv.fallback() } else { i };
            rv.release(sim);
            sim.set_fork_counter(saved_fc);
            Some(rv.rows[i])
        }
        None => None,
    });
    match run {
        Some(Some(mv)) => mv,
        Some(None) => decide_leaf(sim, seat, view, pm, w, depth, peek, rng, opts),
        None => fallback(sim, seat, view, rng),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::game::{play, OnExecute, Turn};

    /// Each acting side's position before every turn of a few shipped-search games: the live
    /// battle, the seat, and the opposing move it would see revealed.
    fn positions(games: usize, mut f: impl FnMut(&mut Sim, Seat, Mv)) {
        let book = crate::testutil::book();
        let ship = crate::config::Pilot::named("search-shipped");
        let matches = crate::testutil::basket(crate::bot::BattleMode::Singles, games, &[[ship; 2]], false);
        for spec in &matches {
            play(spec, book, &mut OnExecute(|sim: &mut Sim, turn: &Turn| {
                let moves = [turn.mv(0), turn.mv(1)];
                for side in 0..2usize {
                    if let (Some(_), Some(pm)) = (moves[side], moves[1 - side]) {
                        f(sim, Seat { cpu: side as u8 }, pm);
                    }
                }
            }));
        }
    }

    /// The risk node as first written: every row's every reply valued with a full window.
    fn risk_reference(sim: &mut Sim, seat: Seat, key: B256, n: &Node, depth: u32, k: &mut Killers) -> f64 {
        let view = capture_view(sim, seat, key);
        if let Some(v) = decided(sim, seat, key, &view, depth) {
            return v;
        }
        let (my, opp) = action_lists(sim, seat, key, view.switch_flag, n.cap(depth), false);
        let below = Node { risk: 0.0, ..*n };
        let mut best = f64::NEG_INFINITY;
        for a in &my {
            let (mut worst, mut sum) = (f64::INFINITY, 0.0f64);
            for o in &opp {
                let child = step(sim, seat, key, *a, *o);
                let v = value(sim, seat, child, &below, depth - 1, f64::NEG_INFINITY, f64::INFINITY, k);
                sim.dispose_fork(child);
                worst = worst.min(v);
                sum += v;
            }
            let v = (1.0 - n.risk) * worst + n.risk * sum / opp.len() as f64;
            if v > best {
                best = v;
            }
        }
        best
    }

    /// The bounded risk node is fail-soft exact: bit-for-bit the unpruned node's value above
    /// `alpha`, a value at or below `alpha` otherwise, at every node a deepened row searches.
    #[test]
    fn risk_node_is_the_unpruned_node() {
        let spec = crate::values::EXPLORER;
        let n = Node { w: Leaf::Value(&spec), int_cap: INT_CAP, int_cap_deep: INT_CAP_DEEP, risk: spec.risk, keep: Keep::Off };
        let mut checked = 0;
        positions(4, |sim, seat, pm| {
            let view = capture_view(sim, seat, sim.battle_key);
            if view.switch_flag != 2 {
                return;
            }
            let (my, _) = action_lists(sim, seat, view.bk, 2, 0, false);
            for a in my {
                let child = step(sim, seat, view.bk, a, Some(pm));
                let mut k: Killers = [[None; 2]; MAX_DEPTH as usize + 1];
                let want = risk_reference(sim, seat, child, &n, 2, &mut k);
                for alpha in [f64::NEG_INFINITY, want - 10.0, want, want + 10.0] {
                    let got = value(sim, seat, child, &n, 2, alpha, f64::INFINITY, &mut k);
                    if want > alpha {
                        assert_eq!(got.to_bits(), want.to_bits(), "alpha {alpha}");
                    } else {
                        assert!(got <= alpha, "{got} above alpha {alpha} (exact {want})");
                    }
                }
                sim.dispose_fork(child);
                checked += 1;
            }
        });
        assert!(checked > 100, "too few nodes checked: {checked}");
    }

    /// A lean candidate list is the full enumeration's, at every cap.
    #[test]
    fn lean_candidates_are_the_candidates() {
        let mut checked = 0;
        positions(4, |sim, seat, _| {
            let key = sim.battle_key;
            for s in [seat, Seat { cpu: 1 - seat.cpu }] {
                for cap in 0..=MAX_ACTIONS {
                    assert_eq!(candidates(sim, s, key, cap, true), candidates(sim, s, key, cap, false), "cap {cap}");
                }
            }
            checked += 1;
        });
        assert!(checked > 50, "too few positions checked: {checked}");
    }

    /// The deepened rows of a value system with a risk node value the same with the guidance
    /// pass's kept forks as with their own.
    #[test]
    fn kept_forks_value_as_fresh_forks() {
        let spec = crate::values::EXPLORER;
        let w = Leaf::Value(&spec);
        let mut checked = 0;
        positions(4, |sim, seat, pm| {
            let view = capture_view(sim, seat, sim.battle_key);
            let reach = Reach { band: 10.0, of_best: true };
            let Some(mut rv) = root_values(sim, seat, &view, pm, w, MUNCH_SINGLES_DEPTH, true, &SearchOpts::default(), reach) else {
                return;
            };
            assert!(rv.kept.is_some());
            for i in 0..rv.rows.len() {
                let Some((v, floor)) = rv.deep[i] else { continue };
                let blind = rv.blind.as_ref().filter(|_| rv.blind_rows[i]);
                let mut k: Killers = [[None; 2]; MAX_DEPTH as usize + 1];
                let fresh = deep_row(sim, seat, view.bk, w, MUNCH_SINGLES_DEPTH, Some(rv.rows[i]), &mut rv.opp.clone(), blind, floor, &mut k, None);
                if fresh > floor {
                    assert_eq!(v.to_bits(), fresh.to_bits());
                } else {
                    assert!(v <= floor);
                }
                checked += 1;
            }
            rv.release(sim);
        });
        assert!(checked > 100, "too few rows checked: {checked}");
    }

    /// A persona that asks for every row deepened and dead-checked is refused past the budget: its
    /// own work stops within one deepen or check of [`EXTRA_FORKS`] and the decision plays
    /// [`Band::fallback`]; a decision within the budget keeps its own pick.
    #[test]
    fn the_fork_budget_caps_a_personas_own_work() {
        let (mut refused, mut kept, mut worst) = (0, 0, 0);
        positions(3, |sim, seat, pm| {
            let view = capture_view(sim, seat, sim.battle_key);
            let fc = sim.fork_counter();
            let outer = sim.begin_decision();
            let (mut spent, mut fell_back, mut wanted) = (0, false, None);
            let got = decide_styled(sim, seat, &view, pm, &crate::evaluator::HELL_WEIGHTS, MUNCH_SINGLES_DEPTH, false, &mut JsRng::new(1), &SearchOpts::default(), 40.0, &mut |sim, rv| {
                let from = sim.forks();
                for i in (0..rv.rows.len()).rev() {
                    rv.deepen(sim, i, f64::NEG_INFINITY);
                    rv.dead(sim, i);
                }
                spent = sim.forks() - from;
                fell_back = rv.budget.exhausted;
                wanted = Some((rv.rows[0], rv.rows[rv.fallback()]));
                0
            });
            sim.end_decision(outer);
            sim.set_fork_counter(fc);
            let Some((first, fallback)) = wanted else { return };
            worst = worst.max(spent);
            if fell_back {
                assert_eq!(got, fallback, "an exhausted decision plays the fallback");
                refused += 1;
            } else {
                assert_eq!(got, first, "a decision within the budget keeps its pick");
                kept += 1;
            }
        });
        assert!(worst < EXTRA_FORKS + 400, "the persona's work spent {worst} forks");
        assert!(refused > 0 && kept > 0, "refused {refused}, kept {kept}");
    }

    /// `decide_styled`'s root values name the shipped pick as `hell` at any band, so a persona that
    /// keeps `hell` plays exactly the shipped search.
    #[test]
    fn root_values_name_the_shipped_pick() {
        let book = crate::testutil::book();
        let ship = crate::config::Pilot::named("search-shipped");
        let matches = crate::testutil::basket(crate::bot::BattleMode::Singles, 6, &[[ship; 2]], false);
        let w = crate::evaluator::HELL_WEIGHTS;
        let mut checked = 0;
        for spec in &matches {
            play(spec, book, &mut OnExecute(|sim: &mut Sim, turn: &Turn| {
                let (bk, moves) = (sim.battle_key, [turn.mv(0), turn.mv(1)]);
                for side in 0..2usize {
                    let (Some(_), Some(pm)) = (moves[side], moves[1 - side]) else { continue };
                    let seat = Seat { cpu: side as u8 };
                    let view = capture_view(sim, seat, bk);
                    let mut rng = JsRng::new(1);
                    let want = decide_with(sim, seat, &view, pm, &w, MUNCH_SINGLES_DEPTH, true, &mut rng, &SearchOpts::default());
                    for band in [0.0, 40.0, 200.0] {
                        let got = decide_styled(sim, seat, &view, pm, &w, MUNCH_SINGLES_DEPTH, true, &mut rng, &SearchOpts::default(), band, &mut |_, rv| rv.hell);
                        assert_eq!(got, want, "seed {} band {band}", spec.seed);
                    }
                    checked += 1;
                }
            }));
        }
        assert!(checked > 100, "too few decisions checked: {checked}");
    }
}
