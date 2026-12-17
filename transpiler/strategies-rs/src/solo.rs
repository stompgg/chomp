//! Singles-native personas: rules over the singles Hell search's root rows
//! ([`crate::search::RootValues`]), through the same tolerance band as every persona
//! (`persona.rs`), that read something the role orderings (`archetypes.rs`) do not: the bench's
//! matchups, the turn order, the lead. Forced replacements play the plain search, and a rule
//! that finds nothing to prefer plays the search's pick.
//!
//! * Pivot: switches (and self-pivots) into a bench mon whose matchup against the mon in front is
//!   clearly better than the active's.
//! * Pacer: plays the turn order: Time Flip when its active is slower (back when faster), then
//!   attacks that move first on priority (anti-priority under the flip).
//! * Gambit: mixes its lead among the near-best leads.

use std::cmp::Reverse;

use chomp_engine::Enums::MoveClass;
use chomp_rt::U256;

use crate::bot::{Action, Bot, DecisionCtx};
use crate::bots::SearchBot;
use crate::persona::{band_decide, row_bases, Pref, RowBase};
use crate::plans::{roles_of, Role};
use crate::roster::addr_of;
use crate::search::RootValues;
use crate::shared::{build_damage_calc_context, estimate_damage_meta};
use crate::sim::Sim;
use crate::view::{decode_meta, front_of, move_slot, turn_id, BattleView, Mv, Seat, NO_OP_INDEX, VCPU, VOPP};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Solo {
    Pivot,
    Pacer,
    Gambit,
    Opportunist,
    Anchor,
    Converter,
}

/// Prototype knobs (exploration only): `SOLO_DELTA`, `SOLO_GAIN`, `SOLO_TURNS`.
fn knob(name: &str) -> Option<f64> {
    std::env::var(name).ok().and_then(|v| v.parse().ok())
}

/// The Engine's default move priority (`DEFAULT_PRIORITY`).
const DEFAULT_PRIORITY: u32 = 3;
/// Moves above the default priority (`moves.csv` Priority > 0) plus Time Flip's anti-priority
/// partner, for the Pacer's team set.
const TEMPO_MOVES: [&str; 6] = ["Eternal Grudge", "Mega Star Blast", "Old Vengeance", "Sneak Attack", "Holy Molt", "Color Launch"];
/// A switch must improve the matchup by this much (best damage share dealt minus taken).
const PIVOT_GAIN: f64 = 0.25;
const NEUTRAL: Pref = (9, Reverse(0));

impl Solo {
    pub fn parse(name: &str) -> Option<Solo> {
        crate::config::CONFIGS.iter().find_map(|(n, p)| match p {
            crate::config::Policy::Solo(s) if *n == name => Some(*s),
            _ => None,
        })
    }

    /// (delta, cat), as for the orderings.
    fn band(self) -> (f64, f64) {
        match self {
            Solo::Pivot => (40.0, 120.0),
            Solo::Pacer => (20.0, 120.0),
            Solo::Gambit => (30.0, 120.0),
            Solo::Opportunist | Solo::Anchor => (40.0, 120.0),
            Solo::Converter => (20.0, 120.0),
        }
    }

    /// The team-set score for a persona whose rule needs specific pieces (`--team set:NAME`).
    pub fn set_score(self) -> Option<Box<dyn Fn(&[crate::plans::Lanes]) -> usize>> {
        fn count(t: &[crate::plans::Lanes], pred: &dyn Fn(&str) -> bool) -> usize {
            t.iter().flat_map(|l| l.iter().flatten()).filter(|n| pred(n)).count()
        }
        match self {
            Solo::Pacer => Some(Box::new(|t| if count(t, &|n| n == "Time Flip") > 0 { 1 + count(t, &|n| TEMPO_MOVES.contains(&n)) } else { 0 })),
            _ => None,
        }
    }
}

/// The most damage `att` (virtual side `vp`) estimates against the other side's `def`.
fn best_hit(sim: &mut Sim, seat: Seat, view: &BattleView, vp: u8, att: usize, def: usize) -> i64 {
    let bk = view.bk;
    let mut best = 0;
    for lane in 0..4 {
        let Some(w) = move_slot(sim, seat, bk, vp, att, lane) else { continue };
        let meta = decode_meta(sim, seat, bk, vp, att, w);
        if matches!(meta.moveClass, MoveClass::Physical | MoveClass::Special) && meta.basePower > 0 {
            let mut ctx = build_damage_calc_context(sim, seat, bk, vp, att, 1 - vp, def);
            best = best.max(estimate_damage_meta(&mut ctx, &meta));
        }
    }
    best
}

/// An own mon's matchup against `front`: the share of its HP it takes in a turn minus the share of
/// its own `front` takes (each capped at 1).
fn matchup(sim: &mut Sim, seat: Seat, view: &BattleView, mon: usize, front: usize) -> f64 {
    let (me, them) = (&view.p1[mon], &view.p0[front]);
    let out = best_hit(sim, seat, view, VCPU, mon, front) as f64 / them.hp.max(1) as f64;
    let inc = best_hit(sim, seat, view, VOPP, front, mon) as f64 / me.hp.max(1) as f64;
    out.min(1.0) - inc.min(1.0)
}

fn time_flip_up(sim: &mut Sim, view: &BattleView) -> bool {
    let sk = sim.storage_key(view.bk);
    let (effects, _) = chomp_engine::Engine::_getEffectsForTarget(&mut sim.world, sk, U256::from(2u64), U256::from(2u64));
    let tf = addr_of("TimeFlip");
    effects.iter().any(|e| e.effect == tf)
}

#[derive(Clone)]
pub struct SoloBot {
    solo: Solo,
    inner: SearchBot,
    /// The Anchor's ace (own team slot), chosen at the lead.
    ace: Option<usize>,
    delta: f64,
    gain: f64,
    turns: u64,
    forced: bool,
    /// The Converter's last investment: (turn, own mon).
    invested: Option<(u64, usize)>,
}

impl SoloBot {
    pub fn new(inner: SearchBot, solo: Solo) -> Self {
        SoloBot { solo, inner, ace: None, delta: knob("SOLO_DELTA").unwrap_or(solo.band().0), gain: knob("SOLO_GAIN").unwrap_or(PIVOT_GAIN), turns: knob("SOLO_TURNS").unwrap_or(0.0) as u64, forced: knob("SOLO_FORCED").is_some(), invested: None }
    }
}

/// The Anchor's ace: the own mon with the best summed matchup against the opposing team.
fn pick_ace(sim: &mut Sim, seat: Seat, view: &BattleView) -> Option<usize> {
    let mut best: Option<(usize, f64)> = None;
    for m in (0..view.p1.len()).filter(|&m| !view.p1[m].ko) {
        let v: f64 = (0..view.p0.len()).filter(|&o| !view.p0[o].ko).map(|o| matchup(sim, seat, view, m, o)).sum();
        if best.is_none_or(|(_, b)| v > b) {
            best = Some((m, v));
        }
    }
    best.map(|(m, _)| m)
}

/// The opponent's revealed action hands over a free turn: a switch, a rest, a non-damaging move,
/// or a mon in front that skips its action.
fn free_turn(sim: &mut Sim, seat: Seat, view: &BattleView, peek: Option<Mv>, front: usize) -> bool {
    let class = crate::view::mon_status_class(sim, seat, view.bk, VOPP, front);
    if crate::view::skips_turn(class, &view.p0[front]) {
        return true;
    }
    match peek {
        Some(m) if m.move_index < 4 => move_slot(sim, seat, view.bk, VOPP, view.opp_active, m.move_index as usize)
            .is_some_and(|w| !matches!(decode_meta(sim, seat, view.bk, VOPP, view.opp_active, w).moveClass, MoveClass::Physical | MoveClass::Special)),
        Some(_) => true,
        None => false,
    }
}

impl Bot for SoloBot {
    fn decide(&mut self, ctx: &mut DecisionCtx<'_>) -> Action {
        let view = ctx.singles_view();
        let (bk, seat, solo) = (view.bk, ctx.seat, self.solo);
        let turn = turn_id(ctx.sim, bk);
        if solo == Solo::Anchor && self.ace.is_none() {
            self.ace = pick_ace(ctx.sim, seat, view);
        }
        let ace = self.ace;
        let alive_others = (0..view.p1.len()).filter(|&m| !view.p1[m].ko && Some(m) != ace).count();
        if solo == Solo::Anchor && self.forced && view.switch_flag == 1 && alive_others >= 2 {
            // A forced replacement: the plain search with the ace vetoed.
            if let Some(a) = ace.filter(|&a| !view.p1[a].ko) {
                let (pm, peek, mut opts) = self.inner.prepare(ctx);
                opts.stall_veto.get_or_insert(Mv { move_index: crate::view::SWITCH_MOVE_INDEX, extra_data: a as u16 });
                let mv = crate::search::decide_with(ctx.sim, seat, view, pm, &crate::evaluator::HELL_WEIGHTS, self.inner.depth, peek, ctx.rng, &opts);
                self.inner.record(mv);
                return Action::Single(mv);
            }
        }
        let lead_rule = matches!(solo, Solo::Gambit | Solo::Anchor);
        let mixing = solo == Solo::Gambit && turn <= self.turns;
        if view.switch_flag != 2 || (turn == 0 && !lead_rule) || (solo == Solo::Gambit && !mixing) {
            return self.inner.decide(ctx); // forced replacement / lead pick (Gambit: past its mixing turns)
        }
        let cashing = solo == Solo::Converter && self.invested.is_some_and(|(t, m)| m == view.cpu_active && turn <= t + 3);
        let free = solo == Solo::Opportunist && free_turn(ctx.sim, seat, view, ctx.peek, front_of(view, ctx.peek));
        let gain_min = self.gain;
        let front = front_of(view, ctx.peek);
        let opp = ctx.peek.unwrap_or(Mv { move_index: NO_OP_INDEX, extra_data: 0 });
        let me = view.cpu_active;
        // The Gambit's random order over rows, drawn before the search from its own stream.
        let draw = if solo == Solo::Gambit { (ctx.rng.next() * 4294967296.0) as u64 } else { 0 };
        let mut rule = |sim: &mut Sim, rv: &RootValues| -> Option<(Vec<bool>, Vec<Pref>)> {
            let n = rv.rows.len();
            let prefs: Vec<Pref> = match solo {
                Solo::Gambit => (0..n).map(|i| (0, Reverse(mix(draw, i as u64) as i64))).collect(),
                Solo::Pivot => {
                    let bases = row_bases(sim, seat, view, front, opp, &rv.rows);
                    let now = matchup(sim, seat, view, me, front);
                    let mut gains: Vec<Option<f64>> = vec![None; n];
                    let mut best = f64::NEG_INFINITY;
                    for (i, b) in bases.iter().enumerate() {
                        if let Some(t) = b.switch_to {
                            let g = matchup(sim, seat, view, t, front) - now;
                            gains[i] = Some(g);
                            best = best.max(g);
                        }
                    }
                    bases
                        .iter()
                        .zip(&gains)
                        .map(|(b, g)| {
                            let pivot = b.name.is_some_and(|n| roles_of(n).any(|r| r == Role::SelfPivot));
                            match (g, pivot) {
                                (Some(g), _) if *g >= gain_min => (0, Reverse((1000.0 * g) as i64)),
                                (None, true) if best >= gain_min => (1, Reverse((1000.0 * best) as i64)),
                                _ => NEUTRAL,
                            }
                        })
                        .collect()
                }
                Solo::Pacer => {
                    let bases = row_bases(sim, seat, view, front, opp, &rv.rows);
                    let flip = time_flip_up(sim, view);
                    let slower = view.p1[me].speed() < view.p0[front].speed();
                    bases
                        .iter()
                        .map(|b| {
                            let Some(lane) = b.lane else { return NEUTRAL };
                            if b.name == Some("Time Flip") {
                                return if slower != flip { (0, Reverse(0)) } else { NEUTRAL };
                            }
                            let Some(w) = move_slot(sim, seat, bk, VCPU, me, lane as usize) else { return NEUTRAL };
                            let p = decode_meta(sim, seat, bk, VCPU, me, w).priority;
                            let edge = if flip { p < DEFAULT_PRIORITY } else { p > DEFAULT_PRIORITY };
                            match *b {
                                RowBase { attack: Some(d), ko: true, first: true, .. } if edge => (1, Reverse(d)),
                                RowBase { attack: Some(d), .. } if edge => (2, Reverse(d)),
                                _ => NEUTRAL,
                            }
                        })
                        .collect()
                }
                Solo::Converter => {
                    if !cashing {
                        return None;
                    }
                    let bases = row_bases(sim, seat, view, front, opp, &rv.rows);
                    let (forbid, prefs): (Vec<bool>, Vec<Pref>) = bases
                        .iter()
                        .map(|b| match *b {
                            RowBase { attack: Some(d), ko: true, first: true, .. } => (false, (0, Reverse(d))),
                            RowBase { attack: Some(d), .. } => (false, (1, Reverse(d))),
                            RowBase { rest, switch_to, .. } => (rest || switch_to.is_some(), NEUTRAL),
                        })
                        .unzip();
                    return Some((forbid, prefs));
                }
                Solo::Opportunist | Solo::Anchor => {
                    let bases = row_bases(sim, seat, view, front, opp, &rv.rows);
                    let (forbid, prefs): (Vec<bool>, Vec<Pref>) = bases
                        .iter()
                        .map(|b| match solo {
                            Solo::Anchor => (b.switch_to.is_some() && b.switch_to == ace && (turn == 0 || alive_others >= 2), NEUTRAL),
                            _ => {
                                let invest = b.lane.is_some() && b.attack.is_none();
                                if free { (false, if invest { (0, Reverse(0)) } else { NEUTRAL }) } else { (invest, NEUTRAL) }
                            }
                        })
                        .unzip();
                    return (forbid.contains(&true) || prefs.iter().any(|p| *p < NEUTRAL)).then_some((forbid, prefs));
                }
            };
            prefs.iter().any(|p| *p < NEUTRAL).then(|| (vec![false; n], prefs))
        };
        let (delta, cat) = (self.delta, solo.band().1);
        let mv = band_decide(&mut self.inner, ctx, delta, cat, &mut rule);
        if solo == Solo::Converter && mv.move_index < 4 {
            let invest = move_slot(ctx.sim, seat, bk, VCPU, me, mv.move_index as usize)
                .is_some_and(|w| !matches!(decode_meta(ctx.sim, seat, bk, VCPU, me, w).moveClass, MoveClass::Physical | MoveClass::Special));
            if invest {
                self.invested = Some((turn, me));
            }
        }
        Action::Single(mv)
    }
}

/// A row's place in the Gambit's random order (splitmix64 of the draw and the row).
fn mix(draw: u64, i: u64) -> u32 {
    let mut z = draw.wrapping_add(i.wrapping_add(1).wrapping_mul(0x9e37_79b9_7f4a_7c15));
    z = (z ^ (z >> 30)).wrapping_mul(0xbf58_476d_1ce4_e5b9);
    z = (z ^ (z >> 27)).wrapping_mul(0x94d0_49bb_1331_11eb);
    (z ^ (z >> 31)) as u32
}
