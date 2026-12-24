//! The singles difficulty tiers below the shipped search: Easy and Medium, on the default evaluator.
//!
//! Both are fair: they never read the revealed move. Medium plays to the worst case over
//! the opponent's *affordable* moves, stamina being public.

use chomp_engine::Enums::{MonStateIndexName, MoveClass};
use chomp_engine::Structs::{DamageCalcContext, MoveMeta};
use chomp_rt::B256;

use crate::evaluator::DEFAULT_WEIGHTS;
use crate::jsrng::JsRng;
use crate::native::{anti_wall_switch, ev_scale_damages, fork_measure_move_damages, ForkCache};
use crate::shared::{
    build_damage_calc_context, compute_move_damages, defensive_matchup_score, estimate_damage_meta, find_best_damage_move,
    find_ko_move, floor_div, offensive_matchup_score, MAX_SAFE_INTEGER, SEVERE_DAMAGE_PCT_HELL, SWITCH_THRESHOLD,
};
use crate::sim::{HypoMove, Sim};
use crate::view::{
    calculate_valid_moves, decode_meta, mon_current_hp,
    mon_current_stamina, mon_max_hp, mon_state, mon_value, move_slot, pick_uniform, turn_id,
    BattleView, Mv, Seat, SWITCH_MOVE_INDEX, VCPU, VOPP,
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
