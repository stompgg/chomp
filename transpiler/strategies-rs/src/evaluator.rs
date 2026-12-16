//! Static position evaluation.
//! The score is a linear function `φ(state)·w`: [`features`] reads the raw
//! feature vector, [`dot`] weights it. [`DEFAULT_WEIGHTS`] reproduces the
//! original hardcoded weights, so the default path is byte-identical.
//! Float ops mirror the TS source order exactly: f64 products summed
//! left-to-right, no reassociation, no FMA.

use chomp_engine::Engine;
use chomp_rt::U256;

use chomp_engine::Enums::MoveClass;

use crate::shared::{build_damage_calc_context, estimate_damage_meta, offensive_matchup_score, popcount8};
use crate::sim::Sim;
use crate::view::{
    decode_meta, mon_current_stamina, mon_skip_turn, mon_types, move_slot,
    stat_delta_score, BattleView, MonSnap, Seat, VCPU, VOPP,
};

/// Feature-vector lanes (indices into [`features`] / [`Weights`]). Every built-in
/// singles pilot that scores positions uses this linear evaluator: greedy, nopeek,
/// the heuristic/override eval veto and the search tiers (the shipped Hell with
/// [`HELL_WEIGHTS`]).
pub const F_HP: usize = 0;
pub const F_KO: usize = 1;
pub const F_MATCHUP: usize = 2;
pub const F_STAMINA: usize = 3;
pub const F_STAT_DELTA: usize = 4;
pub const F_SKIP: usize = 5;
/// Active-mon status classes, opp minus cpu (a status hurts its carrier).
pub const F_STATUS: usize = 6;
/// Stamina starvation (≤1: most moves unaffordable), opp minus cpu — the
/// Vital-Siphon-lock signal the flat stamina term is too weak to see.
pub const F_STARVED: usize = 7;
/// Stamina held by live BENCHED mons, cpu minus opp — benched mons never regenerate.
pub const F_BENCH_STAM: usize = 8;
/// Active turn order at equal priority (the Engine's): +1 the CPU acts first, -1 second, 0 tie.
pub const F_SPEED: usize = 9;
/// One-turn KO threat between the actives, cpu minus opp (affordable best hit >= current HP).
pub const F_THREAT: usize = 10;
/// Active hp% difference (on top of the roster sum, which already includes it).
pub const F_ACTIVE_HP: usize = 11;
/// Damage race between the actives: turns the opp needs to KO the cpu active minus the
/// turns the cpu needs, each clipped to [1, 6].
pub const F_RACE: usize = 12;
/// Roster hp% difference scaled by 2 / (live mons on both sides) — HP grows in value as
/// the roster thins.
pub const F_HP_END: usize = 13;
/// Live mons, normalized: (cpu - opp) / (cpu + opp).
pub const F_KO_RATIO: usize = 14;
/// Σ min(stamina, 3) over every live mon, cpu minus opp — concave stamina value.
pub const F_STAM_CONCAVE: usize = 15;
/// Saturating stat boosts: Σ over the five stats of clamp(ln(boosted / base), ±ln 4), cpu
/// minus opp — each multiplicative step is worth the same and stacking beyond 4x is worth
/// nothing more (the linear lane grows without bound under compounding boosts).
pub const F_STAT_SAT: usize = 16;
/// Active stamina clamped to [0, 5] (stamina can be farmed past the base 5), cpu minus opp.
pub const F_STAM_SAT: usize = 17;
pub const N_FEATURES: usize = 18;

/// A weight per feature lane.
pub type Weights = [f64; N_FEATURES];

/// The original hardcoded baseline weights — the byte-identical default
/// (the extension lanes are zero-weighted, and their reads are skipped).
pub const DEFAULT_WEIGHTS: Weights = [
    1.0,   // F_HP
    150.0, // F_KO
    0.5,   // F_MATCHUP
    2.0,   // F_STAMINA
    40.0,  // F_STAT_DELTA
    30.0,  // F_SKIP
    0.0,   // F_STATUS
    0.0,   // F_STARVED
    0.0,   // F_BENCH_STAM
    0.0,   // F_SPEED
    0.0,   // F_THREAT
    0.0,   // F_ACTIVE_HP
    0.0,   // F_RACE
    0.0,   // F_HP_END
    0.0,   // F_KO_RATIO
    0.0,   // F_STAM_CONCAVE
    0.0,   // F_STAT_SAT
    0.0,   // F_STAM_SAT
];


/// The singles Hell evaluator munch ships: saturating boost and stamina lanes in place of the
/// linear ones, outcome-fitted weights, and the speed / KO-threat / race / bench-stamina lanes.
pub const HELL_WEIGHTS: Weights = [
    1.0,  // F_HP
    55.0, // F_KO
    1.1,  // F_MATCHUP
    0.0,  // F_STAMINA
    0.0,  // F_STAT_DELTA
    30.0, // F_SKIP
    0.0,  // F_STATUS
    0.0,  // F_STARVED
    10.5, // F_BENCH_STAM
    21.7, // F_SPEED
    14.8, // F_THREAT
    0.0,  // F_ACTIVE_HP
    8.2,  // F_RACE
    0.0,  // F_HP_END
    0.0,  // F_KO_RATIO
    0.0,  // F_STAM_CONCAVE
    34.0, // F_STAT_SAT
    8.3,  // F_STAM_SAT
];

/// hp% (0..100) for a slot — pure-view.
fn hp_percent(mon: &MonSnap) -> f64 {
    if mon.max_hp <= 0 {
        return 0.0;
    }
    (mon.hp.max(0) * 100) as f64 / mon.max_hp as f64
}

/// Raw feature vector, CPU-perspective. The lanes are the six original
/// terms (see the `F_*` indices); their computation order is unchanged.
pub fn features(sim: &mut Sim, seat: Seat, view: &BattleView) -> [f64; N_FEATURES] {
    features_gated(sim, seat, view, true, true)
}

/// [`features`], skipping the stamina and stat-delta reads when their lanes are unweighted (the
/// Hell weights zero both; `stat_sat_score` reads the same deltas again).
fn features_gated(sim: &mut Sim, seat: Seat, view: &BattleView, stamina_lane: bool, stat_delta_lane: bool) -> [f64; N_FEATURES] {
    // 1. HP swing: Σ cpu hp% − Σ opp hp% over all roster slots.
    let mut cpu_hp_pct = 0.0f64;
    for m in &view.p1 {
        cpu_hp_pct += hp_percent(m);
    }
    let mut opp_hp_pct = 0.0f64;
    for m in &view.p0 {
        opp_hp_pct += hp_percent(m);
    }
    let hp = cpu_hp_pct - opp_hp_pct;

    // 2. KO differential.
    let ko = (popcount8(view.opp_ko) - popcount8(view.cpu_ko)) as f64;

    // 3-6. Active-mon terms.
    let mut matchup = 0.0f64;
    let mut stamina = 0.0f64;
    let mut stat_delta = 0.0f64;
    let mut skip = 0.0f64;
    if view.cpu_active < view.p1.len() && view.opp_active < view.p0.len() {
        let bk = view.bk;
        let (c1, c2) = mon_types(sim, seat, bk, VCPU, view.cpu_active);
        let (o1, o2) = mon_types(sim, seat, bk, VOPP, view.opp_active);
        matchup = (offensive_matchup_score(c1, c2, o1, o2)
            - offensive_matchup_score(o1, o2, c1, c2)) as f64;
        if stamina_lane {
            stamina = (mon_current_stamina(sim, seat, bk, VCPU, view.cpu_active)
                - mon_current_stamina(sim, seat, bk, VOPP, view.opp_active)) as f64;
        }
        if stat_delta_lane {
            stat_delta = stat_delta_score(sim, seat, bk, VCPU, view.cpu_active)
                - stat_delta_score(sim, seat, bk, VOPP, view.opp_active);
        }
        let opp_skips = mon_skip_turn(sim, seat, bk, VOPP, view.opp_active);
        let cpu_skips = mon_skip_turn(sim, seat, bk, VCPU, view.cpu_active);
        skip = ((opp_skips as i64) - (cpu_skips as i64)) as f64;
    }

    let mut f = [0.0f64; N_FEATURES];
    f[F_HP] = hp;
    f[F_KO] = ko;
    f[F_MATCHUP] = matchup;
    f[F_STAMINA] = stamina;
    f[F_STAT_DELTA] = stat_delta;
    f[F_SKIP] = skip;
    f
}

/// [`features`] plus the weight-gated extension lanes: each extra engine read
/// runs only when its weight is nonzero, so the default path costs what it
/// always did.
pub fn features_ext(sim: &mut Sim, seat: Seat, view: &BattleView, w: &Weights) -> [f64; N_FEATURES] {
    let mut f = features_gated(sim, seat, view, w[F_STAMINA] != 0.0, w[F_STAT_DELTA] != 0.0);
    if view.cpu_active < view.p1.len() && view.opp_active < view.p0.len() {
        let bk = view.bk;
        if w[F_STATUS] != 0.0 {
            let opp = Engine::getMonStatusClass(
                &mut sim.world, bk, seat.phys(VOPP), U256::from(view.opp_active as u64),
            ) != U256::ZERO;
            let cpu = Engine::getMonStatusClass(
                &mut sim.world, bk, seat.phys(VCPU), U256::from(view.cpu_active as u64),
            ) != U256::ZERO;
            f[F_STATUS] = (opp as i64 - cpu as i64) as f64;
        }
        if w[F_STARVED] != 0.0 {
            let cpu_starved = mon_current_stamina(sim, seat, bk, VCPU, view.cpu_active) <= 1;
            let opp_starved = mon_current_stamina(sim, seat, bk, VOPP, view.opp_active) <= 1;
            f[F_STARVED] = (opp_starved as i64 - cpu_starved as i64) as f64;
        }
        if w[F_STAT_SAT] != 0.0 {
            f[F_STAT_SAT] = stat_sat_score(sim, seat, bk, VCPU, view.cpu_active)
                - stat_sat_score(sim, seat, bk, VOPP, view.opp_active);
        }
        if w[F_STAM_SAT] != 0.0 {
            let c = mon_current_stamina(sim, seat, bk, VCPU, view.cpu_active).clamp(0, 5);
            let o = mon_current_stamina(sim, seat, bk, VOPP, view.opp_active).clamp(0, 5);
            f[F_STAM_SAT] = (c - o) as f64;
        }
        if w[F_SPEED] != 0.0 {
            f[F_SPEED] = match crate::turn_order::first_at_equal_priority(sim, seat, bk) {
                crate::turn_order::First::Cpu => 1.0,
                crate::turn_order::First::Opp => -1.0,
                crate::turn_order::First::Tie => 0.0,
            };
        }
        if w[F_ACTIVE_HP] != 0.0 {
            f[F_ACTIVE_HP] = hp_percent(&view.p1[view.cpu_active]) - hp_percent(&view.p0[view.opp_active]);
        }
        if w[F_THREAT] != 0.0 || w[F_RACE] != 0.0 {
            let cpu_live = !view.p1[view.cpu_active].ko && view.p1[view.cpu_active].hp > 0;
            let opp_live = !view.p0[view.opp_active].ko && view.p0[view.opp_active].hp > 0;
            if cpu_live && opp_live {
                let c_dmg = best_affordable_damage(sim, seat, view, VCPU);
                let o_dmg = best_affordable_damage(sim, seat, view, VOPP);
                let c_hp = view.p1[view.cpu_active].hp;
                let o_hp = view.p0[view.opp_active].hp;
                f[F_THREAT] = (c_dmg >= o_hp) as i64 as f64 - (o_dmg >= c_hp) as i64 as f64;
                let ttk = |hp: i64, dmg: i64| -> f64 {
                    if dmg <= 0 { 6.0 } else { (((hp + dmg - 1) / dmg) as f64).clamp(1.0, 6.0) }
                };
                f[F_RACE] = ttk(c_hp, o_dmg) - ttk(o_hp, c_dmg);
            }
        }
    }
    let live = |side: &[MonSnap]| side.iter().filter(|m| !m.ko).count() as f64;
    let (cl, ol) = (live(&view.p1), live(&view.p0));
    if w[F_HP_END] != 0.0 && cl + ol > 0.0 {
        f[F_HP_END] = f[F_HP] * 2.0 / (cl + ol);
    }
    if w[F_KO_RATIO] != 0.0 && cl + ol > 0.0 {
        f[F_KO_RATIO] = (cl - ol) / (cl + ol);
    }
    if w[F_BENCH_STAM] != 0.0 || w[F_STAM_CONCAVE] != 0.0 {
        let bk = view.bk;
        let mut side_sum = |vp: u8, mons: &[MonSnap], active: usize| -> (f64, f64) {
            let (mut bench, mut concave) = (0.0f64, 0.0f64);
            for (i, m) in mons.iter().enumerate() {
                if m.ko {
                    continue;
                }
                let st = mon_current_stamina(sim, seat, bk, vp, i).clamp(0, 5);
                concave += st.min(3) as f64;
                if i != active {
                    bench += st as f64;
                }
            }
            (bench, concave)
        };
        let (cb, cc) = side_sum(VCPU, &view.p1, view.cpu_active);
        let (ob, oc) = side_sum(VOPP, &view.p0, view.opp_active);
        f[F_BENCH_STAM] = cb - ob;
        f[F_STAM_CONCAVE] = cc - oc;
    }
    f
}

/// Σ clamp(ln(1 + delta/base), ±ln 4) over the five combat stats of one mon.
pub fn stat_sat_score(sim: &mut Sim, seat: Seat, bk: chomp_rt::B256, vp: u8, mon: usize) -> f64 {
    use chomp_engine::Enums::MonStateIndexName as I;
    let stats = crate::view::mon_stats(sim, seat, bk, vp, mon);
    let cap = 4.0f64.ln();
    let mut score = 0.0f64;
    for (base, idx) in [
        (stats.attack, I::Attack),
        (stats.defense, I::Defense),
        (stats.specialAttack, I::SpecialAttack),
        (stats.specialDefense, I::SpecialDefense),
        (stats.speed, I::Speed),
    ] {
        if base == 0 {
            continue;
        }
        let ratio = 1.0 + crate::view::mon_state(sim, seat, bk, vp, mon, idx) as f64 / base as f64;
        score += ratio.max(1e-3).ln().clamp(-cap, cap);
    }
    score
}

/// Best deterministic damage `vp`'s active can deal the other active this turn with a move
/// it can afford (physical/special only).
fn best_affordable_damage(sim: &mut Sim, seat: Seat, view: &BattleView, vp: u8) -> i64 {
    let bk = view.bk;
    let (atk, def, def_vp) =
        if vp == VCPU { (view.cpu_active, view.opp_active, VOPP) } else { (view.opp_active, view.cpu_active, VCPU) };
    let stamina = mon_current_stamina(sim, seat, bk, vp, atk);
    let mut ctx = build_damage_calc_context(sim, seat, bk, vp, atk, def_vp, def);
    let mut best = 0i64;
    for mi in 0..4usize {
        let Some(slot) = move_slot(sim, seat, bk, vp, atk, mi) else { break };
        let meta = decode_meta(sim, seat, bk, vp, atk, slot);
        if meta.stamina as i64 > stamina {
            continue;
        }
        if meta.moveClass != MoveClass::Physical && meta.moveClass != MoveClass::Special {
            continue;
        }
        let d = estimate_damage_meta(&mut ctx, &meta);
        if d > best {
            best = d;
        }
    }
    best
}

/// φ·w, summed left-to-right (accumulator seeded with the first term, not
/// 0.0) so the default weights reproduce the original expression bit-for-bit.
pub fn dot(f: &[f64; N_FEATURES], w: &Weights) -> f64 {
    let mut acc = w[0] * f[0];
    let mut i = 1;
    while i < N_FEATURES {
        acc += w[i] * f[i];
        i += 1;
    }
    acc
}

/// Weighted position score, CPU-perspective (higher = better).
pub fn score_state(sim: &mut Sim, seat: Seat, view: &BattleView, w: &Weights) -> f64 {
    dot(&features_ext(sim, seat, view, w), w)
}
