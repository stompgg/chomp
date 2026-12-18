//! Value personas: the shipped search with its own value system, instead of a rule banded over the
//! shipped pick. A value persona changes three things and keeps the shipped search's machinery
//! (root vetoes, beam, stall breaker; in doubles the sparse beam):
//!
//! 1. **What winning looks like.** The search's leaves score through the persona's own evaluator
//!    (`evaluator::ValueSpec`, `evaluator::DoublesSpec`): the shipped lanes re-weighted plus extra
//!    proxies for winning, and in singles an opponent model that weighs the first reply's mean as
//!    well as its worst case (`ValueSpec::risk`).
//! 2. **Its own loadouts.** Each drafted mon with a catalog past four moves equips its unlocked
//!    moves in place of the default moves the shipped search plays least (`Policy::loadout`,
//!    applied by `draft::equip_pilot_loadouts`); the drafted mons never change.
//! 3. **The rare line.** Within a small band of its own search's best row, it plays the move the
//!    shipped search plays least with that mon (`SHIPPED_SHARE`), through the personas' band
//!    (`persona::band_pick`); in doubles it also adds the rarest joints the candidate generator
//!    does not offer.
//!
//! notes/PERSONAS.md ("Value personas") has the measurements.

use std::cmp::Reverse;

use crate::bot::{Action, BattleMode, Bot, DecisionCtx};
use crate::bots::SearchBot;
use crate::doubles::{active_slots, side_slots, slot_options, JointValues, EMPTY_LANE};
use crate::evaluator::{DoublesSpec, ValueSpec};
use crate::persona::{band_pick, Pref};
use crate::roster::RosterMon;
use crate::search::{decide_leaf, decide_styled_leaf, Leaf, RootValues, MUNCH_SINGLES_DEPTH};
use crate::sim::Sim;
use crate::view::{move_slot, Mv, Seat, SWITCH_MOVE_INDEX, VCPU};

/// The named value personas.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Values {
    /// Singles: [`MAVERICK`], its unlocked moves, the rare line within [`MAVERICK_RARE_BAND`].
    Maverick,
    /// Doubles: [`MAVERICK_DOUBLES`], its unlocked moves, the rare joint within [`MAVERICK_RARE_BAND`].
    MaverickDoubles,
    /// EXPLORATION ONLY: singles levers from the environment (`tune` module).
    Tune,
    /// EXPLORATION ONLY: doubles levers from the environment.
    DoublesTune,
}

/// The Maverick's singles value system. HP is worth Σ 100·(4·√h − 1.5·h) per mon (h = its HP
/// share), so a mon's last hit points are worth far more than its first: keep every own mon
/// standing, finish the hurt ones. Active stamina is not banked for its own sake (the saturating
/// stamina lane is off). The deepened rows weigh the opponent's first reply 0.4 worst + 0.6 mean
/// instead of the worst alone.
pub const MAVERICK: ValueSpec = ValueSpec {
    w: [-1.5, 55.0, 1.1, 0.0, 0.0, 30.0, 10.5, 21.7, 14.8, 8.2, 34.0, 0.0],
    x: [4.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0],
    risk: 0.6,
};

/// The Maverick's doubles value system: the shipped doubles evaluator with a KO worth 60 instead of
/// 150, and 20 per healthy benched mon (at or above half HP), mine minus theirs.
pub const MAVERICK_DOUBLES: DoublesSpec = DoublesSpec { hp: 1.0, ko: 60.0, stamina: 2.0, boost: 40.0, x: [0.0, 0.0, 20.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0] };

/// The band (eval units) within which the Maverick trades its search's pick for a rarer move.
pub const MAVERICK_RARE_BAND: f64 = 10.0;

impl Values {
    pub fn mode(self) -> BattleMode {
        match self {
            Values::Maverick | Values::Tune => BattleMode::Singles,
            Values::MaverickDoubles | Values::DoublesTune => BattleMode::Doubles,
        }
    }

    pub fn build(self) -> Box<dyn Bot> {
        match self {
            Values::Maverick => Box::new(ValueBot::new(MAVERICK, MAVERICK_RARE_BAND)),
            Values::MaverickDoubles => Box::new(DoublesValueBot::new(&MAVERICK_DOUBLES, MAVERICK_RARE_BAND)),
            Values::Tune => Box::new(tune::bot()),
            Values::DoublesTune => {
                let mut b = DoublesValueBot::new(tune::dspec(), tune::f("CHOMP_DRARE"));
                b.state_band = tune::f("CHOMP_DSBAND");
                b.sviews = tune::sviews();
                b.agency = tune::f("CHOMP_AGENCY") != 0.0;
                Box::new(b)
            }
        }
    }

    /// The catalog lanes this persona equips on a drafted mon, in catalog order (None = keep the
    /// drafted loadout).
    pub fn loadout(self, m: &RosterMon) -> Option<Vec<usize>> {
        match self {
            Values::Maverick => unlocked_loadout(m, SHIPPED_SHARE),
            Values::MaverickDoubles => unlocked_loadout(m, DOUBLES_SHIPPED_SHARE),
            Values::Tune => tune::loadout(m, SHIPPED_SHARE),
            Values::DoublesTune => tune::loadout(m, DOUBLES_SHIPPED_SHARE),
        }
    }
}

/// EXPLORATION ONLY (removed before shipping): levers read from the environment.
/// - `CHOMP_VALUES` = `w0..w11;x0..x16;risk` (singles), `CHOMP_DVALUES` = `hp,ko,stamina,boost;x0..x9`;
/// - `CHOMP_LOADOUT` = `unlocked` (the Maverick's) or `Mon=i,j,k,l;...` (catalog indices);
/// - `CHOMP_RARE` / `CHOMP_DRARE`: the rare-move band; `CHOMP_SBAND`: the rare-state band, with
///   `CHOMP_SVIEWS` = per-view weights (tempo, health, status, effects; default 1,1,1,1).
pub mod tune {
    use super::*;
    use crate::evaluator::{DOUBLES_SHIPPED, HELL_WEIGHTS, N_DX, N_X};
    use crate::texture::N_VIEWS;
    use std::collections::HashMap;
    use std::sync::OnceLock;

    pub fn f(var: &str) -> f64 {
        std::env::var(var).ok().and_then(|v| v.parse().ok()).unwrap_or(0.0)
    }

    fn parse_into(s: Option<&str>, out: &mut [f64]) {
        if let Some(s) = s.filter(|s| !s.trim().is_empty()) {
            for (i, v) in s.split(',').enumerate() {
                out[i] = v.trim().parse().expect("a number");
            }
        }
    }

    pub fn spec() -> ValueSpec {
        static SPEC: OnceLock<ValueSpec> = OnceLock::new();
        *SPEC.get_or_init(|| {
            let raw = std::env::var("CHOMP_VALUES").unwrap_or_default();
            let mut parts = raw.split(';');
            let mut w = HELL_WEIGHTS;
            let mut x = [0.0f64; N_X];
            parse_into(parts.next(), &mut w);
            parse_into(parts.next(), &mut x);
            let risk = parts.next().map_or(0.0, |r| r.trim().parse().unwrap_or(0.0));
            ValueSpec { w, x, risk }
        })
    }

    pub fn dspec() -> &'static DoublesSpec {
        static SPEC: OnceLock<DoublesSpec> = OnceLock::new();
        SPEC.get_or_init(|| {
            let raw = std::env::var("CHOMP_DVALUES").unwrap_or_default();
            let mut parts = raw.split(';');
            let mut base = [DOUBLES_SHIPPED.hp, DOUBLES_SHIPPED.ko, DOUBLES_SHIPPED.stamina, DOUBLES_SHIPPED.boost];
            let mut x = [0.0f64; N_DX];
            parse_into(parts.next(), &mut base);
            parse_into(parts.next(), &mut x);
            DoublesSpec { hp: base[0], ko: base[1], stamina: base[2], boost: base[3], x }
        })
    }

    pub fn sviews() -> [f64; N_VIEWS] {
        let mut v = [1.0; N_VIEWS];
        parse_into(std::env::var("CHOMP_SVIEWS").ok().as_deref(), &mut v);
        v
    }

    pub fn bot() -> ValueBot {
        let mut b = ValueBot::new(spec(), f("CHOMP_RARE"));
        b.state_band = f("CHOMP_SBAND");
        b.sviews = sviews();
        b.agency = f("CHOMP_AGENCY") != 0.0;
        b
    }

    pub fn loadout(m: &RosterMon, share: &[(&str, u8)]) -> Option<Vec<usize>> {
        static L: OnceLock<(bool, HashMap<String, Vec<usize>>)> = OnceLock::new();
        let (unlocked, table) = L.get_or_init(|| {
            let raw = std::env::var("CHOMP_LOADOUT").unwrap_or_default();
            let unlocked = raw.split(';').any(|e| e.trim() == "unlocked");
            let table = raw
                .split(';')
                .filter_map(|e| e.split_once('='))
                .map(|(m, ix)| (m.trim().to_string(), ix.split(',').map(|i| i.trim().parse().expect("CHOMP_LOADOUT: an index")).collect()))
                .collect();
            (unlocked, table)
        });
        table.get(&m.name).cloned().or_else(|| if *unlocked { unlocked_loadout(m, share) } else { None })
    }
}

/// A mon's unlocked loadout: each catalog move past the default four replaces the default move
/// the shipped search plays least (`share`; ties drop the later lane). None for a mon with no
/// move past four.
fn unlocked_loadout(m: &RosterMon, share: &[(&str, u8)]) -> Option<Vec<usize>> {
    if m.catalog.len() <= 4 {
        return None;
    }
    let of = |i: usize| share_of(share, Some(&m.catalog[i].name));
    let mut keep: Vec<usize> = (0..4).collect();
    for extra in 4..m.catalog.len() {
        let pos = (0..keep.len()).filter(|&p| keep[p] < 4).min_by_key(|&p| (of(keep[p]), Reverse(p)))?;
        keep.remove(pos);
        keep.push(extra);
    }
    keep.sort_unstable();
    Some(keep)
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

fn share_of(table: &[(&str, u8)], name: Option<&str>) -> u8 {
    name.and_then(|n| table.iter().find(|(m, _)| *m == n)).map_or(0, |&(_, s)| s)
}

/// The shipped singles search under a value system, trading its pick for the rarest move within
/// `rare_band` of it (0 = never).
pub struct ValueBot {
    inner: SearchBot,
    spec: ValueSpec,
    rare_band: f64,
    /// The rare-state band (0 = off): within it, the row whose next board (one simulated turn
    /// against the revealed move) is rarest under the field, by `sviews` (`texture::rarity`).
    state_band: f64,
    sviews: [f64; crate::texture::N_VIEWS],
    /// Score only the textures its own play makes (`texture::Texture::agency`).
    agency: bool,
}

impl ValueBot {
    pub fn new(spec: ValueSpec, rare_band: f64) -> Self {
        ValueBot { inner: SearchBot::new(MUNCH_SINGLES_DEPTH), spec, rare_band, state_band: 0.0, sviews: [0.0; crate::texture::N_VIEWS], agency: false }
    }
}

/// Each row's next board rarity (`texture::rarity` under `w`), in quarter-nat steps: one turn
/// simulated on a fork with the revealed opposing move. The fork counter is restored, so later
/// fork keys are unchanged.
fn next_board_rarity(sim: &mut Sim, seat: Seat, bk: chomp_rt::B256, rows: &[Mv], pm: Mv, w: &[f64; crate::texture::N_VIEWS], agency: bool) -> Vec<i64> {
    use crate::sim::HypoMove;
    use std::panic::{catch_unwind, AssertUnwindSafe};
    let fc = sim.fork_counter();
    let theirs = HypoMove { move_index: pm.move_index, salt: 2, extra_data: pm.extra_data };
    let out = rows
        .iter()
        .map(|m| {
            let own = HypoMove { move_index: m.move_index, salt: 1, extra_data: m.extra_data };
            let (p0, p1) = if seat.cpu == 1 { (theirs, own) } else { (own, theirs) };
            match catch_unwind(AssertUnwindSafe(|| sim.apply_hypothetical_from(bk, Some(p0), Some(p1)))) {
                Ok(fork) => {
                    let view = crate::view::capture_view(sim, seat, fork);
                    let t = crate::texture::singles(sim, seat, &view);
                    let t = if agency { t.agency() } else { t };
                    sim.dispose_fork(fork);
                    (4.0 * crate::texture::rarity(&t, BattleMode::Singles, w)).round() as i64
                }
                Err(_) => {
                    sim.world.reset_transient();
                    0
                }
            }
        })
        .collect();
    sim.set_fork_counter(fc);
    out
}

impl Bot for ValueBot {
    fn decide(&mut self, ctx: &mut DecisionCtx<'_>) -> Action {
        let (pm, peek, opts) = self.inner.prepare(ctx);
        let depth = self.inner.depth;
        let view = ctx.singles_view();
        let leaf = Leaf::Value(&self.spec);
        let mv = if self.state_band > 0.0 {
            let (seat, bk, me, band, w, agency) = (ctx.seat, view.bk, view.cpu_active, self.state_band, self.sviews, self.agency);
            let mut policy = |sim: &mut Sim, rv: &mut RootValues| -> usize {
                let rar = next_board_rarity(sim, seat, bk, &rv.rows, pm, &w, agency);
                let pref: Vec<(Reverse<i64>, u8)> = rv
                    .rows
                    .iter()
                    .zip(&rar)
                    .map(|(m, &r)| {
                        let share = if m.move_index < 4 {
                            share_of(SHIPPED_SHARE, move_slot(sim, seat, bk, VCPU, me, m.move_index as usize).and_then(crate::roster::move_name_of))
                        } else {
                            u8::MAX
                        };
                        (Reverse(r), share)
                    })
                    .collect();
                band_pick(sim, rv, &vec![false; pref.len()], &pref, band, 0.0)
            };
            decide_styled_leaf(ctx.sim, seat, view, pm, leaf, depth, peek, ctx.rng, &opts, band, &mut policy)
        } else if self.rare_band > 0.0 {
            let (seat, bk, me, band) = (ctx.seat, view.bk, view.cpu_active, self.rare_band);
            let mut policy = |sim: &mut Sim, rv: &mut RootValues| -> usize {
                // A row's preference: its move's shipped share (switches and rests last). Only a
                // move the search picked is traded for a rarer one.
                let pref: Vec<Pref> = rv
                    .rows
                    .iter()
                    .map(|m| {
                        let share = if m.move_index < 4 {
                            share_of(SHIPPED_SHARE, move_slot(sim, seat, bk, VCPU, me, m.move_index as usize).and_then(crate::roster::move_name_of))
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

/// Extra joints the rare line adds to the doubles root (as `duo.rs` does for its rules).
const EXTRA_JOINTS: usize = 4;

/// The sparse doubles search under a value system (leads and forced switches included), trading
/// its pick for the rarest joint within `rare_band` of it, with the doubles personas' loop
/// breaker.
pub struct DoublesValueBot {
    spec: &'static DoublesSpec,
    rare_band: f64,
    /// The rare-state band (0 = off): within it, the joint whose next board (one simulated turn,
    /// the opposing slots resting) is rarest under the doubles field, by `sviews`.
    state_band: f64,
    sviews: [f64; crate::texture::N_VIEWS],
    agency: bool,
    bitmap: u32,
    stall: crate::persona::StallGuard,
}

impl DoublesValueBot {
    pub fn new(spec: &'static DoublesSpec, rare_band: f64) -> Self {
        DoublesValueBot { spec, rare_band, state_band: 0.0, sviews: [0.0; crate::texture::N_VIEWS], agency: false, bitmap: 0, stall: Default::default() }
    }
}

/// Each joint's next board rarity in quarter-nat steps (the opposing slots resting); the fork
/// counter is restored.
fn next_board_rarity_doubles(sim: &mut Sim, side: u8, rows: &[(Mv, Mv)], w: &[f64; crate::texture::N_VIEWS], agency: bool) -> Vec<i64> {
    use crate::sim::pack_side;
    use crate::view::NO_OP_INDEX;
    use std::panic::{catch_unwind, AssertUnwindSafe};
    let bk = sim.battle_key;
    let fc = sim.fork_counter();
    let rest = pack_side(NO_OP_INDEX, 0, NO_OP_INDEX, 0, 2);
    let out = rows
        .iter()
        .map(|&(a, c)| {
            let own = pack_side(a.move_index, a.extra_data, c.move_index, c.extra_data, 1);
            let (s0, s1) = if side == 0 { (own, rest) } else { (rest, own) };
            match catch_unwind(AssertUnwindSafe(|| sim.apply_hypothetical_slot(bk, s0, s1))) {
                Ok(fork) => {
                    let ko = [crate::doubles::side_ko_bitmap(sim, fork, 0), crate::doubles::side_ko_bitmap(sim, fork, 1)];
                    let teams = [0u8, 1].map(|s| crate::view::read_team(sim, fork, chomp_rt::U256::from(s), ko[s as usize], 0));
                    let slots = active_slots(sim, fork);
                    let t = crate::texture::doubles(sim, fork, side, &teams[side as usize], &teams[1 - side as usize], &slots);
                    let t = if agency { t.agency() } else { t };
                    sim.dispose_fork(fork);
                    (4.0 * crate::texture::rarity(&t, BattleMode::Doubles, w)).round() as i64
                }
                Err(_) => {
                    sim.world.reset_transient();
                    0
                }
            }
        })
        .collect();
    sim.set_fork_counter(fc);
    out
}

/// A slot submission's shipped doubles share (switches, rests and empty lanes last).
fn slot_share(sim: &mut Sim, side: u8, mon: u32, m: Mv) -> u8 {
    if m.move_index >= 4 || mon == EMPTY_LANE {
        return u8::MAX;
    }
    let name = move_slot(sim, Seat { cpu: 1 }, sim.battle_key, side, mon as usize, m.move_index as usize).and_then(crate::roster::move_name_of);
    share_of(DOUBLES_SHIPPED_SHARE, name)
}

impl Bot for DoublesValueBot {
    fn decide(&mut self, ctx: &mut DecisionCtx<'_>) -> Action {
        let (sim, side) = (&mut *ctx.sim, ctx.seat.cpu);
        let bk = sim.battle_key;
        let (band, bitmap, sband, w, agency) = (self.rare_band, self.bitmap, self.state_band, self.sviews, self.agency);
        let vetoed = self.stall.vetoes(sim);
        let mut policy = |sim: &mut Sim, jv: &mut JointValues| -> usize {
            let pick = if sband > 0.0 {
                let rar = next_board_rarity_doubles(sim, side, &jv.rows, &w, agency);
                let pref: Vec<Reverse<i64>> = rar.into_iter().map(Reverse).collect();
                band_pick(sim, jv, &vec![false; pref.len()], &pref, sband, 0.0)
            } else if band > 0.0 {
                rare_joint(sim, jv, side, bitmap, band)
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

/// The band pick over joints ordered by their rarer move's share, then the other's. The rarest
/// legal joints the candidate generator does not offer join the root first (at most
/// [`EXTRA_JOINTS`]). A joint of two switches or rests is never traded.
fn rare_joint(sim: &mut Sim, jv: &mut JointValues, side: u8, bitmap: u32, band: f64) -> usize {
    let bk = sim.battle_key;
    let slots = active_slots(sim, bk);
    let [a0, a1] = side_slots(side);
    let (m0, m1) = (slots[a0], slots[a1]);
    let pref = |sim: &mut Sim, j: (Mv, Mv)| -> (u8, u8) {
        let (x, y) = (slot_share(sim, side, m0, j.0), slot_share(sim, side, m1, j.1));
        (x.min(y), x.max(y))
    };
    let hell_pref = pref(sim, jv.rows[jv.hell]);
    if hell_pref.0 == u8::MAX {
        return jv.hell;
    }
    let (o0, o1) = (slot_options(sim, bk, side, a0, bitmap), slot_options(sim, bk, side, a1, bitmap));
    let mut extra: Vec<((u8, u8), (Mv, Mv))> = Vec::new();
    for &x in &o0 {
        for &y in &o1 {
            if x.move_index == SWITCH_MOVE_INDEX && x == y {
                continue;
            }
            let p = pref(sim, (x, y));
            if p < hell_pref && !jv.rows.contains(&(x, y)) {
                extra.push((p, (x, y)));
            }
        }
    }
    extra.sort_by_key(|e| e.0);
    let floor = jv.guide.iter().copied().fold(f64::NEG_INFINITY, f64::max) - band;
    for (_, j) in extra.into_iter().take(EXTRA_JOINTS) {
        jv.add_row(sim, j, floor);
    }
    let rows = jv.rows.clone();
    let prefs: Vec<(u8, u8)> = rows.iter().map(|&j| pref(sim, j)).collect();
    band_pick(sim, jv, &vec![false; prefs.len()], &prefs, band, 0.0)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::evaluator::{HELL_WEIGHTS, N_X};
    use crate::game::{play, OnExecute, Turn};
    use crate::jsrng::JsRng;
    use crate::search::{decide_with, SearchOpts};
    use crate::view::capture_view;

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

    /// A value system equal to the shipped evaluator (no extra lanes, maximin) decides exactly as
    /// the shipped search, so a value persona differs from it only by its own values.
    #[test]
    fn shipped_values_play_the_shipped_search() {
        let roster = crate::roster::load_roster(&crate::cli::chomp_root());
        let book = crate::roster::address_book();
        let ship = crate::config::Pilot::named("search-shipped");
        let matches = crate::draft::basket(&roster, BattleMode::Singles, 4, 0xbeefcafe, 10_000, &[[ship; 2]], false);
        let spec = ValueSpec { w: HELL_WEIGHTS, x: [0.0; N_X], risk: 0.0 };
        let mut checked = 0;
        for m in &matches {
            play(m, &book, &mut OnExecute(|sim: &mut Sim, turn: &Turn| {
                let (bk, moves) = (sim.battle_key, [turn.mv(0), turn.mv(1)]);
                for side in 0..2usize {
                    let (Some(_), Some(pm)) = (moves[side], moves[1 - side]) else { continue };
                    let seat = Seat { cpu: side as u8 };
                    let view = capture_view(sim, seat, bk);
                    let mut rng = JsRng::new(1);
                    let opts = SearchOpts::default();
                    let want = decide_with(sim, seat, &view, pm, &HELL_WEIGHTS, MUNCH_SINGLES_DEPTH, true, &mut rng, &opts);
                    let got = decide_leaf(sim, seat, &view, pm, Leaf::Value(&spec), MUNCH_SINGLES_DEPTH, true, &mut rng, &opts);
                    assert_eq!(got, want, "seed {}", m.seed);
                    checked += 1;
                }
            }));
        }
        assert!(checked > 50, "too few decisions checked: {checked}");
    }
}
