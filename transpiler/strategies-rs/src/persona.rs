//! The persona base: a tolerance band over the PEEKING shipped Hell search.
//!
//! Each free decision runs the shipped search once and keeps every root row's value
//! (`search::decide_styled`). A persona's rule then marks rows forbidden and orders the rest, and
//! [`band_pick`]:
//! 1. drops the forbidden rows. If the shipped pick is forbidden, the better of up to 2 allowed rows
//!    (the best by guidance) within the catastrophe margin `cat` of it becomes the reference; if
//!    neither is, nothing is forbidden this turn;
//! 2. walks the allowed rows in preference order (ties by guidance value) and plays the first one
//!    more preferred than the reference within `delta` of it (at most 3 extra deepens).
//!
//! A pick therefore costs at most `delta` against the shipped pick, or `cat + delta` when the
//! shipped pick is forbidden.
//!
//! Preference is an ordering, not a score blend, so the search cannot absorb it. `delta = 0`
//! plays Hell (up to exact ties). The shipped beam deepens only its top rows; a candidate outside
//! the beam is deepened on demand (only when its guidance value is within max(`delta`, `cat`) of
//! the best), so every value the band compares is a full-depth value.
//!
//! **No dead moves.** A persona never plays a move that changes nothing (`fizzle.rs`) while a live
//! row is within reach: [`band_pick`] forbids a dead pick and picks again under the same
//! preference, and every persona's final pick goes through [`settle`] (the band's pick, the
//! shipped pick on an idle turn, [`plain`] for the turns the persona hands to the plain search),
//! which replaces a dead pick with the best live row. Only the final pick is checked: one fork pair
//! per free decision that plays a move, more only when it is dead.
//!
//! The personas: role orderings (`archetypes.rs`) and multi-turn plans (`plans.rs`).

use std::cmp::Reverse;

use chomp_engine::Enums::MoveClass;

use crate::bot::DecisionCtx;
use crate::fizzle::Dead;
use crate::bots::SearchBot;
use crate::search::{decide_styled, RootValues};
use crate::shared::{build_damage_calc_context, estimate_damage_meta};
use crate::sim::Sim;
use crate::turn_order::{singles_first, First};
use crate::view::{decode_meta, move_slot, BattleView, Mv, Seat, Side, NO_OP_INDEX, SWITCH_MOVE_INDEX, VCPU, VOPP};
use chomp_rt::B256;

/// A persona: a role ordering (`archetypes.rs`) or a set of multi-turn plans (`plans.rs`), played
/// over the search a config names (the persona rows in `config.rs` use the shipped one).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Style {
    Arch(crate::archetypes::Arch),
    Plan(crate::plans::Persona),
}

impl Style {
    /// Every named style (the persona config rows and the `style=` token).
    pub const ALL: [(&'static str, Style); 10] = {
        use crate::archetypes::Arch::*;
        use crate::plans::Persona::*;
        [
            ("sweeper", Style::Arch(Sweeper)),
            ("brawler", Style::Arch(Brawler)),
            ("hexer", Style::Arch(Hexer)),
            ("fortress", Style::Arch(Fortress)),
            ("countdown", Style::Arch(Countdown)),
            ("fieldlord", Style::Arch(FieldLord)),
            ("trickster", Style::Plan(Trickster)),
            ("stormcaller", Style::Plan(Stormcaller)),
            ("clockwork", Style::Plan(Clockwork)),
            ("ramp", Style::Plan(Ramp)),
        ]
    };

    pub fn parse(name: &str) -> Option<Style> {
        Self::ALL.iter().find(|(n, _)| *n == name).map(|(_, s)| *s)
    }

    /// `inner` played in this style.
    pub fn build(self, inner: SearchBot) -> Box<dyn crate::bot::Bot> {
        match self {
            Style::Arch(a) => Box::new(crate::archetypes::ArchBot::new(inner, a)),
            Style::Plan(p) => Box::new(crate::plans::PlanBot::new(inner, p)),
        }
    }

    /// This style over the doubles sparse search, or None where it has none. The orderings carry over
    /// per slot; the plan personas stay singles-only (a Ramp playing only its late Brawler phase was
    /// measured not distinct from the plain search, notes/PERSONAS.md).
    pub fn build_doubles(self) -> Option<Box<dyn crate::bot::Bot>> {
        match self {
            Style::Arch(a) => Some(Box::new(crate::archetypes::DoublesArchBot::new(a))),
            Style::Plan(_) => None,
        }
    }
}

/// Allowed rows deepened to find the best allowed value when the shipped pick is forbidden.
const ALLOWED_PROBES: usize = 2;
/// Extra rows the preference walk may deepen per decision.
const WALK_PROBES: u32 = 3;
/// The catastrophe margin when a pick is forbidden for being dead: the best live row within it of
/// the shipped pick's value replaces it (a dead move's outcome is a rest's, so the rest itself is
/// usually about as good).
pub(crate) const FIZZLE_CAT: f64 = 120.0;

/// What every persona reads about a root row of the CPU's active: its lane / switch target / rest,
/// the move's name, and for a damaging move the deterministic damage estimate against `front` (the
/// mon that will be in front: the peeked switch target when the opponent is switching), whether it
/// knocks `front` out and, for a KO, whether it acts before `opp` (the Engine's turn order).
#[derive(Clone, Copy, Debug, Default)]
pub(crate) struct RowBase {
    pub lane: Option<u8>,
    pub switch_to: Option<usize>,
    pub rest: bool,
    pub name: Option<&'static str>,
    pub attack: Option<i64>,
    pub ko: bool,
    pub first: bool,
}

pub(crate) fn row_bases(sim: &mut Sim, seat: Seat, view: &BattleView, front: usize, opp: Mv, rows: &[Mv]) -> Vec<RowBase> {
    let bk = view.bk;
    let me = view.cpu_active;
    let def_hp = view.p0[front].hp;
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
                        (r.attack, r.ko) = (Some(dmg), dmg >= def_hp);
                        r.first = r.ko && singles_first(sim, seat, bk, *m, opp) == First::Cpu;
                    }
                }
                _ => {}
            }
            r
        })
        .collect()
}

/// [`row_bases`] for one doubles slot: `m` played by `side`'s roster mon `mon`, its damage read
/// against the opposing mon its target nibble names. `first` (a KO that lands before the target
/// acts) compares effective speed: the slot scheduler's priority lock is not modelled here.
pub(crate) fn slot_row_base(sim: &mut Sim, bk: B256, side: u8, mon: usize, m: Mv, slots: &[u32; 4], teams: &[Side; 2]) -> RowBase {
    let obs = Seat { cpu: 1 }; // virtual index == physical side
    let mut r = RowBase::default();
    match m.move_index {
        SWITCH_MOVE_INDEX => r.switch_to = Some(m.extra_data as usize),
        NO_OP_INDEX => r.rest = true,
        i if i < 4 => {
            r.lane = Some(i);
            let Some(slot) = move_slot(sim, obs, bk, side, mon, i as usize) else { return r };
            r.name = crate::roster::move_name_of(slot);
            let meta = decode_meta(sim, obs, bk, side, mon, slot);
            let opp = 1 - side;
            let target = crate::doubles::side_slots(opp).into_iter().find(|&abs| (m.extra_data >> 12) & (1 << abs) != 0);
            let def = target.map(|abs| slots[abs]).filter(|&d| d != crate::doubles::EMPTY_LANE);
            if let (true, Some(def)) = (matches!(meta.moveClass, MoveClass::Physical | MoveClass::Special), def) {
                let def = def as usize;
                let mut ctx = build_damage_calc_context(sim, obs, bk, side, mon, opp, def);
                let dmg = estimate_damage_meta(&mut ctx, &meta);
                let (mine, theirs) = (&teams[side as usize][mon], &teams[opp as usize][def]);
                (r.attack, r.ko) = (Some(dmg), dmg >= theirs.hp);
                r.first = r.ko && mine.speed() > theirs.speed();
            }
        }
        _ => {}
    }
    r
}

/// A row's preference: lower sorts first (more preferred).
pub(crate) type Pref = (u8, Reverse<i64>);

/// The root values a band chooses among: the singles search's rows ([`RootValues`]) or the doubles
/// sparse search's joints ([`crate::doubles::JointValues`]).
pub(crate) trait Band {
    fn guide(&self) -> &[f64];
    fn hell(&self) -> usize;
    fn hell_value(&self) -> f64;
    fn extra(&self) -> u32;
    fn deepen(&mut self, sim: &mut Sim, i: usize, floor: f64) -> f64;
    /// Whether row `i` is dead (`fizzle.rs`), and how: a dead move outranks a dead rest.
    fn dead(&mut self, sim: &mut Sim, i: usize) -> Dead;
    /// Row `i` with its dead slots resting, if that row is on offer.
    fn rested(&mut self, sim: &mut Sim, i: usize) -> Option<usize>;
}

impl Band for RootValues<'_> {
    fn guide(&self) -> &[f64] {
        &self.guide
    }
    fn hell(&self) -> usize {
        self.hell
    }
    fn hell_value(&self) -> f64 {
        RootValues::hell_value(self)
    }
    fn extra(&self) -> u32 {
        self.extra
    }
    fn deepen(&mut self, sim: &mut Sim, i: usize, floor: f64) -> f64 {
        RootValues::deepen(self, sim, i, floor)
    }
    fn dead(&mut self, sim: &mut Sim, i: usize) -> Dead {
        RootValues::dead(self, sim, i)
    }
    fn rested(&mut self, _: &mut Sim, _: usize) -> Option<usize> {
        self.rows.iter().position(|m| *m == Mv::NO_OP)
    }
}

impl Band for crate::doubles::JointValues {
    fn guide(&self) -> &[f64] {
        &self.guide
    }
    fn hell(&self) -> usize {
        self.hell
    }
    fn hell_value(&self) -> f64 {
        crate::doubles::JointValues::hell_value(self)
    }
    fn extra(&self) -> u32 {
        self.extra
    }
    fn deepen(&mut self, sim: &mut Sim, i: usize, floor: f64) -> f64 {
        crate::doubles::JointValues::deepen(self, sim, i, floor)
    }
    fn dead(&mut self, sim: &mut Sim, i: usize) -> Dead {
        crate::doubles::JointValues::dead(self, sim, i)
    }
    fn rested(&mut self, sim: &mut Sim, i: usize) -> Option<usize> {
        crate::doubles::JointValues::rested(self, sim, i)
    }
}

/// The tolerance band (module docs): the chosen row. `pref` is any order (lower = more preferred):
/// a [`Pref`] per singles row, a per-slot pair per doubles joint. A dead pick is forbidden and the
/// band picks again (the catastrophe margin then at least [`FIZZLE_CAT`]); a dead row comes back
/// only when no live row is within the margin.
pub(crate) fn band_pick<B: Band, P: Ord>(sim: &mut Sim, rv: &mut B, forbid: &[bool], pref: &[P], delta: f64, cat: f64) -> usize {
    band_pick_upto(sim, rv, forbid, pref, delta, cat, Dead::Live)
}

/// [`band_pick`] accepting rows dead up to `ok` (a dead rest is acceptable when nothing live is in
/// reach).
#[allow(clippy::too_many_arguments)]
fn band_pick_upto<B: Band, P: Ord>(sim: &mut Sim, rv: &mut B, forbid: &[bool], pref: &[P], delta: f64, cat: f64, ok: Dead) -> usize {
    let mut forbid = forbid.to_vec();
    let mut cat_now = cat;
    loop {
        let i = band_pick_once(sim, rv, &forbid, pref, delta, cat_now);
        if forbid[i] || rv.dead(sim, i) <= ok {
            return i; // acceptable, or the margin lifted every forbid
        }
        forbid[i] = true;
        cat_now = cat.max(FIZZLE_CAT);
    }
}

/// The final pick, live where a live row is within [`FIZZLE_CAT`]: `pick` itself if live, else the
/// shipped pick if live, else the best live row by full-depth value (the band's reference
/// search). `barred` rows (the doubles stall guard's vetoes) are never the replacement. When no
/// live row is within the margin the pick rests its dead slots ([`Band::rested`]).
pub(crate) fn settle<B: Band>(sim: &mut Sim, rv: &mut B, pick: usize, barred: &[bool]) -> usize {
    if rv.dead(sim, pick) == Dead::Live {
        return pick;
    }
    let n = rv.guide().len();
    let mut forbid: Vec<bool> = (0..n).map(|i| barred.get(i).copied().unwrap_or(false)).collect();
    forbid[pick] = true;
    let uniform = vec![0u8; n];
    let got = band_pick(sim, rv, &forbid, &uniform, 0.0, FIZZLE_CAT);
    if got != pick && rv.dead(sim, got) == Dead::Live {
        return got;
    }
    // No live row within the margin. A slot with no live option (every move dead, the rest at the
    // cap) makes every joint it is in dead, so the next best is a row whose only dead part is a
    // rest: the other slot still plays its best live move.
    forbid[pick] = false;
    let got = band_pick_upto(sim, rv, &forbid, &uniform, 0.0, FIZZLE_CAT, Dead::Rest);
    if rv.dead(sim, got) <= Dead::Rest {
        return got;
    }
    // Nothing better than a dead move: rest its slots instead (a rest spends nothing).
    rv.rested(sim, got).unwrap_or(got)
}

fn band_pick_once<B: Band, P: Ord>(sim: &mut Sim, rv: &mut B, forbid: &[bool], pref: &[P], delta: f64, cat: f64) -> usize {
    let n = rv.guide().len();
    let g_best = rv.guide().iter().copied().fold(f64::NEG_INFINITY, f64::max);
    let gate = delta.max(cat);
    let worth = |rv: &B, i: usize| rv.guide()[i] >= g_best - gate;
    let b = rv.hell_value();
    let mut allowed: Vec<bool> = forbid.iter().map(|f| !f).collect();
    let (mut ref_i, mut ref_v) = (rv.hell(), b);
    if !allowed[rv.hell()] {
        let mut order: Vec<usize> = (0..n).filter(|&i| allowed[i] && worth(rv, i)).collect();
        order.sort_by(|&a, &c| rv.guide()[c].total_cmp(&rv.guide()[a]));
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
    order.sort_by(|&a, &c| pref[a].cmp(&pref[c]).then(rv.guide()[c].total_cmp(&rv.guide()[a])));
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
        let before = rv.extra();
        let v = rv.deepen(sim, i, ref_v - delta);
        probes += rv.extra() - before;
        if v > ref_v - delta {
            return i;
        }
    }
    ref_i
}

/// The doubles personas' loop breaker, after the singles search's (`bots.rs`): a position that
/// recurs [`STALL_REPEATS`] times within the last [`STALL_WINDOW`] decisions is a loop, and every
/// joint played there within the window is vetoed (vetoing only the last one lets two no-ops
/// alternate forever). Production ends a stall on the duration timeout, which the human wins.
#[derive(Default)]
pub(crate) struct StallGuard {
    history: Vec<(u64, crate::doubles::Joint)>,
}

const STALL_REPEATS: usize = 3;
const STALL_WINDOW: usize = 12;

impl StallGuard {
    /// The joints vetoed at the current position (and the position, recorded for [`Self::record`]).
    pub(crate) fn vetoes(&mut self, sim: &mut Sim) -> Vec<crate::doubles::Joint> {
        let sig = doubles_sig(sim);
        let window = &self.history[self.history.len().saturating_sub(STALL_WINDOW)..];
        let seen = window.iter().filter(|(s, _)| *s == sig).count();
        let vetoed = if seen >= STALL_REPEATS { window.iter().filter(|(s, _)| *s == sig).map(|(_, j)| *j).collect() } else { Vec::new() };
        self.history.push((sig, (Mv::NO_OP, Mv::NO_OP)));
        vetoed
    }

    pub(crate) fn record(&mut self, joint: crate::doubles::Joint) {
        if let Some(last) = self.history.last_mut() {
            last.1 = joint;
        }
    }
}

/// Cheap doubles position signature: the active lanes, every mon's HP and stamina.
fn doubles_sig(sim: &mut Sim) -> u64 {
    let bk = sim.battle_key;
    let mut h: u64 = 0xcbf2_9ce4_8422_2325;
    let mut mix = |x: i64| {
        h ^= x as u64;
        h = h.wrapping_mul(0x100_0000_01b3);
    };
    for l in crate::doubles::active_slots(sim, bk) {
        mix(l as i64);
    }
    for side in 0..2u8 {
        for m in crate::view::read_team(sim, bk, chomp_rt::U256::from(side), 0, 0).iter() {
            mix(m.hp);
            mix(m.stamina());
        }
    }
    h
}

/// `pick` unless the stall guard vetoed it; then the best other row by full-depth value among the
/// two best by guidance (the pick when every row is vetoed or every probed row reverts). The result
/// is [`settle`]d: a dead joint is replaced by the best live one the guard allows.
pub(crate) fn avoid(sim: &mut Sim, jv: &mut crate::doubles::JointValues, pick: usize, vetoed: &[crate::doubles::Joint]) -> usize {
    let pick = avoid_stall(sim, jv, pick, vetoed);
    let barred: Vec<bool> = jv.rows.iter().map(|r| vetoed.contains(r)).collect();
    settle(sim, jv, pick, &barred)
}

pub(crate) fn avoid_stall(sim: &mut Sim, jv: &mut crate::doubles::JointValues, pick: usize, vetoed: &[crate::doubles::Joint]) -> usize {
    if !vetoed.contains(&jv.rows[pick]) {
        return pick;
    }
    let mut order: Vec<usize> = (0..jv.rows.len()).filter(|&i| !vetoed.contains(&jv.rows[i])).collect();
    order.sort_by(|&a, &c| jv.guide[c].total_cmp(&jv.guide[a]));
    let mut best = (pick, f64::NEG_INFINITY);
    for i in order.into_iter().take(ALLOWED_PROBES) {
        let v = jv.deepen(sim, i, f64::NEG_INFINITY);
        if v > best.1 {
            best = (i, v);
        }
    }
    best.0
}

/// Rows the doubles search adds at most per decision for the personas' own moves.
const EXTRA_ROWS: usize = 4;

/// The doubles persona's own rows: per slot, each of its most preferred allowed moves (by the slot's
/// rule over every legal move) that no candidate joint plays, paired with the shipped pick's move in
/// the other slot, at most [`EXTRA_ROWS`] in all. They come in valued like the guidance pass's rows
/// (abandoned once below the band's reach, `gate` under the best guidance value), so the band
/// deepens one only when it would play it.
pub(crate) fn extend_rows(sim: &mut Sim, jv: &mut crate::doubles::JointValues, slot_rule: &[Vec<(Mv, (bool, Pref))>; 2], gate: f64) {
    let hell = jv.rows[jv.hell];
    let floor = jv.guide.iter().copied().fold(f64::NEG_INFINITY, f64::max) - gate;
    let mut added = 0;
    for (s, rule) in slot_rule.iter().enumerate() {
        let Some(best) = rule.iter().filter(|(_, (f, _))| !f).map(|(_, (_, p))| *p).min() else { continue };
        for &(m, (forbid, p)) in rule {
            if forbid || p != best || jv.rows.iter().any(|r| (if s == 0 { r.0 } else { r.1 }) == m) {
                continue;
            }
            let other = if s == 0 { hell.1 } else { hell.0 };
            if m.move_index == SWITCH_MOVE_INDEX && other.move_index == SWITCH_MOVE_INDEX && m.extra_data == other.extra_data {
                continue; // both slots would send in the same mon
            }
            if added == EXTRA_ROWS {
                return;
            }
            added += 1;
            jv.add_row(sim, if s == 0 { (m, other) } else { (other, m) }, floor);
        }
    }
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
        let pick = match rule(sim, rv) {
            Some((forbid, pref)) => band_pick(sim, rv, &forbid, &pref, delta, cat),
            None => rv.hell,
        };
        settle(sim, rv, pick, &[])
    };
    let mv = decide_styled(ctx.sim, ctx.seat, view, pm, &crate::evaluator::HELL_WEIGHTS, inner.depth, peek, ctx.rng, &opts, delta, &mut policy);
    inner.record(mv);
    mv
}

/// Whether the decision is free: both sides act, past the lead pick.
pub(crate) fn free(ctx: &mut DecisionCtx<'_>) -> bool {
    let view = ctx.singles_view();
    view.switch_flag == 2 && crate::view::turn_id(ctx.sim, view.bk) > 0
}

/// The plain shipped search for a persona (a turn its rule leaves alone): exactly
/// `SearchBot::decide`, except that on a free decision a dead pick is replaced by the best live
/// row ([`settle`] over the same root, which is the shipped search's own: no wider pass, no second
/// search). The check costs one fork pair when the pick is a move.
pub(crate) fn plain(inner: &mut SearchBot, ctx: &mut DecisionCtx<'_>) -> crate::bot::Action {
    if !free(ctx) {
        return crate::bot::Bot::decide(inner, ctx);
    }
    let view = ctx.singles_view();
    let (pm, peek, opts) = inner.prepare(ctx);
    let w = &crate::evaluator::HELL_WEIGHTS;
    let mut policy = |sim: &mut Sim, rv: &mut RootValues| -> usize { settle(sim, rv, rv.hell, &[]) };
    let mv = decide_styled(ctx.sim, ctx.seat, view, pm, w, inner.depth, peek, ctx.rng, &opts, 0.0, &mut policy);
    inner.record(mv);
    crate::bot::Action::Single(mv)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Rows with fixed values (deepening returns the guidance value), dead flags and a rest row.
    struct Rows {
        guide: Vec<f64>,
        dead: Vec<bool>,
        rest: Option<usize>,
    }

    impl Band for Rows {
        fn guide(&self) -> &[f64] {
            &self.guide
        }
        fn hell(&self) -> usize {
            0
        }
        fn hell_value(&self) -> f64 {
            self.guide[0]
        }
        fn extra(&self) -> u32 {
            0
        }
        fn deepen(&mut self, _: &mut Sim, i: usize, _: f64) -> f64 {
            self.guide[i]
        }
        fn dead(&mut self, _: &mut Sim, i: usize) -> Dead {
            match (self.dead[i], Some(i) == self.rest) {
                (false, _) => Dead::Live,
                (true, true) => Dead::Rest,
                (true, false) => Dead::Move,
            }
        }
        fn rested(&mut self, _: &mut Sim, _: usize) -> Option<usize> {
            self.rest
        }
    }

    fn sim() -> Sim {
        let roster = crate::roster::load_roster(&crate::cli::chomp_root());
        let ids: Vec<u32> = roster.mons.iter().take(4).map(|m| m.id).collect();
        let team = crate::draft::team(&roster, &ids);
        let book = crate::roster::address_book();
        Sim::new(crate::bot::BattleMode::Singles, [team.clone(), team], [ids.clone(), ids], &book, crate::sim::Field::None)
    }

    /// A dead pick gives way to the best live row within the margin; with none (every option dead,
    /// or the live ones far worse), the dead slots rest instead, and the pick is always some row.
    #[test]
    fn settle_rests_when_every_option_is_dead() {
        let mut sim = sim();
        // Shipped pick dead, a live row within the margin: play it.
        let mut rows = Rows { guide: vec![10.0, 9.0, 5.0], dead: vec![true, false, true], rest: Some(2) };
        assert_eq!(settle(&mut sim, &mut rows, 0, &[]), 1);
        // Every row dead: the rest.
        let mut rows = Rows { guide: vec![10.0, 9.0, 5.0], dead: vec![true, true, true], rest: Some(2) };
        assert_eq!(settle(&mut sim, &mut rows, 0, &[]), 2);
        // The only live row is far outside the margin: the rest.
        let mut rows = Rows { guide: vec![10.0, -500.0, 9.0], dead: vec![true, false, true], rest: Some(2) };
        assert_eq!(settle(&mut sim, &mut rows, 0, &[]), 2);
        // No rest on offer: the dead pick itself.
        let mut rows = Rows { guide: vec![10.0, 9.0], dead: vec![true, true], rest: None };
        assert_eq!(settle(&mut sim, &mut rows, 0, &[]), 0);
    }
}
