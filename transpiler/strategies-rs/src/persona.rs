//! Play-style CPUs (prototype): a tolerance band over the PEEKING shipped Hell search.
//!
//! Each free decision runs the shipped search once and keeps every root row's value
//! (`search::decide_styled`). The style then:
//! 1. drops the rows it forbids, unless every allowed row is worse than the best by more than the
//!    catastrophe margin `cat` (then nothing is forbidden this turn);
//! 2. among allowed rows within `delta` of the best allowed value, picks its most-preferred row by
//!    an explicit preference order (ties by guidance value).
//!
//! Preference is an ordering, not a score blend, so the search cannot absorb it. `delta = 0`
//! plays Hell (up to exact ties). Forced replacements, turn 0 and positions where the style's
//! tools are missing on the active play the shipped search unchanged.
//!
//! Values: the shipped beam deepens only its top rows. A style candidate outside the beam is
//! deepened on demand (only when its guidance value is within max(`delta`, `cat`) of the best),
//! so every value the band compares is a full-depth value.

use std::cmp::Reverse;

use chomp_engine::Constants::DEFAULT_PRIORITY;
use chomp_engine::Enums::MoveClass;

use crate::bot::{Action, Bot, DecisionCtx};
use crate::bots::SearchBot;
use crate::evaluator::{stat_sat_score, HELL_WEIGHTS};
use crate::search::{decide_styled, RootValues, MUNCH_SINGLES, MUNCH_SINGLES_DEPTH};
use crate::shared::{build_damage_calc_context, estimate_damage_meta};
use chomp_rt::U256;
use crate::sim::Sim;
use crate::view::{
    decode_meta, front_of, mon_current_hp, move_slot, turn_id, BattleView, Mv, Seat, NO_OP_INDEX, SWITCH_MOVE_INDEX, VCPU,
    VOPP,
};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Style {
    /// Sets up on a fresh entry (its curated setup move, once per stint), then plays on.
    Sweeper,
    /// Never rests while it can attack, swings its biggest move and finishes with priority.
    Brawler,
}

#[derive(Clone, Copy, Debug)]
pub struct StyleCfg {
    pub style: Style,
    /// Band below the best allowed value (eval units) inside which preference decides.
    pub delta: f64,
    /// Catastrophe margin: forbidden rows come back when every allowed row is this much worse.
    pub cat: f64,
    /// Rule mask. Sweeper: 1 setup on entry, 2 no switch while boosted, 4 attack-first ordering.
    /// Brawler: 1 no rest, 2 no switch, 4 damage/priority ordering. The defaults keep the rules
    /// that are visible at a small cost; the others stay for ablations (`STYLE_RULES`): Brawler's
    /// no-switch rule cost about 15 points and Sweeper's no-switch-while-boosted rule about 2.5 on
    /// their showcase teams, Sweeper's attack-first ordering about 3 on drafted teams.
    pub rules: u8,
}

impl StyleCfg {
    pub fn new(style: Style) -> Self {
        match style {
            Style::Sweeper => StyleCfg { style, delta: SWEEPER_DELTA, cat: SWEEPER_CAT, rules: SWEEPER_RULES },
            Style::Brawler => StyleCfg { style, delta: BRAWLER_DELTA, cat: BRAWLER_CAT, rules: BRAWLER_RULES },
        }
    }

    /// The defaults, overridden by `STYLE_DELTA` / `STYLE_CAT` / `STYLE_RULES` (measurement sweeps).
    pub fn from_env(style: Style) -> Self {
        let c = Self::new(style);
        StyleCfg { delta: env_or("STYLE_DELTA", c.delta), cat: env_or("STYLE_CAT", c.cat), rules: env_or("STYLE_RULES", c.rules), ..c }
    }
}

pub const SWEEPER_DELTA: f64 = 20.0;
pub const SWEEPER_CAT: f64 = 120.0;
/// Setup on entry only.
pub const SWEEPER_RULES: u8 = 1;
pub const BRAWLER_DELTA: f64 = 10.0;
pub const BRAWLER_CAT: f64 = 120.0;
/// No rest while an attack is affordable, damage/priority ordering.
pub const BRAWLER_RULES: u8 = 5;

/// An environment override (measurement sweeps), else `default`.
pub fn env_or<T: std::str::FromStr>(key: &str, default: T) -> T {
    std::env::var(key).ok().and_then(|v| v.parse().ok()).unwrap_or(default)
}
/// Own stat_sat above this counts as "boosted".
const BOOSTED: f64 = 0.05;
/// Allowed rows deepened to find the best allowed value when the shipped pick is forbidden.
const ALLOWED_PROBES: usize = 2;
/// Extra rows the preference walk may deepen per decision.
const WALK_PROBES: u32 = 3;

/// The lane holding a curated setup move (`Role::Setup` in `plans::ROLES`), wherever the loadout
/// put it. On default loadouts this is the heuristic's `better_cpu_config` lane.
pub fn setup_lane(words: &[Option<U256>]) -> Option<usize> {
    words.iter().position(|w| {
        w.and_then(crate::roster::move_name_of).is_some_and(|n| crate::plans::roles_of(n).any(|r| r == crate::plans::Role::Setup))
    })
}

fn active_words(sim: &mut Sim, seat: Seat, view: &BattleView) -> Vec<Option<U256>> {
    (0..4).map(|i| move_slot(sim, seat, view.bk, VCPU, view.cpu_active, i)).collect()
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Kind {
    Attack { dmg: i64, priority: bool, ko: bool },
    Setup,
    Status,
    Switch,
    Rest,
}

/// What every style reads about a root row of the CPU's active: its lane / switch target / rest,
/// the move's name, and for a damaging move the deterministic damage estimate against `front` (the
/// mon that will be in front: the peeked switch target when the opponent is switching), whether it
/// has priority and whether it knocks `front` out.
#[derive(Clone, Copy, Debug, Default)]
pub(crate) struct RowBase {
    pub lane: Option<u8>,
    pub switch_to: Option<usize>,
    pub rest: bool,
    pub name: Option<&'static str>,
    pub attack: Option<i64>,
    pub priority: bool,
    pub ko: bool,
}

pub(crate) fn row_bases(sim: &mut Sim, seat: Seat, view: &BattleView, front: usize, rows: &[Mv]) -> Vec<RowBase> {
    let bk = view.bk;
    let me = view.cpu_active;
    let def_hp = mon_current_hp(sim, seat, bk, VOPP, front);
    let mut dctx = None;
    rows.iter()
        .map(|m| {
            let mut r = RowBase::default();
            match m.move_index {
                SWITCH_MOVE_INDEX => r.switch_to = Some(m.extra_data as usize),
                NO_OP_INDEX => r.rest = true,
                i if i < 4 => {
                    r.lane = Some(i);
                    let Some(slot) = move_slot(sim, seat, bk, VCPU, me, i as usize) else { return r };
                    r.name = crate::roster::move_name_of(slot);
                    let meta = decode_meta(sim, seat, bk, VCPU, me, slot);
                    if matches!(meta.moveClass, MoveClass::Physical | MoveClass::Special) {
                        let ctx = dctx.get_or_insert_with(|| build_damage_calc_context(sim, seat, bk, VCPU, me, VOPP, front));
                        let dmg = estimate_damage_meta(ctx, &meta);
                        (r.attack, r.priority, r.ko) = (Some(dmg), meta.priority > DEFAULT_PRIORITY, dmg >= def_hp);
                    }
                }
                _ => {}
            }
            r
        })
        .collect()
}

/// Classify every root row for the CPU's active (`row_bases`; `setup` = the curated setup lane).
fn classify(sim: &mut Sim, seat: Seat, view: &BattleView, peek: Option<Mv>, rows: &[Mv], setup: Option<usize>) -> Vec<Kind> {
    row_bases(sim, seat, view, front_of(view, peek), rows)
        .iter()
        .map(|r| match *r {
            RowBase { switch_to: Some(_), .. } => Kind::Switch,
            RowBase { rest: true, .. } => Kind::Rest,
            RowBase { attack: Some(dmg), priority, ko, .. } => Kind::Attack { dmg, priority, ko },
            RowBase { lane: Some(l), .. } if setup == Some(l as usize) => Kind::Setup,
            _ => Kind::Status,
        })
        .collect()
}

/// A row's preference: lower sorts first (more preferred).
pub(crate) type Pref = (u8, Reverse<i64>);

/// The tolerance band (module docs): the chosen row.
pub(crate) fn band_pick(sim: &mut Sim, rv: &mut RootValues, forbid: &[bool], pref: &[Pref], delta: f64, cat: f64) -> usize {
    let n = rv.rows.len();
    let g_best = rv.guide_best();
    let gate = delta.max(cat);
    let worth = |rv: &RootValues, i: usize| rv.guide[i] >= g_best - gate;
    let b = rv.hell_value();
    let mut allowed: Vec<bool> = forbid.iter().map(|f| !f).collect();
    let (mut ref_i, mut ref_v) = (rv.hell, b);
    if !allowed[rv.hell] {
        let mut order: Vec<usize> = (0..n).filter(|&i| allowed[i] && worth(rv, i)).collect();
        order.sort_by(|&a, &c| rv.guide[c].total_cmp(&rv.guide[a]));
        let mut best: Option<(usize, f64)> = None;
        for i in order.into_iter().take(ALLOWED_PROBES) {
            let v = rv.deepen(sim, i, b - cat);
            if v > b - cat && best.is_none_or(|(_, bv)| v > bv) {
                best = Some((i, v));
            }
        }
        match best {
            Some((i, v)) => (ref_i, ref_v) = (i, v),
            None => allowed = vec![true; n], // the catastrophe margin: nothing is forbidden this turn
        }
    }
    let mut order: Vec<usize> = (0..n).filter(|&i| allowed[i]).collect();
    order.sort_by(|&a, &c| pref[a].cmp(&pref[c]).then(rv.guide[c].total_cmp(&rv.guide[a])));
    let mut probes = 0u32;
    for i in order {
        if i == ref_i || pref[i] >= pref[ref_i] {
            break; // nothing left is preferred over the reference row
        }
        if !worth(rv, i) {
            continue;
        }
        if probes >= WALK_PROBES {
            break;
        }
        let before = rv.extra;
        let v = rv.deepen(sim, i, ref_v - delta);
        probes += rv.extra - before;
        if v > ref_v - delta {
            return i;
        }
    }
    ref_i
}

/// One free decision through the band: the shipped search on `inner` values the root, `rule` turns
/// the root rows into (forbid, preference) per row (None = play the shipped pick), and
/// [`band_pick`] chooses. Guidance is exact only within `delta`: rows outside it come back as upper
/// bounds, which `band_pick` gates safely and deepens on demand (a guidance band of `cat` cost about
/// 0.1-0.2 ms per decision for the same picks in nearly every position).
pub(crate) fn band_decide(
    inner: &mut SearchBot, ctx: &mut DecisionCtx<'_>, delta: f64, cat: f64,
    rule: &mut dyn FnMut(&mut Sim, &RootValues) -> Option<(Vec<bool>, Vec<Pref>)>,
) -> Mv {
    let view = ctx.singles_view();
    let (pm, peek, opts) = inner.prepare(ctx);
    let mut policy = |sim: &mut Sim, rv: &mut RootValues| -> usize {
        match rule(sim, rv) {
            Some((forbid, pref)) => band_pick(sim, rv, &forbid, &pref, delta, cat),
            None => rv.hell,
        }
    };
    let mv = decide_styled(ctx.sim, ctx.seat, view, pm, &inner.weights, inner.depth, peek, ctx.rng, &opts, delta, &mut policy);
    inner.record(mv);
    mv
}

#[derive(Clone)]
pub struct StyleBot {
    name: &'static str,
    cfg: StyleCfg,
    inner: SearchBot,
    /// Own active of the current stint and whether it has used its setup move this stint.
    stint_mon: usize,
    setup_used: bool,
}

impl StyleBot {
    pub fn new(name: &'static str, cfg: StyleCfg) -> Self {
        StyleBot {
            name,
            cfg,
            inner: SearchBot::new(HELL_WEIGHTS, MUNCH_SINGLES_DEPTH, true, false, MUNCH_SINGLES),
            stint_mon: usize::MAX,
            setup_used: false,
        }
    }
}

impl Bot for StyleBot {
    fn name(&self) -> &'static str {
        self.name
    }

    fn reset(&mut self) {
        self.inner.reset();
        self.stint_mon = usize::MAX;
        self.setup_used = false;
    }

    fn decide(&mut self, ctx: &mut DecisionCtx<'_>) -> Action {
        let view = ctx.singles_view();
        if view.cpu_active != self.stint_mon {
            self.stint_mon = view.cpu_active;
            self.setup_used = false;
        }
        if view.switch_flag != 2 || turn_id(ctx.sim, view.bk) == 0 {
            return self.inner.decide(ctx); // forced replacement / lead pick: plain Hell
        }
        let (seat, cfg, setup_used) = (ctx.seat, self.cfg, self.setup_used);
        let reveal = ctx.peek;
        let setup = setup_lane(&active_words(ctx.sim, seat, view));
        let boosted = cfg.style == Style::Sweeper && stat_sat_score(ctx.sim, seat, view.bk, VCPU, view.cpu_active) > BOOSTED;
        let mut rule = |sim: &mut Sim, rv: &RootValues| {
            let kinds = classify(sim, seat, view, reveal, &rv.rows, setup);
            let has_attack = kinds.iter().any(|k| matches!(k, Kind::Attack { .. }));
            let tooled = match cfg.style {
                Style::Sweeper => setup.is_some() || boosted,
                Style::Brawler => has_attack,
            };
            if !tooled {
                return None;
            }
            let r = |bit: u8| cfg.rules & bit != 0;
            let rows: (Vec<bool>, Vec<Pref>) = kinds
                .iter()
                .map(|k| {
                    let (f, p) = match (cfg.style, *k) {
                        (Style::Sweeper, Kind::Setup) if !setup_used && !boosted && r(1) => (false, (0, Reverse(0))),
                        (Style::Sweeper, Kind::Attack { dmg, .. }) => (false, (1, Reverse(dmg))),
                        (Style::Sweeper, Kind::Switch) => (boosted && r(2), (3, Reverse(0))),
                        (Style::Sweeper, _) => (false, (2, Reverse(0))),
                        (Style::Brawler, Kind::Attack { dmg, priority: true, ko: true }) => (false, (0, Reverse(dmg))),
                        (Style::Brawler, Kind::Attack { dmg, .. }) => (false, (1, Reverse(dmg))),
                        (Style::Brawler, Kind::Setup | Kind::Status) => (false, (2, Reverse(0))),
                        (Style::Brawler, Kind::Rest) => (has_attack && r(1), (3, Reverse(0))),
                        (Style::Brawler, Kind::Switch) => (r(2), (3, Reverse(0))),
                    };
                    // Without the ordering rule every non-setup row ties, so the band keeps Hell's pick.
                    let keep = r(4) || p.0 == 0 && cfg.style == Style::Sweeper;
                    let p = if keep { p } else { (1, Reverse(0)) };
                    (f, p)
                })
                .unzip();
            Some(rows)
        };
        let mv = band_decide(&mut self.inner, ctx, cfg.delta, cfg.cat, &mut rule);
        if setup == Some(mv.move_index as usize) {
            self.setup_used = true;
        }
        Action::Single(mv)
    }
}
