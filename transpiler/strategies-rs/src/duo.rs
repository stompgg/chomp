//! Doubles-native personas: joint rules over the doubles sparse search's root
//! ([`crate::doubles::JointValues`]), through the same tolerance band as every persona
//! (`persona.rs`). Each rule reads both own slots at once, and the rows the shipped candidate
//! generator never offers (opponent-slot status, ally support, second switches) come in through
//! [`extend_joints`]. Leads and forced switches play the plain search (the Opener mixes its leads),
//! and a rule that finds nothing to prefer plays the search's pick.
//!
//! * Splitter: the two attacks go to different targets, keeping both opponents under threat.
//! * Bodyguard: the hurt slot guards, heals or leaves while its partner hits (or debuffs) the
//!   opposing mon that threatens it most, or supports it directly (Sanctify, Gilded Recovery).
//! * Rotation: switches (and pivots) into mons that fix a lane's matchup, two at once when both do.
//! * Tempo: plays the turn order: Time Flip when its side is slower, priority (or, under a flip,
//!   anti-priority) moves, and KOs that land before the target acts.
//! * Opener: mixes its lead pair among the near-best, then hits hardest on turns 1-3.
//! * Improviser: avoids what each slot played in its last few turns, within the band.
//! * Stacker: one slot stacks stat boosts while its partner hits or debuffs that slot's biggest
//!   threat, then the stacked slot sweeps.
//! * Late Bloomer: attrition first (guard when hurt, status the unstatused, rest when spent), then
//!   from a set turn a boost and a sweep.

use std::cmp::Reverse;
use std::collections::HashMap;

use chomp_engine::Enums::MoveClass;
use chomp_rt::{B256, U256};

use crate::bot::{Action, Bot, DecisionCtx};
use crate::doubles::{active_slots, side_ko_bitmap, side_slots, slot_options, sparse_styled, JointValues, EMPTY_LANE};
use crate::persona::{band_pick, slot_row_base, Pref, RowBase};
use crate::plans::{roles_of, Role};
use crate::roster::addr_of;
use crate::shared::{build_damage_calc_context, estimate_damage_meta};
use crate::sim::Sim;
use crate::view::{decode_meta, move_slot, turn_id, Mv, Seat, Side, SWITCH_MOVE_INDEX};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Duo {
    Splitter,
    Bodyguard,
    Rotation,
    Tempo,
    Opener,
    /// Penalises a slot repeating any of its last `n` actions.
    Improviser(u8),
    /// Prefers each slot's next move lane after its last one (cyclic), then any fresh action, within
    /// a band of this width.
    Cycler(u8),
    /// Stacks this many boosts before sweeping; with `true`, the partner joins the sweep's target;
    /// within a band of this width.
    Stacker(u8, bool, u8),
    /// Switches from attrition to cash-out at this turn; with `true`, the cash-out finishes the
    /// weakest opponent first.
    LateBloomer(u8, bool),
}

impl Duo {
    pub fn parse(name: &str) -> Option<Duo> {
        crate::config::CONFIGS.iter().find_map(|(n, p)| match p {
            crate::config::Policy::DoublesDuo(d) if *n == name => Some(*d),
            _ => None,
        })
    }

    /// The team-set score for a persona whose rule needs specific pieces (`--team set:NAME`): how
    /// many of them a team's loadouts carry, 0 when it cannot play its rule at all.
    pub fn set_score(self) -> Option<impl Fn(&[crate::plans::Lanes]) -> usize> {
        fn count(t: &[crate::plans::Lanes], pred: &dyn Fn(&str) -> bool) -> usize {
            t.iter().flat_map(|l| l.iter().flatten()).filter(|n| pred(n)).count()
        }
        let score: Option<SetScore> = match self {
            // Time Flip, plus as many priority moves as fit.
            Duo::Tempo => Some(Box::new(move |t| if count(t, &|n| n == "Time Flip") > 0 { 1 + count(t, &|n| PRIORITY_MOVES.contains(&n)) } else { 0 })),
            Duo::Bodyguard => Some(Box::new(move |t| count(t, &|n| ["Sanctify", "Gilded Recovery", "Big Bellow"].contains(&n)))),
            // A repeatable stat boost, plus as many guards and debuffs as fit.
            Duo::Stacker(..) => Some(Box::new(move |t| {
                if count(t, &|n| STACK_MOVES.contains(&n)) > 0 { 1 + count(t, &|n| roles_of(n).any(|r| matches!(r, Role::Guard | Role::Debuff))) } else { 0 }
            })),
            _ => None,
        };
        score
    }

    /// (delta, cat), as for the orderings.
    fn band(self) -> (f64, f64) {
        match self {
            Duo::Splitter | Duo::Tempo | Duo::Opener => (20.0, 120.0),
            Duo::Improviser(_) => (30.0, 120.0),
            Duo::Cycler(w) | Duo::Stacker(_, _, w) => (w as f64, 120.0),
            _ => (40.0, 120.0),
        }
    }
}

/// A joint and the rule's (forbid, preference) for it.
type Rated = ((Mv, Mv), (bool, Pref));
type SetScore = Box<dyn Fn(&[crate::plans::Lanes]) -> usize>;

/// Moves above the default priority (`moves.csv` Priority > 0), for the Tempo team set.
const PRIORITY_MOVES: [&str; 5] = ["Eternal Grudge", "Mega Star Blast", "Old Vengeance", "Sneak Attack", "Holy Molt"];

/// Lead pairs the Opener mixes among: within this of the best lead's maximin value.
const OPENER_LEAD_BAND: f64 = 30.0;
/// The Opener's aggressive turns.
const OPENER_TURNS: u64 = 3;
/// A lane's matchup must improve by this much for a switch to re-shape it (Rotation).
const ROTATE_GAIN: f64 = 0.25;
/// Below this HP share a slot is the Bodyguard's ward.
const WARD_HP: f64 = 0.6;
/// The Engine's default move priority (`DEFAULT_PRIORITY`).
const DEFAULT_PRIORITY: u32 = 3;
/// Joint rows added per decision for the rule's own joints.
const EXTRA_JOINTS: usize = 4;
/// Stat boosts a mon can stack (repeatable, or a level the mon keeps raising).
const STACK_MOVES: [&str; 5] = ["Triple Think", "Deadlift", "Get Slippery", "Loop", "Initialize"];
/// Below this HP share the Stacker stops stacking and sweeps.
const STACK_HP: f64 = 0.5;
/// What a slot played: (its mon, move lane / switch / rest).
type Key = (u32, u8);
const NEUTRAL: Pref = (9, Reverse(0));

/// What a rule reads about one slot's submission.
#[derive(Clone, Copy, Debug, Default)]
struct Read {
    base: RowBase,
    /// The opposing absolute slot an attack aims at, and that mon's HP.
    target: Option<usize>,
    priority: u32,
    damaging: bool,
    guard: bool,
    debuff: bool,
    pivot: bool,
    time_flip: bool,
    /// A self-mon payload naming this own mon (Sanctify, Gilded Recovery).
    names_own: Option<usize>,
    key: Key,
    status_chance: u32,
    setup: bool,
    stack: bool,
}

/// The decision's board, own-side view.
struct Board {
    side: u8,
    slots: [u32; 4],
    teams: [Side; 2],
    /// Own slot -> its mon, when standing.
    mine: [Option<usize>; 2],
    /// Opposing absolute slot -> its mon, when standing.
    theirs: [Option<(usize, usize)>; 2],
    opp_status: [u8; 2],
    time_flip: bool,
    turn: u64,
}

impl Board {
    fn read(sim: &mut Sim, bk: B256, side: u8) -> Board {
        let slots = active_slots(sim, bk);
        let ko = [side_ko_bitmap(sim, bk, 0), side_ko_bitmap(sim, bk, 1)];
        let teams = [0u8, 1].map(|p| crate::view::read_team(sim, bk, U256::from(p), ko[p as usize], 0));
        let live = |abs: usize| slots[abs] != EMPTY_LANE && ko[abs >> 1] & (1 << slots[abs]) == 0;
        let mine = side_slots(side).map(|a| live(a).then_some(slots[a] as usize));
        let theirs = side_slots(1 - side).map(|a| live(a).then_some((a, slots[a] as usize)));
        let sk = sim.storage_key(bk);
        let (effects, _) = chomp_engine::Engine::_getEffectsForTarget(&mut sim.world, sk, U256::from(2u64), U256::from(2u64));
        let tf = addr_of("TimeFlip");
        let obs = Seat { cpu: 1 };
        let opp_status = theirs.map(|t| t.map_or(0, |(_, m)| crate::view::mon_status_class(sim, obs, bk, 1 - side, m)));
        Board { side, slots, teams, mine, theirs, opp_status, time_flip: effects.iter().any(|e| e.effect == tf), turn: turn_id(sim, bk) }
    }

    fn own(&self, mon: usize) -> &crate::view::MonSnap {
        &self.teams[self.side as usize][mon]
    }

    fn opp(&self, mon: usize) -> &crate::view::MonSnap {
        &self.teams[1 - self.side as usize][mon]
    }

    /// The opposing slot index (0 / 1) holding absolute slot `abs`.
    fn opp_index(&self, abs: usize) -> Option<usize> {
        self.theirs.iter().position(|t| t.is_some_and(|(a, _)| a == abs))
    }

    fn opp_statused(&self, abs: usize) -> bool {
        self.opp_index(abs).is_some_and(|i| crate::view::is_statused(self.opp_status[i]))
    }
}

fn frac(hp: i64, max: i64) -> f64 {
    hp.max(0) as f64 / max.max(1) as f64
}

/// The most damage `att` (on `att_side`) estimates against `def`, over its quoted moves.
pub(crate) fn best_damage(sim: &mut Sim, bk: B256, att_side: u8, att: usize, def: usize) -> i64 {
    let obs = Seat { cpu: 1 };
    let mut best = 0;
    for lane in 0..4 {
        let Some(w) = move_slot(sim, obs, bk, att_side, att, lane) else { continue };
        let meta = decode_meta(sim, obs, bk, att_side, att, w);
        if matches!(meta.moveClass, MoveClass::Physical | MoveClass::Special) && meta.basePower > 0 {
            let mut ctx = build_damage_calc_context(sim, obs, bk, att_side, att, 1 - att_side, def);
            best = best.max(estimate_damage_meta(&mut ctx, &meta));
        }
    }
    best
}

/// A mon's matchup in a lane against the standing opponents: the best share of an opponent's HP it
/// takes in a turn, minus the best share of its own an opponent takes.
fn matchup(sim: &mut Sim, bk: B256, b: &Board, mon: usize) -> f64 {
    let me = b.own(mon);
    let mut out: f64 = 0.0;
    let mut inc: f64 = 0.0;
    for (_, o) in b.theirs.iter().flatten() {
        let them = b.opp(*o);
        out = out.max(best_damage(sim, bk, b.side, mon, *o) as f64 / them.hp.max(1) as f64);
        inc = inc.max(best_damage(sim, bk, 1 - b.side, *o, mon) as f64 / me.hp.max(1) as f64);
    }
    out.min(1.0) - inc.min(1.0)
}

fn read_move(sim: &mut Sim, bk: B256, b: &Board, s: usize, m: Mv) -> Read {
    let Some(me) = b.mine[s] else { return Read::default() };
    let base = slot_row_base(sim, bk, b.side, me, m, &b.slots, &b.teams);
    let mut r = Read { base, key: (me as u32, m.move_index), ..Default::default() };
    if m.move_index < 4 {
        let obs = Seat { cpu: 1 };
        if let Some(w) = move_slot(sim, obs, bk, b.side, me, m.move_index as usize) {
            let meta = decode_meta(sim, obs, bk, b.side, me, w);
            r.priority = meta.priority;
            r.damaging = matches!(meta.moveClass, MoveClass::Physical | MoveClass::Special);
        }
        r.target = side_slots(1 - b.side).into_iter().find(|&a| (m.extra_data >> 12) & (1 << a) != 0 && b.opp_index(a).is_some());
        if let Some(n) = base.name {
            for x in roles_of(n) {
                match x {
                    Role::Guard => r.guard = true,
                    Role::Debuff => r.debuff = true,
                    Role::SelfPivot => r.pivot = true,
                    Role::Status(_, c) => r.status_chance += c as u32,
                    Role::Setup => r.setup = true,
                    _ => {}
                }
            }
            r.time_flip = n == "Time Flip";
            r.stack = STACK_MOVES.contains(&n);
        }
        if m.extra_data >> 12 == 0 && r.guard {
            let i = (m.extra_data & 0xfff) as usize;
            r.names_own = (i < b.teams[b.side as usize].len()).then_some(i);
        }
    }
    r
}

/// Acts before the opposing target (assumed on default priority): priority first, mirrored under
/// Time Flip, then speed (slower first under the flip).
fn acts_first(b: &Board, me: usize, r: &Read, target: usize) -> bool {
    let (mine, theirs) = (b.own(me).speed(), b.opp(target).speed());
    let (p, q) = if b.time_flip { (DEFAULT_PRIORITY, r.priority) } else { (r.priority, DEFAULT_PRIORITY) };
    p > q || (p == q && if b.time_flip { mine < theirs } else { mine > theirs })
}

/// Per-decision facts a rule needs beyond the board.
struct Facts {
    /// Bodyguard: the ward's own slot, and the opposing absolute slot that threatens it most.
    ward: Option<(usize, Option<usize>)>,
    /// Rotation: the matchup gain of each own slot's switch targets.
    gains: [HashMap<u16, f64>; 2],
    /// Rotation: each own slot's best switch gain (what a pivot move buys).
    best_gain: [f64; 2],
    /// Tempo: own actives slower than the opposing ones (summed speed).
    slower: bool,
    /// Improviser: each own slot's recent actions, most recent last.
    recent: [Vec<Key>; 2],
    /// Stacker: the stacking slot, its boosts this stint, and the opposing slot threatening it most.
    stacker: Option<(usize, u8, Option<usize>)>,
    /// Cycler: each own slot's next affordable lane after the one it last played.
    next_lane: [u8; 2],
}

fn facts(sim: &mut Sim, bk: B256, b: &Board, duo: Duo, opts: &[Vec<Mv>; 2], mem: &Memory) -> Facts {
    let mut f = Facts {
        ward: None, gains: [HashMap::new(), HashMap::new()], best_gain: [0.0; 2], slower: false,
        recent: mem.recent.clone(), stacker: None, next_lane: [u8::MAX; 2],
    };
    if matches!(duo, Duo::Cycler(_)) {
        for s in 0..2 {
            let (Some(me), Some(&last)) = (b.mine[s], mem.recent[s].last()) else { continue };
            if last.0 != me as u32 || last.1 >= 4 {
                continue;
            }
            let lanes: Vec<u8> = opts[s].iter().filter(|m| m.move_index < 4).map(|m| m.move_index).collect();
            f.next_lane[s] = (1..=4).map(|d| (last.1 + d) % 4).find(|l| lanes.contains(l)).unwrap_or(u8::MAX);
        }
    }
    match duo {
        Duo::Bodyguard => {
            let hurt = (0..2).filter_map(|s| b.mine[s].map(|m| (s, frac(b.own(m).hp, b.own(m).max_hp)))).filter(|&(_, h)| h < WARD_HP);
            if let Some((s, _)) = hurt.min_by(|x, y| x.1.total_cmp(&y.1)) {
                let ward = b.mine[s].unwrap();
                let threat = b.theirs.iter().flatten().map(|&(a, o)| (a, best_damage(sim, bk, 1 - b.side, o, ward))).max_by_key(|&(_, d)| d).map(|(a, _)| a);
                f.ward = Some((s, threat));
            }
        }
        Duo::Rotation => {
            for (s, opt) in opts.iter().enumerate() {
                let Some(cur) = b.mine[s] else { continue };
                let now = matchup(sim, bk, b, cur);
                for m in opt.iter().filter(|m| m.move_index == SWITCH_MOVE_INDEX) {
                    let g = matchup(sim, bk, b, m.extra_data as usize) - now;
                    f.gains[s].insert(m.extra_data, g);
                    f.best_gain[s] = f.best_gain[s].max(g);
                }
            }
        }
        Duo::Tempo => {
            let own: i64 = b.mine.iter().flatten().map(|&m| b.own(m).speed()).sum();
            let opp: i64 = b.theirs.iter().flatten().map(|&(_, o)| b.opp(o).speed()).sum();
            f.slower = b.mine.iter().flatten().count() == 2 && b.theirs.iter().flatten().count() == 2 && own < opp;
        }
        Duo::Stacker(..) => {
            // The slot whose mon can stack (an affordable boost among its options), the healthier
            // one when both can.
            let obs = Seat { cpu: 1 };
            let can = |sim: &mut Sim, s: usize| {
                let Some(me) = b.mine[s] else { return false };
                opts[s].iter().filter(|m| m.move_index < 4).any(|m| {
                    move_slot(sim, obs, bk, b.side, me, m.move_index as usize).and_then(crate::roster::move_name_of).is_some_and(|n| STACK_MOVES.contains(&n))
                })
            };
            let hp = |s: usize| b.mine[s].map_or(0.0, |m| frac(b.own(m).hp, b.own(m).max_hp));
            let pick = (0..2).filter(|&s| can(sim, s)).max_by(|&x, &y| hp(x).total_cmp(&hp(y)));
            if let Some(s) = pick {
                let me = b.mine[s].unwrap();
                let threat = b.theirs.iter().flatten().map(|&(a, o)| (a, best_damage(sim, bk, 1 - b.side, o, me))).max_by_key(|&(_, d)| d).map(|(a, _)| a);
                let stacks = if mem.stint[s].0 == me as u32 { mem.stint[s].1 } else { 0 };
                f.stacker = Some((s, stacks, threat));
            }
        }
        _ => {}
    }
    f
}

/// One slot's preference, for the rules that rank slots separately (Tempo, Opener's turns).
fn slot_pref(duo: Duo, b: &Board, f: &Facts, s: usize, r: &Read) -> Pref {
    let Some(me) = b.mine[s] else { return NEUTRAL };
    match duo {
        Duo::Tempo => {
            if r.time_flip && (f.slower != b.time_flip) {
                return (0, Reverse(0)); // flip to the side's favour (or flip back)
            }
            let edge = if b.time_flip { r.priority < DEFAULT_PRIORITY } else { r.priority > DEFAULT_PRIORITY };
            match (r.base.attack, r.target) {
                (Some(dmg), Some(t)) if r.base.ko && acts_first(b, me, r, b.slots[t] as usize) => (0, Reverse(dmg)),
                (Some(dmg), Some(_)) if edge => (1, Reverse(dmg)),
                _ => NEUTRAL,
            }
        }
        Duo::LateBloomer(turn, finish) => {
            let mine = b.own(me);
            let hurt = frac(mine.hp, mine.max_hp) < 0.7;
            if b.turn < turn as u64 {
                // Attrition: guard when hurt, status the unstatused, rest when spent; attack last.
                let fresh_target = r.target.is_some_and(|t| !b.opp_statused(t));
                if r.guard && hurt {
                    (0, Reverse(0))
                } else if r.status_chance > 0 && fresh_target && r.base.attack.is_none() {
                    (0, Reverse(r.status_chance as i64))
                } else if r.base.rest && mine.stamina() <= 1 {
                    (0, Reverse(0))
                } else if r.base.attack.is_some() {
                    (2, Reverse(0))
                } else {
                    (1, Reverse(0))
                }
            } else {
                // Cash-out: a boost first while unboosted, then KOs and damage (with `finish`, on the
                // opponent with the least HP share left first).
                let weakest = b.theirs.iter().flatten().min_by(|x, y| {
                    let f = |m: usize| frac(b.opp(m).hp, b.opp(m).max_hp);
                    f(x.1).total_cmp(&f(y.1))
                });
                let on_weakest = r.target.is_some() && r.target == weakest.map(|w| w.0);
                match r.base {
                    _ if (r.stack || r.setup) && mine.stat_sat_score() <= 0.05 => (0, Reverse(0)),
                    RowBase { attack: Some(dmg), ko: true, .. } => (0, Reverse(dmg)),
                    RowBase { attack: Some(dmg), .. } if finish && on_weakest => (1, Reverse(dmg)),
                    RowBase { attack: Some(dmg), .. } => (if finish { 2 } else { 1 }, Reverse(dmg)),
                    _ => (3, Reverse(0)),
                }
            }
        }
        Duo::Opener => match r.base {
            RowBase { attack: Some(dmg), ko: true, .. } => (0, Reverse(dmg)),
            RowBase { attack: Some(dmg), .. } => (1, Reverse(dmg)),
            RowBase { rest: true, .. } => (3, Reverse(0)),
            _ => (2, Reverse(0)),
        },
        _ => NEUTRAL,
    }
}

/// The rule: a joint's (forbid, preference). Lower is more preferred; [`NEUTRAL`] where the rule
/// has nothing to say.
fn rate(duo: Duo, b: &Board, f: &Facts, a: &Read, c: &Read) -> (bool, Pref) {
    let pair = |x: Pref, y: Pref| if x <= y { x } else { y };
    match duo {
        Duo::Splitter => match (a.base.attack, a.target, c.base.attack, c.target) {
            (Some(x), Some(t), Some(y), Some(u)) if t != u => {
                let share = |d: i64, abs: usize| (1000 * d / b.opp(b.slots[abs] as usize).max_hp.max(1)).min(1000);
                (false, (0, Reverse(share(x, t).min(share(y, u)))))
            }
            _ => (false, NEUTRAL),
        },
        Duo::Bodyguard => {
            let Some((w, threat)) = f.ward else { return (false, NEUTRAL) };
            let (ward, guard) = if w == 0 { (a, c) } else { (c, a) };
            let ward_mon = b.mine[w];
            let covers = ward.guard || ward.base.switch_to.is_some() || ward.pivot;
            let shields = guard.names_own.is_some() && guard.names_own == ward_mon
                || (guard.debuff && guard.target.is_some() && guard.target == threat)
                || (guard.base.attack.is_some() && guard.target.is_some() && guard.target == threat);
            match (covers, shields) {
                (true, true) => (false, (0, Reverse(guard.base.attack.unwrap_or(0)))),
                (_, true) => (false, (1, Reverse(guard.base.attack.unwrap_or(0)))),
                _ => (false, NEUTRAL),
            }
        }
        Duo::Rotation => {
            let gain = |s: usize, r: &Read| match r.base.switch_to {
                Some(t) => f.gains[s].get(&(t as u16)).copied().unwrap_or(0.0),
                None if r.pivot => f.best_gain[s],
                None => 0.0,
            };
            let (ga, gc) = (gain(0, a), gain(1, c));
            let good = |g: f64| g >= ROTATE_GAIN;
            let score = (1000.0 * (ga.max(0.0) + gc.max(0.0))) as i64;
            match (good(ga), good(gc)) {
                (true, true) => (false, (0, Reverse(score))),
                (true, false) if c.base.attack.is_some() => (false, (1, Reverse(score))),
                (false, true) if a.base.attack.is_some() => (false, (1, Reverse(score))),
                (true, _) | (_, true) => (false, (2, Reverse(score))),
                _ => (false, NEUTRAL),
            }
        }
        Duo::Tempo | Duo::Opener | Duo::LateBloomer(..) => (false, pair(slot_pref(duo, b, f, 0, a), slot_pref(duo, b, f, 1, c))),
        Duo::Cycler(_) => {
            // Rank per slot: 0 its next lane after the last one it played (moves only, same mon),
            // 1 anything it did not just play, 2 a repeat.
            let rank = |s: usize, r: &Read| -> u8 {
                let Some(&last) = f.recent[s].last() else { return 1 };
                if last == r.key {
                    2
                } else if last.0 == r.key.0 && last.1 < 4 && r.key.1 < 4 && r.key.1 == f.next_lane[s] {
                    0
                } else {
                    1
                }
            };
            (false, (rank(0, a) + rank(1, c), Reverse(0)))
        }
        Duo::Improviser(n) => {
            // How many of its last `n` actions each slot would repeat.
            let seen = |s: usize, r: &Read| f.recent[s].iter().rev().take(n as usize).filter(|k| **k == r.key).count() as u8;
            (false, (seen(0, a) + seen(1, c), Reverse(0)))
        }
        Duo::Stacker(target, focus, _) => {
            let Some((s, stacks, threat)) = f.stacker else { return (false, NEUTRAL) };
            let (st, partner) = if s == 0 { (a, c) } else { (c, a) };
            let hp = b.mine[s].map_or(0.0, |m| frac(b.own(m).hp, b.own(m).max_hp));
            if stacks < target && hp >= STACK_HP {
                let shields = (partner.base.attack.is_some() || partner.debuff) && partner.target.is_some() && partner.target == threat
                    || partner.guard && partner.names_own == b.mine[s];
                match (st.stack, shields) {
                    (true, true) => (false, (0, Reverse(partner.base.attack.unwrap_or(0)))),
                    (true, false) => (false, (1, Reverse(partner.base.attack.unwrap_or(0)))),
                    _ => (false, NEUTRAL),
                }
            } else {
                let joined = !focus || (partner.base.attack.is_some() && partner.target.is_some() && partner.target == st.target);
                match st.base {
                    RowBase { attack: Some(dmg), ko: true, .. } => (false, (0, Reverse(dmg))),
                    RowBase { attack: Some(dmg), .. } if joined => (false, (1, Reverse(dmg))),
                    RowBase { attack: Some(dmg), .. } => (false, (2, Reverse(dmg))),
                    _ => (false, NEUTRAL),
                }
            }
        }
    }
}

/// The rule's own joints the search does not hold: the most preferred allowed joints over every
/// legal pair of slot submissions, at most [`EXTRA_JOINTS`], added through
/// [`JointValues::add_row`] with guidance gated at the band's reach.
fn extend_joints(sim: &mut Sim, jv: &mut JointValues, rated: &[Rated], gate: f64) {
    let Some(best) = rated.iter().filter(|(_, (f, p))| !f && *p < NEUTRAL).map(|(_, (_, p))| p.0).min() else { return };
    let mut want: Vec<&Rated> = rated.iter().filter(|(j, (f, p))| !f && p.0 == best && !jv.rows.contains(j)).collect();
    want.sort_by_key(|(_, (_, p))| *p);
    let floor = jv.guide.iter().copied().fold(f64::NEG_INFINITY, f64::max) - gate;
    for (j, _) in want.into_iter().take(EXTRA_JOINTS) {
        jv.add_row(sim, *j, floor);
    }
}

/// What a duo rule remembers across turns: each own slot's recent actions (Improviser) and its
/// stint's mon and boosts (Stacker).
#[derive(Clone, Default)]
struct Memory {
    recent: [Vec<Key>; 2],
    stint: [(u32, u8); 2],
}

/// Recent actions kept per slot.
const RECENT: usize = 4;

/// A doubles-native persona over doubles-sparse-shipped.
pub struct DuoBot {
    duo: Duo,
    bitmap: u32,
    stall: crate::persona::StallGuard,
    mem: Memory,
}

impl DuoBot {
    pub fn new(duo: Duo) -> Self {
        DuoBot { duo, bitmap: 0, stall: Default::default(), mem: Memory { recent: [Vec::new(), Vec::new()], stint: [(u32::MAX, 0); 2] } }
    }

    /// Book a normal turn's picks: each slot's action, and a boost into its stint.
    fn remember(&mut self, sim: &mut Sim, bk: B256, side: u8, picks: [Mv; 2]) {
        let slots = active_slots(sim, bk);
        let obs = Seat { cpu: 1 };
        for (s, m) in picks.into_iter().enumerate() {
            let mon = slots[side_slots(side)[s]];
            if mon == EMPTY_LANE {
                continue;
            }
            let r = &mut self.mem.recent[s];
            r.push((mon, m.move_index));
            if r.len() > RECENT {
                r.remove(0);
            }
            if self.mem.stint[s].0 != mon {
                self.mem.stint[s] = (mon, 0);
            }
            let boost = m.move_index < 4
                && move_slot(sim, obs, bk, side, mon as usize, m.move_index as usize).and_then(crate::roster::move_name_of).is_some_and(|n| STACK_MOVES.contains(&n));
            if boost {
                self.mem.stint[s].1 = self.mem.stint[s].1.saturating_add(1);
            }
        }
    }
}

impl Bot for DuoBot {
    fn decide(&mut self, ctx: &mut DecisionCtx<'_>) -> Action {
        let (sim, seat) = (&mut *ctx.sim, ctx.seat);
        let (bk, side, duo) = (sim.battle_key, seat.cpu, self.duo);
        if duo == Duo::Opener && turn_id(sim, bk) == 0 {
            let leads = crate::doubles::lead_values(sim, bk, side, OPENER_LEAD_BAND);
            let best = leads.iter().map(|(_, v)| *v).fold(f64::NEG_INFINITY, f64::max);
            let near: Vec<_> = leads.iter().filter(|(_, v)| *v >= best - OPENER_LEAD_BAND).map(|(j, _)| *j).collect();
            let pick = crate::view::pick_uniform(near.len(), ctx.rng).map_or(leads[0].0, |i| near[i]);
            self.bitmap = 0;
            return Action::Slots([pick.0, pick.1]);
        }
        let (delta, cat) = duo.band();
        let bitmap = self.bitmap;
        let mem = self.mem.clone();
        let normal = turn_id(sim, bk) > 0 && chomp_engine::Engine::getBattleContext(&mut sim.world, bk).playerSwitchForTurnFlag == 2;
        let rule = |sim: &mut Sim, jv: &mut JointValues| -> usize {
            let b = Board::read(sim, bk, side);
            if duo == Duo::Opener && b.turn > OPENER_TURNS {
                return jv.hell;
            }
            let opts = [0, 1].map(|s| slot_options(sim, bk, side, side_slots(side)[s], bitmap));
            let f = facts(sim, bk, &b, duo, &opts, &mem);
            let mut reads: [HashMap<Mv, Read>; 2] = [HashMap::new(), HashMap::new()];
            let mut read = |sim: &mut Sim, s: usize, m: Mv| *reads[s].entry(m).or_insert_with(|| read_move(sim, bk, &b, s, m));
            let mut rated: Vec<Rated> = Vec::new();
            let (o0, o1) = (&opts[0], &opts[1]);
            for &x in o0 {
                for &y in o1 {
                    if x.move_index == SWITCH_MOVE_INDEX && y.move_index == SWITCH_MOVE_INDEX && x.extra_data == y.extra_data {
                        continue;
                    }
                    let (ra, rc) = (read(sim, 0, x), read(sim, 1, y));
                    rated.push(((x, y), rate(duo, &b, &f, &ra, &rc)));
                }
            }
            if rated.iter().all(|(_, (fb, p))| !fb && *p >= NEUTRAL) {
                return jv.hell;
            }
            if !matches!(duo, Duo::Improviser(_) | Duo::Cycler(_)) {
                extend_joints(sim, jv, &rated, delta.max(cat));
            }
            let rows = jv.rows.clone();
            let (forbid, pref): (Vec<bool>, Vec<Pref>) = rows
                .iter()
                .map(|j| match rated.iter().find(|(r, _)| r == j) {
                    Some((_, r)) => *r,
                    None => {
                        let (ra, rc) = (read(sim, 0, j.0), read(sim, 1, j.1));
                        rate(duo, &b, &f, &ra, &rc)
                    }
                })
                .unzip();
            band_pick(sim, jv, &forbid, &pref, delta, cat)
        };
        let vetoed = self.stall.vetoes(sim);
        let mut guarded = |sim: &mut Sim, jv: &mut JointValues| {
            let i = rule(sim, jv);
            crate::persona::avoid(sim, jv, i, &vetoed)
        };
        let (a, c) = sparse_styled(sim, bk, side, &mut self.bitmap, &mut guarded);
        self.stall.record((a, c));
        if normal {
            self.remember(sim, bk, side, [a, c]);
        }
        Action::Slots([a, c])
    }
}
