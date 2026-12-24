//! The singles difficulty tiers beside the heuristic and the searches: Easy, Medium, the Planner,
//! risk-aware Greedy, and the mirror battle's copycat. All play the default evaluator.
//!
//! Easy and Medium are fair: they never read the revealed move. Medium plays to the worst case over
//! the opponent's *affordable* moves, stamina being public.

use chomp_engine::Enums::{MonStateIndexName, MoveClass};
use chomp_engine::Structs::{DamageCalcContext, MoveMeta};
use chomp_rt::B256;

use crate::evaluator::{score_state, DEFAULT_WEIGHTS};
use crate::greedy::decide_greedy;
use crate::heuristic::worst_reply;
use crate::jsrng::JsRng;
use crate::native::{anti_wall_switch, ev_scale_damages, fork_measure_move_damages, ForkCache};
use crate::shared::{
    build_damage_calc_context, compute_move_damages, defensive_matchup_score, estimate_damage_meta, find_best_damage_move,
    find_ko_move, floor_div, offensive_matchup_score, popcount8, MAX_SAFE_INTEGER, SEVERE_DAMAGE_PCT_HELL, SWITCH_THRESHOLD,
};
use crate::sim::{HypoMove, Sim};
use crate::view::{
    apply_hypothetical, apply_hypothetical_from, calculate_valid_moves, capture_view, decode_meta, mon_current_hp,
    mon_current_stamina, mon_max_hp, mon_state, mon_value, move_slot, pick_uniform, slot_is_damaging, turn_id,
    BattleView, Mv, Seat, NO_OP_INDEX, SWITCH_MOVE_INDEX, VCPU, VOPP,
};

fn hypo(m: Mv, salt: u128) -> HypoMove {
    HypoMove { move_index: m.move_index, salt, extra_data: m.extra_data }
}

fn turn_salt(sim: &mut Sim, bk: B256) -> u128 {
    turn_id(sim, bk) as u128 + 1
}

/// Metas of a mon's four lanes; an empty lane quotes nothing.
fn load_metas(sim: &mut Sim, seat: Seat, bk: B256, vp: u8, mon: usize) -> Vec<MoveMeta> {
    (0..4)
        .map(|i| match move_slot(sim, seat, bk, vp, mon, i) {
            Some(slot) => decode_meta(sim, seat, bk, vp, mon, slot),
            None => MoveMeta::default(),
        })
        .collect()
}

/// Our moves' damage to `target`: the larger of the static estimate and the simulated one,
/// accuracy-scaled.
#[allow(clippy::too_many_arguments)]
fn measured_damages(
    sim: &mut Sim, seat: Seat, fc: &mut ForkCache, view: &BattleView, target: usize, metas: &[MoveMeta], moves: &[Mv],
    reveal: Mv, salt: u128,
) -> Vec<i64> {
    let mut ctx = build_damage_calc_context(sim, seat, view.bk, VCPU, view.cpu_active, VOPP, target);
    let fixed = compute_move_damages(&mut ctx, metas, moves);
    let measured = fork_measure_move_damages(sim, seat, fc, reveal.move_index, reveal.extra_data, moves, salt);
    let max: Vec<i64> = fixed.iter().zip(&measured.damages).map(|(&a, &b)| a.max(b)).collect();
    ev_scale_damages(sim, seat, view.bk, view.cpu_active, moves, &max)
}

// ---------------------------------------------------------------------------
// Easy
// ---------------------------------------------------------------------------

/// How often Easy plays any legal action at all.
const MISTAKE_RATE: f64 = 0.2;

/// Best immediate damage with a random slip, and random switches. No threat math, no setup.
pub fn decide_easy(sim: &mut Sim, seat: Seat, view: &BattleView, rng: &mut JsRng) -> Mv {
    let bk = view.bk;
    let v = calculate_valid_moves(sim, seat, bk, rng);
    if v.moves.is_empty() {
        let i = pick_uniform(v.switches.len(), rng);
        return i.map_or(Mv::NO_OP, |i| v.switches[i]);
    }
    if rng.next() < MISTAKE_RATE {
        let all: Vec<Mv> = v.moves.iter().chain(&v.switches).chain(&v.no_op).copied().collect();
        return all[pick_uniform(all.len(), rng).unwrap()];
    }
    let metas = load_metas(sim, seat, bk, VCPU, view.cpu_active);
    let salt = turn_salt(sim, bk);
    let mut fc = ForkCache::new(DEFAULT_WEIGHTS);
    let damages = measured_damages(sim, seat, &mut fc, view, view.opp_active, &metas, &v.moves, Mv::NO_OP, salt);
    fc.dispose_all(sim);
    match find_best_damage_move(&metas, &v.moves, &damages) {
        i if i >= 0 => v.moves[i as usize],
        _ => v.moves[pick_uniform(v.moves.len(), rng).unwrap()],
    }
}

// ---------------------------------------------------------------------------
// Medium
// ---------------------------------------------------------------------------

/// The attacker's affordable moves: its metas under its current stamina.
struct Pool {
    mon: usize,
    metas: Vec<MoveMeta>,
    stamina: i64,
}

impl Pool {
    fn of(sim: &mut Sim, seat: Seat, bk: B256, vp: u8, mon: usize) -> Pool {
        Pool { mon, metas: load_metas(sim, seat, bk, vp, mon), stamina: mon_current_stamina(sim, seat, bk, vp, mon) }
    }

    fn affordable(&self) -> impl Iterator<Item = (usize, &MoveMeta)> {
        self.metas.iter().enumerate().filter(|(_, m)| i64::from(m.stamina) <= self.stamina)
    }

    /// Its most damaging affordable move, by the static estimate.
    fn best(&self, ctx: &mut DamageCalcContext) -> Option<(usize, i64)> {
        let mut best = None;
        for (i, m) in self.affordable() {
            if !matches!(m.moveClass, MoveClass::Physical | MoveClass::Special) {
                continue;
            }
            let dmg = estimate_damage_meta(ctx, m);
            if dmg > best.map_or(0, |(_, d)| d) {
                best = Some((i, dmg));
            }
        }
        best
    }

    /// The most it could do to `vp`'s `mon`.
    fn worst_to(&self, sim: &mut Sim, seat: Seat, bk: B256, vp: u8, mon: usize) -> i64 {
        let mut ctx = build_damage_calc_context(sim, seat, bk, 1 - vp, self.mon, vp, mon);
        self.best(&mut ctx).map_or(0, |(_, d)| d)
    }

    fn max_priority(&self) -> u32 {
        self.affordable().map(|(_, m)| m.priority as u32).max().unwrap_or(0)
    }

    /// The most the opponent's pool does in simulation, against us resting or switching to
    /// `switch_to`. A fixed-salt miss reads as nothing, so callers keep the static estimate as a floor.
    fn simulated_worst(&self, sim: &mut Sim, seat: Seat, fc: &mut ForkCache, bk: B256, switch_to: Option<usize>, salt: u128) -> i64 {
        let ours = hypo(switch_to.map_or(Mv::NO_OP, |i| Mv { move_index: SWITCH_MOVE_INDEX, extra_data: i as u16 }), salt);
        let base = fc.fork(sim, seat, Some(hypo(Mv::NO_OP, salt)), ours);
        let mon = switch_to.unwrap_or(fc.view(base).cpu_active);
        let hp = fc.view(base).p1[mon].hp;
        let mut worst = 0;
        for (j, _) in self.affordable() {
            if move_slot(sim, seat, bk, VOPP, self.mon, j).is_none() {
                continue;
            }
            let child = fc.fork(sim, seat, Some(hypo(Mv { move_index: j as u8, extra_data: 0 }, salt)), ours);
            worst = worst.max(hp - fc.view(child).p1[mon].hp);
        }
        worst
    }
}

/// The switch scoring highest; the first on a tie.
fn best_switch(switches: &[Mv], mut score: impl FnMut(usize) -> i64) -> Mv {
    let mut best = (switches[0], i64::MIN);
    for &sw in switches {
        let s = score(sw.extra_data as usize);
        if s > best.1 {
            best = (sw, s);
        }
    }
    best.0
}

/// The lead matching up best by types against every living opponent.
fn select_lead_fair(view: &BattleView, switches: &[Mv]) -> Mv {
    best_switch(switches, |mon| {
        let (c1, c2) = view.p1[mon].types;
        view.p0.iter().filter(|o| !o.ko).map(|o| {
            let (o1, o2) = o.types;
            offensive_matchup_score(c1, c2, o1, o2) - defensive_matchup_score(o1, o2, c1, c2)
        }).sum()
    })
}

/// The switch taking the least from the opponent's affordable moves. Static, since on a forced
/// switch the opponent's move doesn't run.
fn safest_switch(sim: &mut Sim, seat: Seat, bk: B256, pool: &Pool, switches: &[Mv]) -> Mv {
    best_switch(switches, |mon| -pool.worst_to(sim, seat, bk, VCPU, mon))
}

/// The switch worth making against `incoming` damage to the active mon: one that survives a lethal
/// hit, or takes at least [`SWITCH_THRESHOLD`] less of its HP.
#[allow(clippy::too_many_arguments)]
fn defensive_switch(
    sim: &mut Sim, seat: Seat, fc: &mut ForkCache, view: &BattleView, pool: &Pool, incoming: i64, switches: &[Mv], salt: u128,
) -> Option<Mv> {
    let bk = view.bk;
    let pct = |dmg: i64, max: i64, none: i64| if max > 0 { floor_div(dmg * 100, max) } else { none };
    let max_hp = mon_max_hp(sim, seat, bk, VCPU, view.cpu_active);
    let taken = pct(incoming, max_hp, 0);
    let lethal = incoming >= mon_current_hp(sim, seat, bk, VCPU, view.cpu_active);
    if taken < SEVERE_DAMAGE_PCT_HELL && !lethal {
        return None;
    }
    let mut best: Option<(Mv, i64, bool)> = None;
    for &sw in switches {
        let mon = sw.extra_data as usize;
        let worst = pool.worst_to(sim, seat, bk, VCPU, mon).max(pool.simulated_worst(sim, seat, fc, bk, Some(mon), salt));
        let max_hp = mon_max_hp(sim, seat, bk, VCPU, mon);
        let share = pct(worst, max_hp, MAX_SAFE_INTEGER);
        if share < best.map_or(MAX_SAFE_INTEGER, |(_, s, _)| s) {
            best = Some((sw, share, worst < mon_current_hp(sim, seat, bk, VCPU, mon)));
        }
    }
    let (sw, share, survives) = best?;
    ((lethal && survives) || taken >= share + SWITCH_THRESHOLD).then_some(sw)
}

fn current_speed(sim: &mut Sim, seat: Seat, bk: B256, vp: u8, mon: usize) -> i64 {
    mon_value(sim, seat, bk, vp, mon, MonStateIndexName::Speed) + mon_state(sim, seat, bk, vp, mon, MonStateIndexName::Speed)
}

/// Whether we act before a move of `their_priority`; a speed tie counts as no.
fn acts_first(sim: &mut Sim, seat: Seat, view: &BattleView, our_priority: u32, their_priority: u32) -> bool {
    if our_priority != their_priority {
        return our_priority > their_priority;
    }
    let ours = current_speed(sim, seat, view.bk, VCPU, view.cpu_active);
    ours > current_speed(sim, seat, view.bk, VOPP, view.opp_active)
}

/// The fair best response: a KO it can land safely, else a switch out of a bad hit or a walled
/// matchup, else its best damage.
pub fn decide_medium(sim: &mut Sim, seat: Seat, view: &BattleView, rng: &mut JsRng) -> Mv {
    let mut fc = ForkCache::new(DEFAULT_WEIGHTS);
    let mv = medium(sim, seat, view, rng, &mut fc);
    fc.dispose_all(sim);
    mv
}

fn medium(sim: &mut Sim, seat: Seat, view: &BattleView, rng: &mut JsRng, fc: &mut ForkCache) -> Mv {
    let bk = view.bk;
    let v = calculate_valid_moves(sim, seat, bk, rng);
    let (moves, switches) = (&v.moves, &v.switches);
    if turn_id(sim, bk) == 0 {
        return select_lead_fair(view, switches);
    }
    let pool = Pool::of(sim, seat, bk, VOPP, view.opp_active);
    if view.switch_flag == 1 || view.p1[view.cpu_active].ko {
        return if switches.is_empty() { Mv::NO_OP } else { safest_switch(sim, seat, bk, &pool, switches) };
    }

    let metas = load_metas(sim, seat, bk, VCPU, view.cpu_active);
    let salt = turn_salt(sim, bk);
    let damages = measured_damages(sim, seat, fc, view, view.opp_active, &metas, moves, Mv::NO_OP, salt);
    let incoming = pool.worst_to(sim, seat, bk, VCPU, view.cpu_active).max(pool.simulated_worst(sim, seat, fc, bk, None, salt));

    let ko = find_ko_move(sim, seat, bk, view.opp_active, &metas, moves, &damages);
    if ko >= 0 {
        let m = moves[ko as usize];
        let hp = mon_current_hp(sim, seat, bk, VCPU, view.cpu_active);
        let threatened = hp > 0 && incoming >= hp;
        if !threatened || acts_first(sim, seat, view, metas[m.move_index as usize].priority as u32, pool.max_priority()) {
            return m;
        }
    }
    if let Some(sw) = defensive_switch(sim, seat, fc, view, &pool, incoming, switches, salt) {
        return sw;
    }
    let pivot = anti_wall_switch(sim, seat, fc, view, &metas, moves, &damages, switches, None);
    if pivot >= 0 {
        return switches[pivot as usize];
    }
    match find_best_damage_move(&metas, moves, &damages) {
        i if i >= 0 => moves[i as usize],
        _ if !switches.is_empty() => safest_switch(sim, seat, bk, &pool, switches),
        _ => Mv::NO_OP,
    }
}

// ---------------------------------------------------------------------------
// Risk: several salts per candidate, tilted by who is ahead
// ---------------------------------------------------------------------------

/// Per-turn salt streams, each one realisation of the turn's rolls.
const RISK_SALTS: [u128; 3] = [1, 1009, 2017];
/// A position this far from even is ahead or behind (about a KO).
const RISK_THRESHOLD: f64 = 120.0;
const RISK_LAMBDA: f64 = 0.5;

/// 1 ahead (take the sure thing), -1 behind (take the gamble), 0 even.
fn risk_posture(score: f64) -> f64 {
    if score.abs() < RISK_THRESHOLD { 0.0 } else { score.signum() }
}

/// The samples' mean, less (ahead) or plus (behind) a share of their spread.
fn risk_adjusted(samples: &[f64], posture: f64) -> f64 {
    let n = samples.len() as f64;
    let mean = samples.iter().sum::<f64>() / n;
    let variance = samples.iter().map(|s| (s - mean) * (s - mean)).sum::<f64>() / n;
    mean - posture * RISK_LAMBDA * variance.sqrt()
}

fn risk_salts(sim: &mut Sim, bk: B256) -> [u128; 3] {
    let turn = turn_salt(sim, bk);
    RISK_SALTS.map(|s| turn * 4099 + s)
}

/// The best of `candidates` by risk-adjusted value, `value` being one candidate's under one salt.
/// Ties break uniformly.
fn pick_by_risk(
    sim: &mut Sim, seat: Seat, view: &BattleView, candidates: &[Mv], rng: &mut JsRng, mut value: impl FnMut(&mut Sim, Mv, u128) -> f64,
) -> Mv {
    let salts = risk_salts(sim, view.bk);
    let posture = risk_posture(score_state(sim, seat, view, &DEFAULT_WEIGHTS));
    let mut best: Vec<Mv> = Vec::new();
    let mut best_value = f64::NEG_INFINITY;
    for &m in candidates {
        let v = risk_adjusted(&salts.map(|salt| value(sim, m, salt)), posture);
        if v > best_value {
            best_value = v;
            best.clear();
        }
        if v == best_value {
            best.push(m);
        }
    }
    pick_uniform(best.len(), rng).map_or(Mv::NO_OP, |i| best[i])
}

/// Every legal action, and the move it answers: the revealed one, or blind the opponent's most
/// threatening reply (None when the opponent doesn't act).
fn root(sim: &mut Sim, seat: Seat, view: &BattleView, peek: Option<Mv>, rng: &mut JsRng) -> (Vec<Mv>, Option<Mv>) {
    let v = calculate_valid_moves(sim, seat, view.bk, rng);
    let reveal = (view.switch_flag != 1).then(|| peek.unwrap_or_else(|| worst_reply(sim, seat, view, &DEFAULT_WEIGHTS)));
    (v.moves.into_iter().chain(v.switches).chain(v.no_op).collect(), reveal)
}

fn score_at(sim: &mut Sim, seat: Seat, bk: B256) -> f64 {
    let view = capture_view(sim, seat, bk);
    score_state(sim, seat, &view, &DEFAULT_WEIGHTS)
}

/// One-ply best response, risk-aware.
pub fn decide_greedy_risk(sim: &mut Sim, seat: Seat, view: &BattleView, peek: Option<Mv>, rng: &mut JsRng) -> Mv {
    let (candidates, reveal) = root(sim, seat, view, peek, rng);
    pick_by_risk(sim, seat, view, &candidates, rng, |sim, m, salt| {
        let child = apply_hypothetical(sim, seat, reveal.map(|r| hypo(r, salt)), Some(hypo(m, salt)));
        let v = score_at(sim, seat, child);
        sim.dispose_fork(child);
        v
    })
}

// ---------------------------------------------------------------------------
// Planner
// ---------------------------------------------------------------------------

/// Our replies' switches kept past the root.
const MAX_REPLY_SWITCHES: usize = 2;
/// Candidates kept once the search looks more than one turn past the root.
const DEEP_BEAM: usize = 3;

/// Answers the reveal, then plays our best reply to the opponent's predicted move for one more turn
/// (two or three once few mons are left), risk-aware at the root.
pub fn decide_planner(sim: &mut Sim, seat: Seat, view: &BattleView, peek: Option<Mv>, rng: &mut JsRng) -> Mv {
    let (mut candidates, reveal) = root(sim, seat, view, peek, rng);
    let living = view.p0.iter().chain(view.p1.iter()).filter(|m| !m.ko).count();
    let plies = match living {
        0..=2 => 3,
        3..=4 => 2,
        _ => 1,
    };
    let value = |sim: &mut Sim, m: Mv, salt: u128, plies: u32| {
        let child = apply_hypothetical(sim, seat, reveal.map(|r| hypo(r, salt)), Some(hypo(m, salt)));
        let v = lookahead(sim, seat, child, salt, plies);
        sim.dispose_fork(child);
        v
    };
    if plies > 1 && candidates.len() > DEEP_BEAM {
        let salt = risk_salts(sim, view.bk)[0];
        let mut ranked: Vec<(Mv, f64)> = candidates.iter().map(|&m| (m, value(sim, m, salt, 1))).collect();
        ranked.sort_by(|a, b| b.1.total_cmp(&a.1));
        candidates = ranked.into_iter().take(DEEP_BEAM).map(|(m, _)| m).collect();
    }
    pick_by_risk(sim, seat, view, &candidates, rng, |sim, m, salt| value(sim, m, salt, plies))
}

/// The position's worth after `plies` more turns of the predicted opponent and our best replies.
fn lookahead(sim: &mut Sim, seat: Seat, bk: B256, salt: u128, plies: u32) -> f64 {
    let view = capture_view(sim, seat, bk);
    let lost = |ko: u32, n: usize| popcount8(ko) as usize >= n;
    if plies == 0 || lost(view.cpu_ko, view.p1.len()) || lost(view.opp_ko, view.p0.len()) {
        return score_state(sim, seat, &view, &DEFAULT_WEIGHTS);
    }
    let after = |sim: &mut Sim, theirs: Option<Mv>, ours: Option<Mv>| {
        let child = apply_hypothetical_from(sim, seat, bk, theirs.map(|m| hypo(m, salt)), ours.map(|m| hypo(m, salt)));
        let v = lookahead(sim, seat, child, salt, plies - 1);
        sim.dispose_fork(child);
        v
    };
    if view.switch_flag == 0 {
        return match predicted_switch(sim, seat, &view) {
            Some(m) => after(sim, Some(m), None),
            None => score_state(sim, seat, &view, &DEFAULT_WEIGHTS),
        };
    }
    let v = calculate_valid_moves(sim, seat, bk, &mut JsRng::new(salt as u32));
    let mut switches = v.switches;
    if switches.len() > MAX_REPLY_SWITCHES {
        let pool = Pool::of(sim, seat, bk, VOPP, view.opp_active);
        switches.sort_by_cached_key(|sw| pool.worst_to(sim, seat, bk, VCPU, sw.extra_data as usize));
        switches.truncate(MAX_REPLY_SWITCHES);
    }
    let replies: Vec<Mv> = v.moves.into_iter().chain(switches).chain(v.no_op).collect();
    if replies.is_empty() {
        return score_state(sim, seat, &view, &DEFAULT_WEIGHTS);
    }
    let theirs = (view.switch_flag != 1).then(|| predicted_move(sim, seat, &view));
    replies.into_iter().map(|m| after(sim, theirs, Some(m))).fold(f64::NEG_INFINITY, f64::max)
}

/// The opponent's predicted move: its best affordable damage, else rest.
fn predicted_move(sim: &mut Sim, seat: Seat, view: &BattleView) -> Mv {
    if view.p0[view.opp_active].skip {
        return Mv::NO_OP;
    }
    let pool = Pool::of(sim, seat, view.bk, VOPP, view.opp_active);
    let mut ctx = build_damage_calc_context(sim, seat, view.bk, VOPP, view.opp_active, VCPU, view.cpu_active);
    pool.best(&mut ctx).map_or(Mv::NO_OP, |(i, _)| Mv { move_index: i as u8, extra_data: 0 })
}

/// The opponent's predicted forced switch: the mon taking the least from our affordable moves.
fn predicted_switch(sim: &mut Sim, seat: Seat, view: &BattleView) -> Option<Mv> {
    let pool = Pool::of(sim, seat, view.bk, VCPU, view.cpu_active);
    let legal: Vec<Mv> = (0..view.p0.len())
        .filter(|&i| i != view.opp_active && !view.p0[i].ko)
        .map(|i| Mv { move_index: SWITCH_MOVE_INDEX, extra_data: i as u16 })
        .filter(|m| sim.validate_move(view.bk, seat.phys(VOPP), m.move_index, m.extra_data))
        .collect();
    (!legal.is_empty()).then(|| best_switch(&legal, |mon| -pool.worst_to(sim, seat, view.bk, VOPP, mon)))
}

// ---------------------------------------------------------------------------
// Mirror
// ---------------------------------------------------------------------------

/// The mirror battle's CPU, on a copy of the player's team: repeats the revealed move, but takes a KO
/// it is sure of. Once the actives are different mons there is nothing to copy, and it plays Greedy.
pub fn decide_mirror(sim: &mut Sim, seat: Seat, view: &BattleView, peek: Option<Mv>, rng: &mut JsRng) -> Mv {
    let bk = view.bk;
    let lead = turn_id(sim, bk) == 0;
    let id = |sim: &Sim, vp: u8, mon: usize| sim.mon_id_phys(seat.phys(vp), mon);
    let matched = lead || id(sim, VCPU, view.cpu_active) == id(sim, VOPP, view.opp_active);
    let Some(theirs) = peek.filter(|_| matched) else {
        return decide_greedy(sim, seat, view, peek, rng, &DEFAULT_WEIGHTS);
    };
    let v = calculate_valid_moves(sim, seat, bk, rng);
    if !lead && !view.p1[view.cpu_active].ko && !v.moves.is_empty() {
        if let Some(ko) = sure_ko(sim, seat, view, &v.moves, theirs) {
            return ko;
        }
    }
    let untargeted = Mv { extra_data: 0, ..theirs };
    for m in [theirs, untargeted] {
        if sim.validate_move(bk, seat.phys(VCPU), m.move_index, m.extra_data) {
            return m;
        }
    }
    v.moves.first().or(v.switches.first()).copied().unwrap_or(Mv::NO_OP)
}

/// A move that KOs whatever will be in front, unless `theirs` KOs us first.
fn sure_ko(sim: &mut Sim, seat: Seat, view: &BattleView, moves: &[Mv], theirs: Mv) -> Option<Mv> {
    let bk = view.bk;
    // A skipped turn voids the reveal, a switch included.
    let theirs = if view.p0[view.opp_active].skip { Mv { move_index: NO_OP_INDEX, ..theirs } } else { theirs };
    let target = if theirs.move_index == SWITCH_MOVE_INDEX { theirs.extra_data as usize } else { view.opp_active };
    let metas = load_metas(sim, seat, bk, VCPU, view.cpu_active);
    let salt = turn_salt(sim, bk);
    let mut fc = ForkCache::new(DEFAULT_WEIGHTS);
    let damages = measured_damages(sim, seat, &mut fc, view, target, &metas, moves, theirs, salt);
    fc.dispose_all(sim);
    let ko = find_ko_move(sim, seat, bk, target, &metas, moves, &damages);
    let ko = *moves.get(usize::try_from(ko).ok()?)?;
    if theirs.move_index >= SWITCH_MOVE_INDEX {
        return Some(ko);
    }
    let Some(slot) = move_slot(sim, seat, bk, VOPP, view.opp_active, theirs.move_index as usize) else { return Some(ko) };
    if !slot_is_damaging(sim, bk, slot) {
        return Some(ko);
    }
    let meta = decode_meta(sim, seat, bk, VOPP, view.opp_active, slot);
    let mut ctx = build_damage_calc_context(sim, seat, bk, VOPP, view.opp_active, VCPU, view.cpu_active);
    let safe = estimate_damage_meta(&mut ctx, &meta) < mon_current_hp(sim, seat, bk, VCPU, view.cpu_active);
    (safe || acts_first(sim, seat, view, metas[ko.move_index as usize].priority as u32, meta.priority as u32)).then_some(ko)
}
