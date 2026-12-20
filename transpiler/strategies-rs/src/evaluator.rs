//! Static position evaluation.
//! The score is a linear function `φ(state)·w`: [`features_ext`] reads the raw
//! feature vector, [`dot`] weights it. [`DEFAULT_WEIGHTS`] reproduces the
//! original hardcoded weights, so the default path is byte-identical.
//! Float ops mirror the TS source order exactly: f64 products summed
//! left-to-right, no reassociation, no FMA.

use chomp_rt::U256;

use chomp_engine::Enums::MoveClass;

use crate::shared::{estimate_damage_meta, offensive_matchup_score, popcount8};
use crate::sim::Sim;
use crate::view::{decode_meta, BattleView, MonSnap, Seat, VCPU, VOPP};

/// Feature-vector lanes (indices into [`features_ext`] / [`Weights`]). Every built-in
/// singles pilot that scores positions uses this linear evaluator: greedy,
/// the heuristic's eval veto and the search tiers (the shipped Hell with
/// [`HELL_WEIGHTS`]).
pub const F_HP: usize = 0;
pub const F_KO: usize = 1;
pub const F_MATCHUP: usize = 2;
pub const F_STAMINA: usize = 3;
pub const F_STAT_DELTA: usize = 4;
pub const F_SKIP: usize = 5;
/// Stamina held by live BENCHED mons, cpu minus opp — benched mons never regenerate.
pub const F_BENCH_STAM: usize = 6;
/// Active turn order at equal priority (the Engine's): +1 the CPU acts first, -1 second, 0 tie.
pub const F_SPEED: usize = 7;
/// One-turn KO threat between the actives, cpu minus opp (affordable best hit >= current HP).
pub const F_THREAT: usize = 8;
/// Damage race between the actives: turns the opp needs to KO the cpu active minus the
/// turns the cpu needs, each clipped to [1, 6].
pub const F_RACE: usize = 9;
/// Saturating stat boosts: Σ over the five stats of clamp(ln(boosted / base), ±ln 4), cpu
/// minus opp — each multiplicative step is worth the same and stacking beyond 4x is worth
/// nothing more (the linear lane grows without bound under compounding boosts).
pub const F_STAT_SAT: usize = 10;
/// Active stamina clamped to [0, 5] (stamina can be farmed past the base 5), cpu minus opp.
pub const F_STAM_SAT: usize = 11;
pub const N_FEATURES: usize = 12;

/// A weight per feature lane.
pub type Weights = [f64; N_FEATURES];

/// The original baseline weights (greedy, and the heuristic's eval veto): the first six lanes.
pub const DEFAULT_WEIGHTS: Weights = [
    1.0,   // F_HP
    150.0, // F_KO
    0.5,   // F_MATCHUP
    2.0,   // F_STAMINA
    40.0,  // F_STAT_DELTA
    30.0,  // F_SKIP
    0.0,   // F_BENCH_STAM
    0.0,   // F_SPEED
    0.0,   // F_THREAT
    0.0,   // F_RACE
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
    10.5, // F_BENCH_STAM
    21.7, // F_SPEED
    14.8, // F_THREAT
    8.2,  // F_RACE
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

/// The six original feature lanes (their computation order is unchanged), skipping the stamina and stat-delta reads when their lanes are unweighted (the
/// Hell weights zero both; `stat_sat_score` reads the same deltas again).
fn features_gated(view: &BattleView, stamina_lane: bool, stat_delta_lane: bool) -> [f64; N_FEATURES] {
    // 1. HP swing: Σ cpu hp% − Σ opp hp% over all roster slots.
    let mut cpu_hp_pct = 0.0f64;
    for m in view.p1.iter() {
        cpu_hp_pct += hp_percent(m);
    }
    let mut opp_hp_pct = 0.0f64;
    for m in view.p0.iter() {
        opp_hp_pct += hp_percent(m);
    }
    let hp = cpu_hp_pct - opp_hp_pct;

    // 2. KO differential.
    let ko = (popcount8(view.opp_ko) - popcount8(view.cpu_ko)) as f64;

    // 3-6. Active-mon terms, from the view's snapshots.
    let mut matchup = 0.0f64;
    let mut stamina = 0.0f64;
    let mut stat_delta = 0.0f64;
    let mut skip = 0.0f64;
    if view.cpu_active < view.p1.len() && view.opp_active < view.p0.len() {
        let (cpu, opp) = (&view.p1[view.cpu_active], &view.p0[view.opp_active]);
        let ((c1, c2), (o1, o2)) = (cpu.types, opp.types);
        matchup = (offensive_matchup_score(c1, c2, o1, o2)
            - offensive_matchup_score(o1, o2, c1, c2)) as f64;
        if stamina_lane {
            stamina = (cpu.stamina() - opp.stamina()) as f64;
        }
        if stat_delta_lane {
            stat_delta = cpu.stat_delta_score() - opp.stat_delta_score();
        }
        skip = ((opp.skip as i64) - (cpu.skip as i64)) as f64;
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

/// The base feature lanes plus the weight-gated extension lanes: each extra engine read
/// runs only when its weight is nonzero, so the default path costs what it
/// always did.
pub fn features_ext(sim: &mut Sim, seat: Seat, view: &BattleView, w: &Weights) -> [f64; N_FEATURES] {
    let mut f = features_gated(view, w[F_STAMINA] != 0.0, w[F_STAT_DELTA] != 0.0);
    if view.cpu_active < view.p1.len() && view.opp_active < view.p0.len() {
        let bk = view.bk;
        let (cpu, opp) = (&view.p1[view.cpu_active], &view.p0[view.opp_active]);
        if w[F_STAT_SAT] != 0.0 {
            f[F_STAT_SAT] = cpu.stat_sat_score() - opp.stat_sat_score();
        }
        if w[F_STAM_SAT] != 0.0 {
            f[F_STAM_SAT] = (cpu.stamina().clamp(0, 5) - opp.stamina().clamp(0, 5)) as f64;
        }
        if w[F_SPEED] != 0.0 {
            f[F_SPEED] = match crate::turn_order::first_at_equal_priority(sim, seat, bk) {
                crate::turn_order::First::Cpu => 1.0,
                crate::turn_order::First::Opp => -1.0,
                crate::turn_order::First::Tie => 0.0,
            };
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
    if w[F_BENCH_STAM] != 0.0 {
        let bench = |mons: &[MonSnap], active: usize| -> f64 {
            mons.iter().enumerate().filter(|&(i, m)| !m.ko && i != active).fold(0.0, |acc, (_, m)| acc + m.stamina().clamp(0, 5) as f64)
        };
        f[F_BENCH_STAM] = bench(&view.p1, view.cpu_active) - bench(&view.p0, view.opp_active);
    }
    f
}

/// Best deterministic damage `vp`'s active can deal the other active this turn with a move
/// it can afford (physical/special only).
fn best_affordable_damage(sim: &mut Sim, seat: Seat, view: &BattleView, vp: u8) -> i64 {
    let bk = view.bk;
    let (atk, def) = if vp == VCPU { (view.cpu_active, view.opp_active) } else { (view.opp_active, view.cpu_active) };
    let (side, d) = if vp == VCPU { (&view.p1, &view.p0[def]) } else { (&view.p0, &view.p1[def]) };
    let a = &side[atk];
    let stamina = a.stamina();
    let mut ctx = a.damage_ctx(d);
    let mut best = 0i64;
    for &slot in &side.active_moves {
        if slot == U256::ZERO {
            break;
        }
        let meta = decode_meta(sim, seat, bk, vp, atk, slot);
        if meta.stamina as i64 > stamina {
            continue;
        }
        if meta.moveClass != MoveClass::Physical && meta.moveClass != MoveClass::Special {
            continue;
        }
        let d = if crate::sloddite::is_foul(slot) {
            crate::sloddite::foul_damage(sim, seat, bk, &mut ctx, vp, atk)
        } else {
            estimate_damage_meta(&mut ctx, &meta)
        };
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
    dot(&features_ext(sim, seat, view, w), w) + crate::sloddite::kit_value(sim, seat, view)
}

// ── Value systems: the linear evaluator plus extra proxies for winning ───────────────────────
//
// A value persona (`values.rs`) runs the shipped search with its own leaf evaluator: the twelve
// lanes above under its own weights, plus one extra lane. Nothing here runs for the shipped bots,
// which score through [`score_state`] alone.

/// A value system: the base lanes' weights, the weight of Σ 100·√(hp/max) over the roster (cpu
/// minus opp: concave, so a hit on a hurt mon is worth more than the same hit on a healthy one),
/// and the risk attitude of the search's interior opponent nodes (0 = maximin, the shipped search;
/// λ in (0, 1] values a row as (1-λ)·worst + λ·mean over the opponent's replies).
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct ValueSpec {
    pub w: Weights,
    pub hp_sqrt: f64,
    pub risk: f64,
}

fn hp_frac(m: &MonSnap) -> f64 {
    if m.max_hp <= 0 || m.ko {
        return 0.0;
    }
    (m.hp.max(0) as f64 / m.max_hp as f64).clamp(0.0, 1.0)
}

/// A value system's position score, CPU-perspective: the base lanes under its weights plus the
/// √HP lane (read only when weighted).
pub fn score_value(sim: &mut Sim, seat: Seat, view: &BattleView, v: &ValueSpec) -> f64 {
    let base = dot(&features_ext(sim, seat, view, &v.w), &v.w);
    let sqrt = |t: &crate::view::Side| t.iter().map(|m| 100.0 * hp_frac(m).sqrt()).sum::<f64>();
    let f = if v.hp_sqrt != 0.0 { sqrt(&view.p1) - sqrt(&view.p0) } else { 0.0 };
    // `+ 0.0` keeps the sign of a zero as the former lane sum (unweighted lanes added +0.0) left it.
    base + v.hp_sqrt * f + 0.0
}

// ── Doubles value systems ────────────────────────────────────────────────────────────────────

/// A doubles value system: the shipped doubles evaluator's four lanes (roster HP %, KOs, live
/// actives' stamina, live actives' delta/base boosts) under its own weights, plus the weight of the
/// live benched mons at or above half HP, mine minus theirs (healthy switch-ins in hand).
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct DoublesSpec {
    pub hp: f64,
    pub ko: f64,
    pub stamina: f64,
    pub boost: f64,
    pub bench_ok: f64,
}

/// A doubles value system's position score, `cpu_side`-perspective. `mine` / `theirs` are the
/// sides' rosters, `slots` the absolute-slot actives.
pub fn doubles_value(v: &DoublesSpec, cpu_side: u8, mine: &crate::view::Side, theirs: &crate::view::Side, my_ko: u32, op_ko: u32, slots: &[u32; 4]) -> f64 {
    const EMPTY: u32 = 0xFF;
    let live_actives = |side: u8, team: &crate::view::Side, ko: u32| -> Vec<usize> {
        [side as usize * 2, side as usize * 2 + 1]
            .into_iter()
            .map(|abs| slots[abs])
            .filter(|&m| m != EMPTY && ko & (1 << m) == 0 && (m as usize) < team.len())
            .map(|m| m as usize)
            .collect()
    };
    let (ma, ta) = (live_actives(cpu_side, mine, my_ko), live_actives(1 - cpu_side, theirs, op_ko));
    let roster_hp = |t: &crate::view::Side| t.iter().filter(|m| m.max_hp > 0).map(|m| (m.hp.max(0) * 100) as f64 / m.max_hp as f64).sum::<f64>();
    let hp = roster_hp(mine) - roster_hp(theirs);
    let ko = (op_ko.count_ones() as i64 - my_ko.count_ones() as i64) as f64;
    let stam = |t: &crate::view::Side, a: &[usize]| a.iter().map(|&i| t[i].stamina() as f64).sum::<f64>();
    let boost = |t: &crate::view::Side, a: &[usize]| a.iter().map(|&i| t[i].stat_delta_score()).sum::<f64>();
    let mut acc = v.hp * hp + v.ko * ko + v.stamina * (stam(mine, &ma) - stam(theirs, &ta)) + v.boost * (boost(mine, &ma) - boost(theirs, &ta));
    if v.bench_ok != 0.0 {
        let ok = |t: &crate::view::Side, a: &[usize]| t.iter().enumerate().filter(|&(i, m)| !a.contains(&i) && !m.ko && hp_frac(m) >= 0.5).count() as f64;
        acc += v.bench_ok * (ok(mine, &ma) - ok(theirs, &ta));
    }
    acc
}
