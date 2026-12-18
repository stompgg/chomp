//! EXPLORATION HARNESS (replaced in the next commit). Value personas: the shipped Hell search with its own leaf evaluator (a value system,
//! `evaluator::ValueSpec`), instead of a rule banded over Hell's pick. The search itself is the
//! shipped one (root vetoes, beam, stall breaker); what changes is what it thinks winning looks
//! like, so the persona's moves differ wherever its proxies disagree with Hell's.

use crate::bot::{Action, Bot, DecisionCtx};
use crate::bots::SearchBot;
use crate::bot::BattleMode;
use crate::doubles::{active_slots, side_slots, slot_options, JointValues, EMPTY_LANE};
use crate::evaluator::{DoublesSpec, ValueSpec, DOUBLES_SHIPPED, HELL_WEIGHTS, N_DX, N_X};
use crate::view::{Mv, Seat};
use crate::roster::RosterMon;
use std::cmp::Reverse;

use crate::persona::{band_pick, Pref};
use crate::search::{decide_leaf, decide_styled_leaf, Leaf, RootValues, MUNCH_SINGLES_DEPTH};
use crate::sim::Sim;
use crate::view::{move_slot, VCPU};

/// The named value systems.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Values {
    /// Singles: [`MAVERICK`] (concave HP, no stamina banking, expectation-leaning opponent), its
    /// unlocked fifth moves, and the field's rarest moves within [`MAVERICK_RARE_BAND`].
    Maverick,
    /// Doubles: [`MAVERICK_DOUBLES`] (KOs worth less, a healthy bench worth more), its unlocked
    /// fifth moves, and the field's rarest joints within [`MAVERICK_RARE_BAND`].
    MaverickDoubles,
    /// Exploration only: the value system from `CHOMP_VALUES` (`w0,..,w11;x0,..,x9;risk`).
    Tune,
    /// Exploration only, doubles: `CHOMP_DVALUES` (`hp,ko,stamina,boost;x0,..,x5`).
    DoublesTune,
}

impl Values {
    pub fn mode(self) -> BattleMode {
        match self {
            Values::Maverick | Values::Tune => BattleMode::Singles,
            Values::MaverickDoubles | Values::DoublesTune => BattleMode::Doubles,
        }
    }

    pub fn build(self) -> Box<dyn Bot> {
        match self.mode() {
            BattleMode::Singles => Box::new(ValueBot::new(self)),
            BattleMode::Doubles => Box::new(DoublesValueBot::new(self)),
        }
    }

    pub fn spec(self) -> ValueSpec {
        match self {
            Values::Maverick => MAVERICK,
            Values::Tune => tune_spec(),
            Values::MaverickDoubles | Values::DoublesTune => ValueSpec { w: HELL_WEIGHTS, x: [0.0; N_X], risk: 0.0 },
        }
    }

    pub fn doubles_spec(self) -> &'static DoublesSpec {
        match self {
            Values::MaverickDoubles => &MAVERICK_DOUBLES,
            Values::DoublesTune => doubles_tune_spec(),
            Values::Maverick | Values::Tune => &DOUBLES_SHIPPED,
        }
    }

    /// The band (eval units) within which the persona trades the search's move for a rarer one
    /// (0 = never).
    pub fn rare_band(self) -> f64 {
        match self {
            Values::Maverick | Values::MaverickDoubles => MAVERICK_RARE_BAND,
            Values::Tune => std::env::var("CHOMP_RARE").ok().and_then(|v| v.parse().ok()).unwrap_or(0.0),
            Values::DoublesTune => std::env::var("CHOMP_DRARE").ok().and_then(|v| v.parse().ok()).unwrap_or(0.0),
        }
    }

    /// The catalog lanes this persona equips on a drafted mon, in catalog order (None = keep the
    /// drafted loadout).
    pub fn loadout(self, m: &RosterMon) -> Option<Vec<usize>> {
        match self {
            Values::Maverick => unlocked_loadout(m, SHIPPED_SHARE),
            Values::MaverickDoubles => unlocked_loadout(m, DOUBLES_SHIPPED_SHARE),
            Values::Tune | Values::DoublesTune => tune_loadouts().get(&m.name).cloned(),
        }
    }
}

/// The Maverick's singles value system: HP is worth Σ 100·(4·√h − 1.5·h) per mon (h = its HP
/// share), so a mon's last hit points are worth far more than its first (keep every own mon
/// standing, finish the hurt ones); active stamina is not banked for its own sake; and the
/// deepened rows weigh the opponent's replies 0.4 worst + 0.6 mean instead of the worst alone.
pub const MAVERICK: ValueSpec = ValueSpec {
    w: [-1.5, 55.0, 1.1, 0.0, 0.0, 30.0, 10.5, 21.7, 14.8, 8.2, 34.0, 0.0],
    x: [4.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0],
    risk: 0.6,
};

/// The Maverick's doubles value system: the shipped doubles evaluator with a KO worth 60 instead of
/// 150 and 20 per healthy benched mon (at or above half HP), mine minus theirs.
pub const MAVERICK_DOUBLES: DoublesSpec = DoublesSpec { hp: 1.0, ko: 60.0, stamina: 2.0, boost: 40.0, x: [0.0, 0.0, 20.0, 0.0, 0.0, 0.0] };

/// The band (eval units) within which the Maverick trades the search's pick for a rarer move.
pub const MAVERICK_RARE_BAND: f64 = 10.0;

/// A mon's unlocked loadout: each catalog move past the default four replaces the default move
/// the shipped search plays least (`share`; ties drop the later lane). None for a mon with no
/// move past four.
fn unlocked_loadout(m: &RosterMon, share: &[(&str, u8)]) -> Option<Vec<usize>> {
    if m.catalog.len() <= 4 {
        return None;
    }
    let of = |i: usize| share.iter().find(|(n, _)| *n == m.catalog[i].name).map_or(0, |&(_, s)| s);
    let mut keep: Vec<usize> = (0..4).collect();
    for extra in 4..m.catalog.len() {
        let pos = (0..keep.len()).filter(|&p| keep[p] < 4).min_by_key(|&p| (of(keep[p]), Reverse(p)))?;
        keep.remove(pos);
        keep.push(extra);
    }
    keep.sort_unstable();
    Some(keep)
}

/// Exploration only: `CHOMP_LOADOUT` = `Mon=i,j,k,l;Mon=...` (catalog indices).
fn tune_loadouts() -> &'static std::collections::HashMap<String, Vec<usize>> {
    static L: std::sync::OnceLock<std::collections::HashMap<String, Vec<usize>>> = std::sync::OnceLock::new();
    L.get_or_init(|| {
        let raw = std::env::var("CHOMP_LOADOUT").unwrap_or_default();
        raw.split(';')
            .filter_map(|e| e.split_once('='))
            .map(|(m, ix)| (m.trim().to_string(), ix.split(',').map(|i| i.trim().parse().expect("CHOMP_LOADOUT: an index")).collect()))
            .collect()
    })
}

fn doubles_tune_spec() -> &'static DoublesSpec {
    static SPEC: std::sync::OnceLock<DoublesSpec> = std::sync::OnceLock::new();
    SPEC.get_or_init(|| {
        let raw = std::env::var("CHOMP_DVALUES").unwrap_or_default();
        let mut parts = raw.split(';');
        let mut base = [DOUBLES_SHIPPED.hp, DOUBLES_SHIPPED.ko, DOUBLES_SHIPPED.stamina, DOUBLES_SHIPPED.boost];
        let mut x = [0.0f64; N_DX];
        for (out, part) in [(&mut base[..], parts.next()), (&mut x[..], parts.next())] {
            if let Some(p) = part.filter(|p| !p.trim().is_empty()) {
                for (i, v) in p.split(',').enumerate() {
                    out[i] = v.trim().parse().expect("CHOMP_DVALUES: a number");
                }
            }
        }
        DoublesSpec { hp: base[0], ko: base[1], stamina: base[2], boost: base[3], x }
    })
}

fn tune_spec() -> ValueSpec {
    static SPEC: std::sync::OnceLock<ValueSpec> = std::sync::OnceLock::new();
    *SPEC.get_or_init(|| {
        let raw = std::env::var("CHOMP_VALUES").unwrap_or_default();
        let mut parts = raw.split(';');
        let mut w = HELL_WEIGHTS;
        let mut x = [0.0f64; N_X];
        let parse_into = |s: Option<&str>, out: &mut [f64]| {
            if let Some(s) = s.filter(|s| !s.trim().is_empty()) {
                for (i, v) in s.split(',').enumerate() {
                    out[i] = v.trim().parse().expect("CHOMP_VALUES: a number");
                }
            }
        };
        parse_into(parts.next(), &mut w);
        parse_into(parts.next(), &mut x);
        let risk = parts.next().map_or(0.0, |r| r.trim().parse().unwrap_or(0.0));
        ValueSpec { w, x, risk }
    })
}

/// How often the shipped search plays each move, as a share (%) of its mon's moves on free turns
/// (singles round-robin, 100 drafts per opponent). A move missing here is one it never plays.
const SHIPPED_SHARE: &[(&str, u8)] = &[
    ("Bull Rush", 57),
    ("Gilded Recovery", 8),
    ("Iron Wall", 22),
    ("Volatile Punch", 13),
    ("Bubble Bop", 36),
    ("Nine Nine Nine", 14),
    ("Overflow", 4),
    ("Sneak Attack", 46),
    ("Heat Beacon", 22),
    ("Honey Bribe", 42),
    ("Q5", 2),
    ("Set Ablaze", 34),
    ("Eternal Grudge", 7),
    ("Infernal Flame", 75),
    ("Osteoporosis", 16),
    ("Wither Away", 2),
    ("Get Slippery", 38),
    ("Holy Molt", 19),
    ("Holy Water Claw", 9),
    ("Water Claw", 34),
    ("Blow", 27),
    ("Pound Ground", 31),
    ("Rock Pull", 18),
    ("Throw Pebble", 24),
    ("Brightback", 32),
    ("Loop", 19),
    ("Renormalize", 16),
    ("Unbounded Strike", 33),
    ("Big Bite", 31),
    ("Chain Expansion", 9),
    ("Hit And Dip", 28),
    ("Initialize", 32),
    ("Federal Investigation", 65),
    ("Infinite Love", 10),
    ("Negative Thoughts", 9),
    ("Triple Think", 17),
    ("Cloud Strike", 36),
    ("Grand Respite", 34),
    ("Summon Storm", 1),
    ("Thunderclap", 29),
    ("Chronoffense", 29),
    ("Hard Reset", 12),
    ("Modal Bolt", 27),
    ("Scary Numbers", 32),
    ("Chill Out", 14),
    ("Deadlift", 33),
    ("Deep Freeze", 22),
    ("Pistol Squat", 31),
    ("Brain Scramble", 20),
    ("Color Launch", 35),
    ("Preordain", 36),
    ("Time Flip", 9),
    ("Gachachacha", 31),
    ("Guest Feature", 11),
    ("Snack Break", 38),
    ("Unexpected Carrot", 20),
    ("Dual Shock", 13),
    ("Electrocute", 32),
    ("Mega Star Blast", 38),
    ("Round Trip", 17),
    ("Contagious Slumber", 19),
    ("Old Vengeance", 7),
    ("Somniphobia", 41),
    ("Vital Siphon", 33),
];

fn shipped_share(name: Option<&str>) -> u8 {
    name.and_then(|n| SHIPPED_SHARE.iter().find(|(m, _)| *m == n)).map_or(0, |&(_, s)| s)
}

/// The shipped search under a value system, optionally preferring the moves the shipped search
/// plays least within `rare_band` of its own best row.
pub struct ValueBot {
    inner: SearchBot,
    spec: ValueSpec,
    rare_band: f64,
}

impl ValueBot {
    pub fn new(values: Values) -> Self {
        ValueBot { inner: SearchBot::new(MUNCH_SINGLES_DEPTH), spec: values.spec(), rare_band: values.rare_band() }
    }
}

impl Bot for ValueBot {
    fn decide(&mut self, ctx: &mut DecisionCtx<'_>) -> Action {
        let (pm, peek, opts) = self.inner.prepare(ctx);
        let depth = self.inner.depth;
        let view = ctx.singles_view();
        let leaf = Leaf::Value(&self.spec);
        let mv = if self.rare_band > 0.0 {
            let (seat, bk, me, band) = (ctx.seat, view.bk, view.cpu_active, self.rare_band);
            let mut policy = |sim: &mut Sim, rv: &mut RootValues| -> usize {
                // A row's preference: its move's shipped share (switches and rests last). Only a
                // move the search picked is traded for a rarer one.
                let pref: Vec<Pref> = rv
                    .rows
                    .iter()
                    .map(|m| {
                        let share = if m.move_index < 4 {
                            shipped_share(move_slot(sim, seat, bk, VCPU, me, m.move_index as usize).and_then(crate::roster::move_name_of))
                        } else {
                            u8::MAX
                        };
                        (share, Reverse(0))
                    })
                    .collect();
                if pref[rv.hell].0 == u8::MAX {
                    return rv.hell;
                }
                band_pick(sim, rv, &vec![false; pref.len()], &pref, band, 0.0)
            };
            decide_styled_leaf(ctx.sim, seat, view, pm, leaf, depth, peek, ctx.rng, &opts, band, &mut policy)
        } else {
            decide_leaf(ctx.sim, ctx.seat, view, pm, leaf, depth, peek, ctx.rng, &opts)
        };
        self.inner.record(mv);
        Action::Single(mv)
    }
}

/// The doubles shipped search's share (%) of each move among its mon's moves on normal turns
/// (doubles round-robin, 100 drafts per opponent). A move missing here is one it never plays.
const DOUBLES_SHIPPED_SHARE: &[(&str, u8)] = &[
    ("Bull Rush", 80),
    ("Iron Wall", 14),
    ("Volatile Punch", 6),
    ("Bubble Bop", 35),
    ("Nine Nine Nine", 9),
    ("Overflow", 40),
    ("Sneak Attack", 16),
    ("Q5", 6),
    ("Set Ablaze", 94),
    ("Infernal Flame", 62),
    ("Osteoporosis", 38),
    ("Wither Away", 0),
    ("Get Slippery", 41),
    ("Holy Molt", 14),
    ("Holy Water Claw", 21),
    ("Water Claw", 23),
    ("Blow", 44),
    ("Pound Ground", 29),
    ("Throw Pebble", 27),
    ("Brightback", 30),
    ("Loop", 19),
    ("Renormalize", 8),
    ("Unbounded Strike", 43),
    ("Big Bite", 48),
    ("Chain Expansion", 11),
    ("Hit And Dip", 21),
    ("Initialize", 19),
    ("Federal Investigation", 48),
    ("Infinite Love", 32),
    ("Negative Thoughts", 12),
    ("Triple Think", 7),
    ("Cloud Strike", 48),
    ("Grand Respite", 1),
    ("Summon Storm", 0),
    ("Thunderclap", 51),
    ("Chronoffense", 11),
    ("Hard Reset", 4),
    ("Modal Bolt", 65),
    ("Scary Numbers", 20),
    ("Deadlift", 19),
    ("Deep Freeze", 41),
    ("Pistol Squat", 40),
    ("Brain Scramble", 12),
    ("Color Launch", 76),
    ("Preordain", 12),
    ("Time Flip", 0),
    ("Gachachacha", 23),
    ("Guest Feature", 11),
    ("Snack Break", 41),
    ("Unexpected Carrot", 25),
    ("Dual Shock", 17),
    ("Electrocute", 19),
    ("Mega Star Blast", 56),
    ("Round Trip", 8),
    ("Old Vengeance", 19),
    ("Somniphobia", 43),
    ("Vital Siphon", 38),
];

/// Extra joints the rarity preference adds to the root (as `duo.rs` does for its rules).
const EXTRA_JOINTS: usize = 4;

/// The sparse doubles search under a value system, optionally preferring the moves the shipped
/// doubles search plays least within `rare_band` of its own best joint, with the doubles
/// personas' loop breaker.
pub struct DoublesValueBot {
    spec: &'static DoublesSpec,
    rare_band: f64,
    bitmap: u32,
    stall: crate::persona::StallGuard,
}

impl DoublesValueBot {
    pub fn new(values: Values) -> Self {
        DoublesValueBot { spec: values.doubles_spec(), rare_band: values.rare_band(), bitmap: 0, stall: Default::default() }
    }
}

/// A slot submission's preference: its move's shipped doubles share (switches and rests last).
fn slot_share(sim: &mut Sim, side: u8, mon: u32, m: Mv) -> u8 {
    if m.move_index >= 4 || mon == EMPTY_LANE {
        return u8::MAX;
    }
    let name = move_slot(sim, Seat { cpu: 1 }, sim.battle_key, side, mon as usize, m.move_index as usize).and_then(crate::roster::move_name_of);
    name.and_then(|n| DOUBLES_SHIPPED_SHARE.iter().find(|(k, _)| *k == n)).map_or(0, |&(_, s)| s)
}

impl Bot for DoublesValueBot {
    fn decide(&mut self, ctx: &mut DecisionCtx<'_>) -> Action {
        let (sim, side) = (&mut *ctx.sim, ctx.seat.cpu);
        let bk = sim.battle_key;
        let band = self.rare_band;
        let vetoed = self.stall.vetoes(sim);
        let bitmap = self.bitmap;
        let mut policy = |sim: &mut Sim, jv: &mut JointValues| -> usize {
            let pick = if band > 0.0 {
                let slots = active_slots(sim, bk);
                let [a0, a1] = side_slots(side);
                let (m0, m1) = (slots[a0], slots[a1]);
                // A joint's preference: its rarer move's share, then the other's.
                let pref = |sim: &mut Sim, j: (Mv, Mv)| -> (u8, u8) {
                    let (x, y) = (slot_share(sim, side, m0, j.0), slot_share(sim, side, m1, j.1));
                    (x.min(y), x.max(y))
                };
                let hell_pref = pref(sim, jv.rows[jv.hell]);
                if hell_pref.0 == u8::MAX {
                    jv.hell
                } else {
                    // The most preferred legal joints the candidate generator does not offer.
                    let (o0, o1) = (slot_options(sim, bk, side, a0, bitmap), slot_options(sim, bk, side, a1, bitmap));
                    let mut extra: Vec<((u8, u8), (Mv, Mv))> = Vec::new();
                    for &x in &o0 {
                        for &y in &o1 {
                            if x.move_index == crate::view::SWITCH_MOVE_INDEX && x == y {
                                continue;
                            }
                            let j = (x, y);
                            let p = pref(sim, j);
                            if p < hell_pref && !jv.rows.contains(&j) {
                                extra.push((p, j));
                            }
                        }
                    }
                    extra.sort_by_key(|e| e.0);
                    let floor = jv.guide.iter().copied().fold(f64::NEG_INFINITY, f64::max) - band;
                    for (_, j) in extra.into_iter().take(EXTRA_JOINTS) {
                        jv.add_row(sim, j, floor);
                    }
                    let rows = jv.rows.clone();
                    let pref: Vec<(u8, u8)> = rows.iter().map(|&j| pref(sim, j)).collect();
                    band_pick(sim, jv, &vec![false; pref.len()], &pref, band, 0.0)
                }
            } else {
                jv.hell
            };
            crate::persona::avoid(sim, jv, pick, &vetoed)
        };
        let (a, c) = crate::doubles::sparse_styled_with(sim, bk, side, &mut self.bitmap, Some(self.spec), &mut policy);
        self.stall.record((a, c));
        Action::Slots([a, c])
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The unlocked loadouts swap each fifth move in for the default move the shipped search plays
    /// least, in singles and in doubles.
    #[test]
    fn unlocked_loadouts_drop_the_least_played_default() {
        let roster = crate::roster::load_roster(&crate::cli::chomp_root());
        let names = |v: Values, mon: &str| -> Vec<String> {
            let m = roster.mons.iter().find(|m| m.name == mon).expect("mon in roster");
            v.loadout(m).expect("an unlocked loadout").iter().map(|&i| m.catalog[i].name.clone()).collect()
        };
        assert_eq!(names(Values::Maverick, "Aurox"), ["Volatile Punch", "Iron Wall", "Bull Rush", "Big Bellow"]);
        assert_eq!(names(Values::Maverick, "Malalien"), ["Triple Think", "Federal Investigation", "Infinite Love", "Foul Language"]);
        assert_eq!(names(Values::MaverickDoubles, "Malalien"), ["Federal Investigation", "Negative Thoughts", "Infinite Love", "Foul Language"]);
        assert_eq!(names(Values::MaverickDoubles, "Ghouliath"), ["Eternal Grudge", "Infernal Flame", "Osteoporosis", "Grave Affliction"]);
        let gorillax = roster.mons.iter().find(|m| m.name == "Gorillax").unwrap();
        assert_eq!(Values::Maverick.loadout(gorillax), None);
    }
}
