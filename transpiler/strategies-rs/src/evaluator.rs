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
    let mut ctx = a.damage_ctx(atk, d, def);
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

// ── Value systems: the linear evaluator plus extra proxies for winning ───────────────────────
//
// A value persona (`values.rs`) runs the shipped search with its own leaf evaluator: the twelve
// lanes above under its own weights, plus the lanes below. Nothing here runs for the shipped
// bots, which score through [`score_state`] alone.

/// Σ 100·√(hp/max) over the roster, cpu minus opp: concave, so a hit on a hurt mon is worth more
/// than the same hit on a healthy one (finish what is started; keep hurt mons out of reach).
pub const X_HP_SQRT: usize = 0;
/// Σ 100·(hp/max)² over the roster, cpu minus opp: convex, so chipping a healthy mon is worth
/// more than finishing a hurt one (spread damage; keep own mons topped up).
pub const X_HP_SQ: usize = 1;
/// Active HP %, cpu minus opp.
pub const X_ACTIVE_HP: usize = 2;
/// Live benched mons at or above half HP, cpu minus opp (healthy switch-ins in hand).
pub const X_BENCH_OK: usize = 3;
/// Afflicted mons (burn, frostbite, sleep, panic, zap) over the roster, opp minus cpu.
pub const X_STATUS: usize = 4;
/// The active afflicted, opp minus cpu.
pub const X_STATUS_ACTIVE: usize = 5;
/// Own active's saturating boost (`stat_sat_score`) alone.
pub const X_OWN_BOOST: usize = 6;
/// Opposing active's saturating boost, negated (debuffs on it count, its set-ups cost).
pub const X_OPP_BOOST: usize = 7;
/// Live benched mons whose type matchup against the opposing active is positive, cpu minus opp
/// (against the cpu active).
pub const X_SWITCH_OPTS: usize = 8;
/// Live mons' stamina clamped to [0, 5], whole roster, opp's negated alone (stamina denial).
pub const X_OPP_STAM: usize = 9;
/// Own live mons under a third of their HP (0 / 1 / 2+, `texture::Texture::hurt`).
pub const X_HURT_OWN: usize = 10;
/// Opposing live mons under a third of their HP (0 / 1 / 2+).
pub const X_HURT_OPP: usize = 11;
/// Any battlefield effect up.
pub const X_FIELD: usize = 12;
/// The board's rarity under the field (`texture::rarity`), one lane per view: tempo, health,
/// status, effects (nats).
pub const X_NOV: usize = 13;
pub const N_X: usize = 13 + crate::texture::N_VIEWS;

/// A value system: the base lanes' weights, the extra lanes' weights, and the risk attitude of
/// the search's interior opponent nodes (0 = maximin, the shipped search; λ in (0, 1] values a
/// row as (1-λ)·worst + λ·mean over the opponent's replies).
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct ValueSpec {
    pub w: Weights,
    pub x: [f64; N_X],
    pub risk: f64,
}

fn hp_frac(m: &MonSnap) -> f64 {
    if m.max_hp <= 0 || m.ko {
        return 0.0;
    }
    (m.hp.max(0) as f64 / m.max_hp as f64).clamp(0.0, 1.0)
}

/// The extra lanes, each read only when its weight is nonzero.
pub fn features_x(sim: &mut Sim, seat: Seat, view: &BattleView, x: &[f64; N_X]) -> [f64; N_X] {
    let mut f = [0.0f64; N_X];
    let sides = [(&view.p1, view.cpu_active, view.cpu_ko), (&view.p0, view.opp_active, view.opp_ko)];
    let sum = |g: &dyn Fn(&MonSnap) -> f64| -> f64 {
        let s = |m: &[MonSnap]| m.iter().map(g).sum::<f64>();
        s(sides[0].0) - s(sides[1].0)
    };
    if x[X_HP_SQRT] != 0.0 {
        f[X_HP_SQRT] = sum(&|m| 100.0 * hp_frac(m).sqrt());
    }
    if x[X_HP_SQ] != 0.0 {
        f[X_HP_SQ] = sum(&|m| 100.0 * hp_frac(m) * hp_frac(m));
    }
    let actives = view.cpu_active < view.p1.len() && view.opp_active < view.p0.len();
    if x[X_ACTIVE_HP] != 0.0 && actives {
        f[X_ACTIVE_HP] = 100.0 * (hp_frac(&view.p1[view.cpu_active]) - hp_frac(&view.p0[view.opp_active]));
    }
    if x[X_BENCH_OK] != 0.0 {
        let ok = |(m, a, _): (&crate::view::Side, usize, u32)| {
            m.iter().enumerate().filter(|&(i, s)| i != a && !s.ko && hp_frac(s) >= 0.5).count() as f64
        };
        f[X_BENCH_OK] = ok(sides[0]) - ok(sides[1]);
    }
    if x[X_STATUS] != 0.0 || x[X_STATUS_ACTIVE] != 0.0 {
        let sk = sim.storage_key(view.bk);
        let lanes = U256::from(sim.world.Engine.battleConfig.read(&sk, |c| c.monStatusLanes));
        let class = |vp: u8, mon: usize| -> u8 {
            let shift = chomp_engine::Engine::_statusLaneShift(seat.phys(vp), U256::from(mon as u64));
            ((lanes >> shift.to::<usize>()) & U256::from(15u64)).to::<u8>()
        };
        let afflicted = |vp: u8, side: &crate::view::Side| -> f64 {
            (0..side.len()).filter(|&i| !side[i].ko && crate::view::is_statused(class(vp, i))).count() as f64
        };
        f[X_STATUS] = afflicted(VOPP, &view.p0) - afflicted(VCPU, &view.p1);
        if actives {
            let a = |vp: u8, i: usize| crate::view::is_statused(class(vp, i)) as i64 as f64;
            f[X_STATUS_ACTIVE] = a(VOPP, view.opp_active) - a(VCPU, view.cpu_active);
        }
    }
    if actives {
        let (cpu, opp) = (&view.p1[view.cpu_active], &view.p0[view.opp_active]);
        if x[X_OWN_BOOST] != 0.0 {
            f[X_OWN_BOOST] = cpu.stat_sat_score();
        }
        if x[X_OPP_BOOST] != 0.0 {
            f[X_OPP_BOOST] = -opp.stat_sat_score();
        }
        if x[X_SWITCH_OPTS] != 0.0 {
            let opts = |side: &crate::view::Side, a: usize, foe: &MonSnap| -> f64 {
                let (o1, o2) = foe.types;
                side.iter()
                    .enumerate()
                    .filter(|&(i, m)| {
                        i != a && !m.ko && {
                            let (c1, c2) = m.types;
                            offensive_matchup_score(c1, c2, o1, o2) - offensive_matchup_score(o1, o2, c1, c2) > 0
                        }
                    })
                    .count() as f64
            };
            f[X_SWITCH_OPTS] = opts(&view.p1, view.cpu_active, opp) - opts(&view.p0, view.opp_active, cpu);
        }
    }
    if x[X_OPP_STAM] != 0.0 {
        f[X_OPP_STAM] = -view.p0.iter().filter(|m| !m.ko).map(|m| m.stamina().clamp(0, 5) as f64).sum::<f64>();
    }
    if x[X_HURT_OWN..].iter().any(|&w| w != 0.0) {
        let t = crate::texture::singles(sim, seat, view);
        f[X_HURT_OWN] = t.hurt[0] as f64;
        f[X_HURT_OPP] = t.hurt[1] as f64;
        f[X_FIELD] = t.field as i64 as f64;
        for v in 0..crate::texture::N_VIEWS {
            if x[X_NOV + v] != 0.0 {
                let mut unit = [0.0; crate::texture::N_VIEWS];
                unit[v] = 1.0;
                f[X_NOV + v] = crate::texture::rarity(&t, crate::bot::BattleMode::Singles, &unit);
            }
        }
    }
    f
}

/// A value system's position score, CPU-perspective: the base lanes under its weights plus the
/// extra lanes.
pub fn score_value(sim: &mut Sim, seat: Seat, view: &BattleView, v: &ValueSpec) -> f64 {
    let base = dot(&features_ext(sim, seat, view, &v.w), &v.w);
    let fx = features_x(sim, seat, view, &v.x);
    let mut acc = base;
    for (w, f) in v.x.iter().zip(fx) {
        acc += w * f;
    }
    acc
}

// ── Doubles value systems ────────────────────────────────────────────────────────────────────

/// Σ 100·√(hp/max) over the roster, mine minus theirs.
pub const DX_HP_SQRT: usize = 0;
/// Afflicted live mons over the roster, theirs minus mine.
pub const DX_STATUS: usize = 1;
/// Live benched mons at or above half HP, mine minus theirs.
pub const DX_BENCH_OK: usize = 2;
/// Live mons' stamina clamped to [0, 5] over the opposing roster, negated (stamina denial).
pub const DX_OPP_STAM: usize = 3;
/// Saturating boosts (`stat_sat_score`) over the live actives, mine minus theirs.
pub const DX_STAT_SAT: usize = 4;
/// Pairs (my live active, their live active) where mine is faster, minus the reverse.
pub const DX_SPEED: usize = 5;
/// The board's rarity under the doubles field (`texture::rarity`), one lane per view (nats); read
/// by the doubles search's leaf (`doubles::leaf_eval`), which has the Engine at hand.
pub const DX_NOV: usize = 6;
pub const N_DX: usize = 6 + crate::texture::N_VIEWS;

/// A doubles value system: the shipped doubles evaluator's four lanes (roster HP %, KOs, live
/// actives' stamina, live actives' delta/base boosts) under its own weights, plus the lanes above.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct DoublesSpec {
    pub hp: f64,
    pub ko: f64,
    pub stamina: f64,
    pub boost: f64,
    pub x: [f64; N_DX],
}

/// The shipped doubles weights (`doubles::doubles_eval`), no extra lanes.
pub const DOUBLES_SHIPPED: DoublesSpec = DoublesSpec { hp: 1.0, ko: 150.0, stamina: 2.0, boost: 40.0, x: [0.0; N_DX] };

/// A doubles value system's position score, `cpu_side`-perspective. `mine` / `theirs` are the
/// sides' rosters, `slots` the absolute-slot actives, `status` the battle's packed status lanes.
#[allow(clippy::too_many_arguments)]
pub fn doubles_value(
    v: &DoublesSpec, cpu_side: u8, mine: &crate::view::Side, theirs: &crate::view::Side, my_ko: u32, op_ko: u32,
    slots: &[u32; 4], status: U256,
) -> f64 {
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
    let x = &v.x;
    if x[DX_HP_SQRT] != 0.0 {
        let s = |t: &crate::view::Side| t.iter().map(|m| 100.0 * hp_frac(m).sqrt()).sum::<f64>();
        acc += x[DX_HP_SQRT] * (s(mine) - s(theirs));
    }
    if x[DX_STATUS] != 0.0 {
        let afflicted = |side: u8, t: &crate::view::Side| -> f64 {
            (0..t.len())
                .filter(|&i| {
                    let shift = chomp_engine::Engine::_statusLaneShift(U256::from(side), U256::from(i as u64));
                    !t[i].ko && crate::view::is_statused(((status >> shift.to::<usize>()) & U256::from(15u64)).to::<u8>())
                })
                .count() as f64
        };
        acc += x[DX_STATUS] * (afflicted(1 - cpu_side, theirs) - afflicted(cpu_side, mine));
    }
    if x[DX_BENCH_OK] != 0.0 {
        let ok = |t: &crate::view::Side, a: &[usize]| t.iter().enumerate().filter(|&(i, m)| !a.contains(&i) && !m.ko && hp_frac(m) >= 0.5).count() as f64;
        acc += x[DX_BENCH_OK] * (ok(mine, &ma) - ok(theirs, &ta));
    }
    if x[DX_OPP_STAM] != 0.0 {
        acc -= x[DX_OPP_STAM] * theirs.iter().filter(|m| !m.ko).map(|m| m.stamina().clamp(0, 5) as f64).sum::<f64>();
    }
    if x[DX_STAT_SAT] != 0.0 {
        let s = |t: &crate::view::Side, a: &[usize]| a.iter().map(|&i| t[i].stat_sat_score()).sum::<f64>();
        acc += x[DX_STAT_SAT] * (s(mine, &ma) - s(theirs, &ta));
    }
    if x[DX_SPEED] != 0.0 {
        let mut d = 0.0;
        for &i in &ma {
            for &j in &ta {
                d += (mine[i].speed() > theirs[j].speed()) as i64 as f64 - (mine[i].speed() < theirs[j].speed()) as i64 as f64;
            }
        }
        acc += x[DX_SPEED] * d;
    }
    acc
}
