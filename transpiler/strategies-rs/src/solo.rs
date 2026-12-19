//! Singles-native personas: rules over the singles Hell search's root rows
//! ([`crate::search::RootValues`]), through the same tolerance band as every persona
//! (`persona.rs`). Each reads something the role orderings (`archetypes.rs`) do not: the bench's
//! matchups, the turn order, the team's best mon, the persona's own last investment, or nothing
//! at all (a random order). Forced replacements play the plain search (the Anchor's veto its ace),
//! and a rule that finds nothing to prefer plays the search's pick.
//!
//! * Pivot: switches (and self-pivots) into a bench mon whose matchup against the mon in front is
//!   clearly better than the active's.
//! * Pacer: plays the turn order: Time Flip when its active is slower (back when faster), then
//!   attacks that move first on priority (anti-priority under the flip). Ships with a team set.
//! * Anchor: holds its ace (the best summed matchup against the opposing team) back: never leads
//!   with it and never brings it in, voluntarily or as a replacement, while two others stand.
//! * Converter: after an investment (any non-damaging move), stays in and attacks for three turns
//!   (a KO that lands first, then by damage).
//! * Wildcard: plays a uniformly random row among those within a narrow band of the search's
//!   pick, at every free decision and the lead.
//!
//! Measured and dropped (notes/PERSONAS.md): an Opportunist (investments only on the turns the
//! revealed move hands over), a lead-only and a lead-plus-three-turns Wildcard (the Gambit).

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
use crate::view::{decode_meta, front_of, move_slot, turn_id, BattleView, Mv, Seat, NO_OP_INDEX, SWITCH_MOVE_INDEX, VCPU, VOPP};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Solo {
    Pivot,
    Pacer,
    Anchor,
    Converter,
    Wildcard,
}

/// The Engine's default move priority (`DEFAULT_PRIORITY`).
const DEFAULT_PRIORITY: u32 = 3;
/// Moves off the default priority that the Pacer plays (`moves.csv` Priority > 0, and Color
/// Launch, which moves first under its own Time Flip), for its team set.
const TEMPO_MOVES: [&str; 6] = ["Eternal Grudge", "Mega Star Blast", "Old Vengeance", "Sneak Attack", "Holy Molt", "Color Launch"];
/// A switch must improve the matchup by this much (best damage share dealt minus taken).
const PIVOT_GAIN: f64 = 0.25;
/// The Anchor keeps its ace back while at least this many other own mons stand.
const ANCHOR_OTHERS: usize = 2;
/// Turns after an investment the Converter attacks.
const CONVERT_TURNS: u64 = 3;
const NEUTRAL: Pref = (9, Reverse(0));

/// A team-set score: how well a team fills the persona's pieces (0 = not at all).
pub type SetScore = Box<dyn Fn(&[crate::plans::Lanes]) -> usize>;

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
            Solo::Pivot | Solo::Pacer | Solo::Converter => (20.0, 120.0),
            // Only forbids: the catastrophe margin is its whole band.
            Solo::Anchor => (0.0, 120.0),
            Solo::Wildcard => (8.0, 120.0),
        }
    }

    /// The team-set score for a persona whose rule needs specific pieces (`--team set:NAME`).
    pub fn set_score(self) -> Option<SetScore> {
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
pub(crate) fn best_hit(sim: &mut Sim, seat: Seat, view: &BattleView, vp: u8, att: usize, def: usize) -> i64 {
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

/// An own mon's matchup against the opposing `opp`: the share of its HP it takes in a turn minus
/// the share of its own `opp` takes (each capped at 1).
fn matchup(sim: &mut Sim, seat: Seat, view: &BattleView, mon: usize, opp: usize) -> f64 {
    let (me, them) = (&view.p1[mon], &view.p0[opp]);
    let out = best_hit(sim, seat, view, VCPU, mon, opp) as f64 / them.hp.max(1) as f64;
    let inc = best_hit(sim, seat, view, VOPP, opp, mon) as f64 / me.hp.max(1) as f64;
    out.min(1.0) - inc.min(1.0)
}

/// The Anchor's ace: the own mon with the best summed matchup against the standing opposing team.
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

fn time_flip_up(sim: &mut Sim, view: &BattleView) -> bool {
    let sk = sim.storage_key(view.bk);
    let (effects, _) = chomp_engine::Engine::_getEffectsForTarget(&mut sim.world, sk, U256::from(2u64), U256::from(2u64));
    let tf = addr_of("TimeFlip");
    effects.iter().any(|e| e.effect == tf)
}

/// The Pivot's matchup gain per own mon that can come in (alive, not in front) against `front`.
fn bench_gains(sim: &mut Sim, seat: Seat, view: &BattleView, front: usize) -> Vec<Option<f64>> {
    let me = view.cpu_active;
    let now = matchup(sim, seat, view, me, front);
    (0..view.p1.len()).map(|t| (t != me && !view.p1[t].ko).then(|| matchup(sim, seat, view, t, front) - now)).collect()
}

/// The Pacer's rule has something to prefer: Time Flip to play, or a damaging lane that moves
/// first on priority (last, under the flip).
fn pacer_applies(sim: &mut Sim, seat: Seat, view: &BattleView, front: usize) -> bool {
    let me = view.cpu_active;
    let flip = time_flip_up(sim, view);
    let slower = view.p1[me].speed() < view.p0[front].speed();
    (0..4).any(|lane| {
        let Some(w) = move_slot(sim, seat, view.bk, VCPU, me, lane) else { return false };
        if crate::roster::move_name_of(w) == Some("Time Flip") {
            return slower != flip;
        }
        let meta = decode_meta(sim, seat, view.bk, VCPU, me, w);
        let edge = if flip { meta.priority < DEFAULT_PRIORITY } else { meta.priority > DEFAULT_PRIORITY };
        edge && matches!(meta.moveClass, MoveClass::Physical | MoveClass::Special)
    })
}

fn damaging(sim: &mut Sim, seat: Seat, view: &BattleView, vp: u8, mon: usize, lane: u8) -> bool {
    move_slot(sim, seat, view.bk, vp, mon, lane as usize)
        .is_some_and(|w| matches!(decode_meta(sim, seat, view.bk, vp, mon, w).moveClass, MoveClass::Physical | MoveClass::Special))
}

/// The move name in a row's lane, for a move row.
fn lane_name(sim: &mut Sim, seat: Seat, view: &BattleView, m: Mv) -> Option<&'static str> {
    (m.move_index < 4).then(|| move_slot(sim, seat, view.bk, VCPU, view.cpu_active, m.move_index as usize)).flatten().and_then(crate::roster::move_name_of)
}

/// The own mon a self-pivot move row brings in (its team-index payload).
fn pivot_target(name: Option<&str>, m: Mv) -> Option<usize> {
    name.filter(|n| roles_of(n).any(|r| r == Role::SelfPivot)).map(|_| (m.extra_data & 0xfff) as usize)
}

/// The Anchor's forbidden rows while it holds its ace back: every way in for it, a switch or a
/// self-pivot move naming it.
fn anchor_forbid(rows: &[Mv], names: &[Option<&str>], held: Option<usize>) -> Vec<bool> {
    let Some(ace) = held else { return vec![false; rows.len()] };
    rows.iter()
        .zip(names)
        .map(|(m, &name)| match m.move_index {
            SWITCH_MOVE_INDEX => m.extra_data as usize == ace,
            _ => pivot_target(name, *m) == Some(ace),
        })
        .collect()
}

/// The Pivot's preference per row: switches to a bench mon that gains the matchup, then self-pivot
/// moves into one, each by the gain of the mon it brings in.
fn pivot_prefs(rows: &[Mv], bases: &[RowBase], gains: &[Option<f64>]) -> Vec<Pref> {
    rows.iter()
        .zip(bases)
        .map(|(m, b)| {
            let (tier, to) = match b.switch_to {
                Some(t) => (0, Some(t)),
                None => (1, pivot_target(b.name, *m)),
            };
            match to.and_then(|t| gains.get(t).copied().flatten()) {
                Some(g) if g >= PIVOT_GAIN => (tier, Reverse((1000.0 * g) as i64)),
                _ => NEUTRAL,
            }
        })
        .collect()
}

#[derive(Clone)]
pub struct SoloBot {
    solo: Solo,
    inner: SearchBot,
    /// The Anchor's ace (own team slot), chosen at the first decision.
    ace: Option<usize>,
    /// The Converter's last investment: (turn, own mon).
    invested: Option<(u64, usize)>,
}

impl SoloBot {
    pub fn new(inner: SearchBot, solo: Solo) -> Self {
        SoloBot { solo, inner, ace: None, invested: None }
    }

    /// The Anchor's forced replacement while its ace is held back: the plain search with the ace
    /// vetoed (through the search's own root veto, which never empties the row list).
    fn replace_without(&mut self, ctx: &mut DecisionCtx<'_>, ace: usize) -> Mv {
        let view = ctx.singles_view();
        let (pm, peek, mut opts) = self.inner.prepare(ctx);
        opts.stall_veto.get_or_insert(Mv { move_index: SWITCH_MOVE_INDEX, extra_data: ace as u16 });
        let mv = crate::search::decide_with(ctx.sim, ctx.seat, view, pm, &crate::evaluator::HELL_WEIGHTS, self.inner.depth, peek, ctx.rng, &opts);
        self.inner.record(mv);
        mv
    }

    /// A free decision through the band, under this persona's rule.
    fn styled(&mut self, ctx: &mut DecisionCtx<'_>, held: Option<usize>, gains: &[Option<f64>]) -> Mv {
        let view = ctx.singles_view();
        let (bk, seat, solo) = (view.bk, ctx.seat, self.solo);
        let me = view.cpu_active;
        let front = front_of(view, ctx.peek);
        let opp = ctx.peek.unwrap_or(Mv { move_index: NO_OP_INDEX, extra_data: 0 });
        // The Wildcard's random order over rows, drawn before the search from its own stream.
        let draw = if solo == Solo::Wildcard { (ctx.rng.next() * 4294967296.0) as u64 } else { 0 };
        let mut rule = |sim: &mut Sim, rv: &RootValues| -> Option<(Vec<bool>, Vec<Pref>)> {
            let n = rv.rows.len();
            if solo == Solo::Wildcard {
                return Some((vec![false; n], (0..n).map(|i| (0, Reverse(mix(draw, i as u64) as i64))).collect()));
            }
            if solo == Solo::Anchor {
                let names: Vec<Option<&str>> = rv.rows.iter().map(|m| lane_name(sim, seat, view, *m)).collect();
                let forbid = anchor_forbid(&rv.rows, &names, held);
                return forbid.contains(&true).then(|| (forbid, vec![NEUTRAL; n]));
            }
            let bases = row_bases(sim, seat, view, front, opp, &rv.rows);
            let (forbid, prefs): (Vec<bool>, Vec<Pref>) = match solo {
                Solo::Pivot => (vec![false; n], pivot_prefs(&rv.rows, &bases, gains)),
                Solo::Pacer => {
                    let flip = time_flip_up(sim, view);
                    let slower = view.p1[me].speed() < view.p0[front].speed();
                    bases
                        .iter()
                        .map(|b| {
                            let Some(lane) = b.lane else { return (false, NEUTRAL) };
                            if b.name == Some("Time Flip") {
                                return (false, if slower != flip { (0, Reverse(0)) } else { NEUTRAL });
                            }
                            let Some(w) = move_slot(sim, seat, bk, VCPU, me, lane as usize) else { return (false, NEUTRAL) };
                            let p = decode_meta(sim, seat, bk, VCPU, me, w).priority;
                            let edge = if flip { p < DEFAULT_PRIORITY } else { p > DEFAULT_PRIORITY };
                            let pref = match *b {
                                RowBase { attack: Some(d), ko: true, first: true, .. } if edge => (1, Reverse(d)),
                                RowBase { attack: Some(d), .. } if edge => (2, Reverse(d)),
                                _ => NEUTRAL,
                            };
                            (false, pref)
                        })
                        .unzip()
                }
                Solo::Converter => bases
                    .iter()
                    .map(|b| match *b {
                        RowBase { attack: Some(d), ko: true, first: true, .. } => (false, (0, Reverse(d))),
                        RowBase { attack: Some(d), .. } => (false, (1, Reverse(d))),
                        RowBase { rest, switch_to, .. } => (rest || switch_to.is_some(), NEUTRAL),
                    })
                    .unzip(),
                Solo::Anchor | Solo::Wildcard => unreachable!("handled above"),
            };
            (forbid.contains(&true) || prefs.iter().any(|p| *p < NEUTRAL)).then_some((forbid, prefs))
        };
        let (delta, cat) = solo.band();
        band_decide(&mut self.inner, ctx, delta, cat, &mut rule)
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
        let held = self.ace.filter(|&a| !view.p1[a].ko && (0..view.p1.len()).filter(|&m| m != a && !view.p1[m].ko).count() >= ANCHOR_OTHERS);
        if let (Some(ace), 1) = (held, view.switch_flag) {
            return Action::Single(self.replace_without(ctx, ace));
        }
        let me = view.cpu_active;
        let lead_rule = matches!(solo, Solo::Anchor | Solo::Wildcard);
        if view.switch_flag != 2 || (turn == 0 && !lead_rule) {
            return crate::persona::plain(&mut self.inner, ctx); // forced replacement / lead pick: plain Hell
        }
        let front = front_of(view, ctx.peek);
        let gains = if solo == Solo::Pivot { bench_gains(ctx.sim, seat, view, front) } else { Vec::new() };
        // Where the rule cannot apply the shipped search decides (the band would return its pick,
        // at the cost of a wider guidance pass), decided before the search: no ace held back or the
        // ace in front (Anchor), outside the turns after an investment (Converter), no bench mon
        // that gains the matchup (Pivot), no Time Flip to play and no priority attack (Pacer).
        let idle = match solo {
            Solo::Anchor => held.is_none() || (turn > 0 && held == Some(me)),
            Solo::Converter => !self.invested.is_some_and(|(t, m)| m == me && turn <= t + CONVERT_TURNS),
            Solo::Pivot => gains.iter().flatten().all(|&g| g < PIVOT_GAIN),
            Solo::Pacer => !pacer_applies(ctx.sim, seat, view, front),
            Solo::Wildcard => false,
        };
        let mv = if idle { crate::persona::plain(&mut self.inner, ctx).single() } else { self.styled(ctx, held, &gains) };
        if solo == Solo::Converter && turn > 0 && mv.move_index < 4 && !damaging(ctx.sim, seat, view, VCPU, me, mv.move_index) {
            self.invested = Some((turn, me));
        }
        Action::Single(mv)
    }
}

/// A row's place in the Wildcard's random order (splitmix64 of the draw and the row).
fn mix(draw: u64, i: u64) -> u32 {
    let mut z = draw.wrapping_add(i.wrapping_add(1).wrapping_mul(0x9e37_79b9_7f4a_7c15));
    z = (z ^ (z >> 30)).wrapping_mul(0xbf58_476d_1ce4_e5b9);
    z = (z ^ (z >> 27)).wrapping_mul(0x94d0_49bb_1331_11eb);
    (z ^ (z >> 31)) as u32
}

#[cfg(test)]
mod tests {
    use super::*;

    const HIT_AND_DIP: u8 = 1;

    fn switch(t: u16) -> Mv {
        Mv { move_index: SWITCH_MOVE_INDEX, extra_data: t }
    }

    fn hit_and_dip(t: u16) -> Mv {
        Mv { move_index: HIT_AND_DIP, extra_data: t }
    }

    /// A held-back ace comes in by neither a switch nor a self-pivot move naming it.
    #[test]
    fn anchor_forbids_every_way_in_for_the_ace() {
        let rows = [switch(2), hit_and_dip(2), hit_and_dip(3), switch(3), Mv { move_index: 0, extra_data: 2 }];
        let names = [None, Some("Hit And Dip"), Some("Hit And Dip"), None, Some("Bull Rush")];
        assert_eq!(anchor_forbid(&rows, &names, Some(2)), [true, true, false, false, false]);
        assert_eq!(anchor_forbid(&rows, &names, None), [false; 5]);
    }

    /// A self-pivot move is preferred by the mon it brings in, not by the best switch available.
    #[test]
    fn pivot_ranks_a_self_pivot_by_its_target() {
        let rows = [switch(1), hit_and_dip(1), hit_and_dip(2), switch(2)];
        let bases = [
            RowBase { switch_to: Some(1), ..Default::default() },
            RowBase { lane: Some(HIT_AND_DIP), name: Some("Hit And Dip"), ..Default::default() },
            RowBase { lane: Some(HIT_AND_DIP), name: Some("Hit And Dip"), ..Default::default() },
            RowBase { switch_to: Some(2), ..Default::default() },
        ];
        let gains = [None, Some(0.5), Some(0.0)];
        let p = pivot_prefs(&rows, &bases, &gains);
        assert_eq!(p[0], (0, Reverse(500)), "a gaining switch");
        assert_eq!(p[1], (1, Reverse(500)), "a self-pivot into the gaining mon");
        assert_eq!(p[2], NEUTRAL, "a self-pivot into a mon that gains nothing");
        assert_eq!(p[3], NEUTRAL, "a switch that gains nothing");
    }
}
