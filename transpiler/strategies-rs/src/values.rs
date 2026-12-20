//! Value personas: the shipped search with its own value system or a rarity band, instead of a rule
//! banded over the shipped pick. Each keeps the shipped search's machinery (root vetoes, beam,
//! stall breaker; in doubles the sparse beam) and pulls some of these levers:
//!
//! 1. **What winning looks like** (the doubles Maverick, the Explorer). The search's leaves score
//!    through the persona's own evaluator (`evaluator::ValueSpec`, `evaluator::DoublesSpec`): the
//!    shipped lanes re-weighted plus extra proxies for winning, and in singles an opponent model
//!    that weighs the first reply's mean as well as its worst case (`ValueSpec::risk`).
//! 2. **Its own loadouts** (the doubles Maverick). Each drafted mon with a catalog past four moves
//!    equips its unlocked moves in place of the default moves the shipped search plays least
//!    (`Policy::loadout`, applied by `draft::equip_pilot_loadouts`); the drafted mons never change.
//! 3. **The rare joint** (the doubles Maverick). Within a small band of its own search's best joint,
//!    it plays the joint whose moves the shipped search plays least with those mons
//!    (`DOUBLES_SHIPPED_SHARE`), through the personas' band (`persona::band_pick`), after adding
//!    the rarest joints the candidate generator does not offer.
//! 4. **The rare-state band** (the Explorer). Within a band of its own search's best row, it plays
//!    the row whose next board (one turn simulated on a fork) is rarest under the field's frozen
//!    board distribution (`texture::rarity`): a board-novelty seeker whose cost per decision is
//!    bounded by the band.
//! 5. **The pair-rarity band** (the Remixers, [`PairBand`]). The shipped search whole (its
//!    evaluator, the drafted loadouts); within a band of its best row, it plays the row that
//!    completes the rarest familiar move pair under the field's frozen pair table (`pairing`): its
//!    active's previous action and this one, in doubles per slot. Familiar moves in unfamiliar
//!    combinations; a single rare move earns nothing.
//!
//! notes/PERSONAS.md has the measurements.

use std::cmp::Reverse;

use chomp_rt::{B256, U256};

use crate::view::OBS;
use crate::bot::{Action, BattleMode, Bot, DecisionCtx};
use crate::bots::SearchBot;
use crate::doubles::{active_slots, side_slots, slot_options, Joint, JointValues, EMPTY_LANE};
use crate::evaluator::{DoublesSpec, ValueSpec, HELL_WEIGHTS};
use crate::persona::{band_pick, settle, Band};
use crate::roster::RosterMon;
use crate::search::{decide_leaf, decide_styled_leaf, Leaf, Reach, RootValues, MUNCH_SINGLES_DEPTH};
use crate::sim::Sim;
use crate::view::{capture_view, move_slot, probe_turn, turn_id, Mv, Seat, NO_OP_INDEX, SWITCH_MOVE_INDEX, VCPU};

/// The named value personas.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Values {
    /// Doubles: [`MAVERICK_DOUBLES`], its unlocked moves, the rare joint within [`MAVERICK_RARE_BAND`].
    MaverickDoubles,
    /// Singles: the [`EXPLORER`] value system with the drafted loadouts, the rarest next board
    /// (status and effect textures) within [`EXPLORER_STATE_BAND`].
    Explorer,
    /// Singles: the shipped search and drafted loadouts, the pair-rarity band [`REMIXER`].
    Remixer,
    /// Doubles: the shipped sparse search and drafted loadouts, the pair-rarity band
    /// [`REMIXER_DOUBLES`].
    RemixerDoubles,
}

/// The Explorer's value system. HP is worth Σ 100·(4·√h − 1.5·h) per mon (h = its HP
/// share), so a mon's last hit points are worth far more than its first: keep every own mon
/// standing, finish the hurt ones. Active stamina is not banked for its own sake (the saturating
/// stamina lane is off). The deepened rows weigh the opponent's first reply 0.4 worst + 0.6 mean
/// instead of the worst alone.
pub const EXPLORER: ValueSpec = ValueSpec {
    w: [-1.5, 55.0, 1.1, 0.0, 0.0, 30.0, 10.5, 21.7, 14.8, 8.2, 34.0, 0.0],
    hp_sqrt: 4.0,
    risk: 0.6,
};

/// The Maverick's doubles value system: the shipped doubles evaluator with a KO worth 60 instead of
/// 150, and 20 per healthy benched mon (at or above half HP), mine minus theirs.
pub const MAVERICK_DOUBLES: DoublesSpec = DoublesSpec { hp: 1.0, ko: 60.0, stamina: 2.0, boost: 40.0, bench_ok: 20.0 };

/// The band (eval units) within which the doubles Maverick trades its search's pick for a rarer
/// joint.
pub const MAVERICK_RARE_BAND: f64 = 10.0;

/// The band (eval units) within which the Explorer trades its search's pick for a rarer next board.
pub const EXPLORER_STATE_BAND: f64 = 20.0;

/// The singles Remixer: within 35 of the search's best row, a move completing a line that pairs
/// at least 0.1 nat rarer than the shipped pick's (the category table's scores are coarse).
pub const REMIXER: PairBand = PairBand { band: 35.0, gain: 0.1, extra: 0 };

/// The doubles Remixer: within 30 of the sparse search's best joint (a KO is worth 150 there), a
/// joint whose two lines together pair at least 0.25 nat rarer than the shipped pick's, after
/// adding the 4 rarest-pairing joints the candidate generator does not offer.
pub const REMIXER_DOUBLES: PairBand = PairBand { band: 30.0, gain: 0.25, extra: 4 };

impl Values {
    pub fn mode(self) -> BattleMode {
        match self {
            Values::Explorer | Values::Remixer => BattleMode::Singles,
            Values::MaverickDoubles | Values::RemixerDoubles => BattleMode::Doubles,
        }
    }

    pub fn build(self) -> Box<dyn Bot> {
        match self {
            Values::MaverickDoubles => Box::new(DoublesValueBot::new(Some(&MAVERICK_DOUBLES), DoublesLever::Rare(MAVERICK_RARE_BAND))),
            Values::Explorer => Box::new(ValueBot::new(Some(EXPLORER), Lever::State(EXPLORER_STATE_BAND))),
            Values::Remixer => Box::new(ValueBot::new(None, Lever::Pair(REMIXER))),
            Values::RemixerDoubles => Box::new(DoublesValueBot::new(None, DoublesLever::Pair(REMIXER_DOUBLES))),
        }
    }

    /// The catalog lanes this persona equips on a drafted mon, in catalog order (None = keep the
    /// drafted loadout).
    pub fn loadout(self, m: &RosterMon) -> Option<Vec<usize>> {
        match self {
            Values::MaverickDoubles => unlocked_loadout(m),
            Values::Explorer | Values::Remixer | Values::RemixerDoubles => None,
        }
    }
}

/// A mon's unlocked loadout: each catalog move past the default four replaces the default move
/// the shipped doubles search plays least (`DOUBLES_SHIPPED_SHARE`; ties drop the later lane).
/// None for a mon with no move past four.
fn unlocked_loadout(m: &RosterMon) -> Option<Vec<usize>> {
    if m.catalog.len() <= 4 {
        return None;
    }
    let of = |i: usize| share_of(DOUBLES_SHIPPED_SHARE, Some(&m.catalog[i].name));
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

/// A submission's shipped share under `table`: a move's (by the name `label` gives it), else the
/// maximum (switches, rests and empty lanes rank last).
fn move_share(table: &[(&str, u8)], m: Mv, label: Option<&str>) -> u8 {
    if m.move_index < 4 { share_of(table, label) } else { u8::MAX }
}

/// A singles value persona's band over its search's root.
#[derive(Clone, Copy, Debug)]
pub enum Lever {
    /// The rare-state band (the Explorer): within this band (eval units) of the search's best row,
    /// the row whose next board is rarest under the field (`texture::rarity`: its status and effects
    /// views; tempo and health are left to the value system).
    State(f64),
    /// The pair-rarity band (the Remixer).
    Pair(PairBand),
}

/// The shipped singles search under a value system and a [`Lever`].
pub struct ValueBot {
    inner: SearchBot,
    /// The value system (None = the shipped evaluator).
    spec: Option<ValueSpec>,
    lever: Lever,
    /// The own active (global id) and its action at the previous free decision: the first half of
    /// the line this decision completes (the pair band).
    last: Option<(u32, &'static str)>,
}

impl ValueBot {
    pub fn new(spec: Option<ValueSpec>, lever: Lever) -> Self {
        ValueBot { inner: SearchBot::new(MUNCH_SINGLES_DEPTH), spec, lever, last: None }
    }
}

/// The pair-rarity band: within `band` of the search's best row, the row that completes the rarest
/// familiar pair under the field's frozen pair table (`pairing`), when its pairing beats the shipped
/// pick's by at least `gain` nats.
/// - Singles: the active's line (its action at the previous free decision and this one). Only a
///   move is traded for (never a rest or a switch), and a decision with no line to complete, or
///   whose actions cannot pair `gain` apart, plays the plain search (no wider guidance pass).
/// - Doubles: both slots' lines, summed over the slots where the row and the
///   shipped pick both have a familiar pair; the `extra` highest-gain joints the candidate
///   generator does not offer join the root first.
#[derive(Clone, Copy, Debug)]
pub struct PairBand {
    pub band: f64,
    pub gain: f64,
    pub extra: usize,
}

/// A singles row's action label (a move name, `rest`, `switch`); `pairing` reads its category.
fn action_label(sim: &mut Sim, seat: Seat, bk: B256, vp: u8, mon: usize, m: Mv) -> Option<&'static str> {
    match m.move_index {
        SWITCH_MOVE_INDEX => Some("switch"),
        NO_OP_INDEX => Some("rest"),
        i if i < 4 => move_slot(sim, seat, bk, vp, mon, i as usize).and_then(crate::roster::move_name_of),
        _ => None,
    }
}

/// Whether some move of the active completes a line after `a` that pairs at least `gain` above
/// another of its actions (its four moves, a rest, a switch): if not, the band cannot move the
/// shipped pick, and the decision skips the band's wider guidance pass.
fn pair_can_move(sim: &mut Sim, seat: Seat, bk: B256, me: usize, a: &str, gain: f64) -> bool {
    let mut lo = f64::INFINITY;
    let mut hi = f64::NEG_INFINITY;
    for mi in [0u8, 1, 2, 3, NO_OP_INDEX, SWITCH_MOVE_INDEX] {
        let b = action_label(sim, seat, bk, VCPU, me, Mv { move_index: mi, extra_data: 0 });
        if let Some(s) = b.and_then(|b| crate::pairing::line(BattleMode::Singles, a, b)) {
            lo = lo.min(s);
            if mi < 4 {
                hi = hi.max(s);
            }
        }
    }
    hi - lo >= gain
}

/// The band pick over rows ordered by their pairing gain over the shipped pick's (None = no
/// familiar pair to compare: never preferred). Only a gain of at least `pb.gain` is traded for.
fn pair_pick<B: Band>(sim: &mut Sim, rv: &mut B, gain: &[Option<f64>], pb: PairBand) -> usize {
    let hell = rv.hell();
    let pref: Vec<i64> = gain
        .iter()
        .enumerate()
        .map(|(i, g)| match *g {
            Some(g) if i != hell && g >= pb.gain => -(100.0 * g).round() as i64,
            _ => i64::MAX,
        })
        .collect();
    if pref.iter().all(|&p| p == i64::MAX) {
        return hell;
    }
    band_pick(sim, rv, &vec![false; pref.len()], &pref, pb.band, 0.0)
}

/// The rows whose next board can change the rare-state band's pick: the shipped pick and the rows
/// `band_pick` walks (guidance within `band` of the best, its gate). The walk skips every other row
/// whatever its preference, so their boards are never needed; None when no row but the shipped
/// pick is within the band (the band then plays the shipped pick).
fn band_rows(guide: &[f64], hell: usize, band: f64) -> Option<Vec<bool>> {
    let g_best = guide.iter().copied().fold(f64::NEG_INFINITY, f64::max);
    let want: Vec<bool> = guide.iter().enumerate().map(|(i, &g)| i == hell || g >= g_best - band).collect();
    (want.iter().filter(|&&w| w).count() > 1).then_some(want)
}

/// Each singles row's next board: one turn simulated on a fork with the revealed opposing move
/// (`pm`), read as the seat's texture. Only the rows in `want` are simulated (the others read 0).
/// A row whose turn panics reads as no rarity; past the fork budget the rest read 0 and the decision
/// plays the fallback (`ForkBudget::afford`). The fork counter is restored, so later fork keys are
/// unchanged.
fn next_boards(sim: &mut Sim, seat: Seat, bk: B256, rv: &mut RootValues, want: &[bool], pm: Mv) -> Vec<i64> {
    let fc = sim.fork_counter();
    let out = (0..rv.rows.len())
        .map(|i| {
            if !want[i] || !rv.budget.afford(sim) {
                return 0;
            }
            // Rarity in quarter-nat steps (the band's preference; ties fall to the next key).
            let rarity = |sim: &mut Sim, fork: B256| {
                let view = capture_view(sim, seat, fork);
                (4.0 * crate::texture::rarity(&crate::texture::singles(sim, seat, &view))).round() as i64
            };
            probe_turn(sim, seat, bk, rv.rows[i], pm, rarity).unwrap_or(0)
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
        let leaf = match &self.spec {
            Some(spec) => Leaf::Value(spec),
            None => Leaf::Linear(&HELL_WEIGHTS),
        };
        let (seat, bk, me) = (ctx.seat, view.bk, view.cpu_active);
        let mv = match self.lever {
            Lever::Pair(pb) => {
                let me_id = view.cpu_active_id;
                let free = crate::persona::free(ctx);
                let prev = if free { self.last.filter(|l| l.0 == me_id).map(|l| l.1) } else { None };
                let mv = match prev.filter(|a| pair_can_move(ctx.sim, seat, bk, me, a, pb.gain)) {
                    Some(a) => {
                        let mut policy = |sim: &mut Sim, rv: &mut RootValues| -> usize {
                            let score: Vec<Option<f64>> = rv
                                .rows
                                .iter()
                                .map(|&m| action_label(sim, seat, bk, VCPU, me, m).and_then(|b| crate::pairing::line(BattleMode::Singles, a, b)))
                                .collect();
                            let Some(h) = score[rv.hell] else { return settle(sim, rv, rv.hell, &[]) };
                            // Only a move is traded for.
                            let gain: Vec<Option<f64>> = score.iter().zip(&rv.rows).map(|(s, m)| s.filter(|_| m.move_index < 4).map(|s| s - h)).collect();
                            let pick = pair_pick(sim, rv, &gain, pb);
                            settle(sim, rv, pick, &[])
                        };
                        let reach = Reach { band: pb.band, of_best: true };
                        decide_styled_leaf(ctx.sim, seat, view, pm, leaf, depth, peek, ctx.rng, &opts, reach, &mut policy)
                    }
                    None => live_leaf(ctx, pm, leaf, depth, peek, &opts),
                };
                if free {
                    self.last = Some((me_id, action_label(ctx.sim, seat, bk, VCPU, me, mv).unwrap_or("?")));
                }
                mv
            }
            Lever::State(band) => {
                // Rows by next-board rarity, then by the move's shipped share (switches and rests last).
                let mut policy = |sim: &mut Sim, rv: &mut RootValues| -> usize {
                    let Some(want) = band_rows(&rv.guide, rv.hell, band) else { return settle(sim, rv, rv.hell, &[]) };
                    let rare = next_boards(sim, seat, bk, rv, &want, pm);
                    let pref: Vec<(Reverse<i64>, u8)> = rv
                        .rows
                        .iter()
                        .zip(&rare)
                        .map(|(m, &r)| {
                            (Reverse(r), move_share(SHIPPED_SHARE, *m, action_label(sim, seat, bk, VCPU, me, *m)))
                        })
                        .collect();
                    let pick = band_pick(sim, rv, &vec![false; pref.len()], &pref, band, 0.0);
                    settle(sim, rv, pick, &[])
                };
                let reach = Reach { band, of_best: true };
                decide_styled_leaf(ctx.sim, seat, view, pm, leaf, depth, peek, ctx.rng, &opts, reach, &mut policy)
            }
        };
        self.inner.record(mv);
        Action::Single(mv)
    }
}

/// The plain search under the persona's values, except that on a free decision a dead pick is
/// replaced by the best live row (`persona::settle` over the search's own root: no wider pass, no
/// second search; one fork pair when the pick is a move).
fn live_leaf(ctx: &mut DecisionCtx<'_>, pm: Mv, leaf: Leaf, depth: u32, peek: bool, opts: &crate::search::SearchOpts) -> Mv {
    let view = ctx.singles_view();
    if !crate::persona::free(ctx) {
        return decide_leaf(ctx.sim, ctx.seat, view, pm, leaf, depth, peek, ctx.rng, opts);
    }
    let mut policy = |sim: &mut Sim, rv: &mut RootValues| -> usize { settle(sim, rv, rv.hell, &[]) };
    decide_styled_leaf(ctx.sim, ctx.seat, view, pm, leaf, depth, peek, ctx.rng, opts, Reach { band: 0.0, of_best: false }, &mut policy)
}


/// A doubles value persona's band over the sparse search's root.
#[derive(Clone, Copy, Debug)]
pub enum DoublesLever {
    /// The rare joint within this band (eval units) of the best (the Maverick).
    Rare(f64),
    /// The pair-rarity band (the Remixer).
    Pair(PairBand),
}

/// The sparse doubles search under a value system (leads and forced switches included) and a
/// [`DoublesLever`], with the doubles personas' loop breaker.
pub struct DoublesValueBot {
    /// The value system (None = the shipped doubles evaluator).
    spec: Option<&'static DoublesSpec>,
    lever: DoublesLever,
    /// Per own slot: its mon (global id) and action at the previous normal turn (the pair band).
    last: [Option<(u32, &'static str)>; 2],
    bitmap: u32,
    stall: crate::persona::StallGuard,
}

impl DoublesValueBot {
    pub fn new(spec: Option<&'static DoublesSpec>, lever: DoublesLever) -> Self {
        DoublesValueBot { spec, lever, last: [None; 2], bitmap: 0, stall: Default::default() }
    }
}

/// A doubles slot submission's action as the pair table names it.
fn slot_label(sim: &mut Sim, side: u8, mon: u32, m: Mv) -> Option<&'static str> {
    if mon == EMPTY_LANE && m.move_index < 4 {
        return None;
    }
    action_label(sim, OBS, sim.battle_key, side, mon as usize, m)
}

/// The side's actives: each own slot's roster index and global mon id (None = an empty lane).
fn own_actives(sim: &mut Sim, side: u8) -> [(u32, Option<u32>); 2] {
    let slots = active_slots(sim, sim.battle_key);
    side_slots(side).map(|abs| {
        let m = slots[abs];
        (m, (m != EMPTY_LANE).then(|| sim.mon_id_phys(U256::from(side), m as usize)))
    })
}

/// A joint's pairings: each slot's line after its previous action (None = no familiar pair there).
fn line_pairings(sim: &mut Sim, side: u8, act: &[(u32, Option<u32>); 2], prev: &[Option<(u32, &'static str)>; 2], j: Joint) -> [Option<f64>; 2] {
    let labels = [slot_label(sim, side, act[0].0, j.0), slot_label(sim, side, act[1].0, j.1)];
    let line = |i: usize| {
        let (id, b) = (act[i].1?, labels[i]?);
        let (pid, a) = prev[i]?;
        (pid == id).then(|| crate::pairing::line(BattleMode::Doubles, a, b)).flatten()
    };
    [line(0), line(1)]
}

/// The doubles pair band: joints ordered by their pairing gain over the shipped pick's (each slot's
/// line, where both have a familiar pair), after adding the highest-gain joints the
/// candidate generator does not offer (at most `pb.extra`).
fn pair_joint(sim: &mut Sim, jv: &mut JointValues, side: u8, bitmap: u32, prev: &[Option<(u32, &'static str)>; 2], pb: PairBand) -> usize {
    let act = own_actives(sim, side);
    let hp = line_pairings(sim, side, &act, prev, jv.rows[jv.hell]);
    let gain = |p: [Option<f64>; 2]| -> Option<f64> {
        let mut acc = None;
        for (x, h) in p.iter().zip(&hp) {
            if let (Some(x), Some(h)) = (x, h) {
                acc = Some(acc.unwrap_or(0.0) + (x - h));
            }
        }
        acc
    };
    if pb.extra > 0 && hp.iter().any(Option::is_some) {
        let bk = sim.battle_key;
        let [a0, a1] = side_slots(side);
        let (o0, o1) = (slot_options(sim, bk, side, a0, bitmap), slot_options(sim, bk, side, a1, bitmap));
        let mut extra: Vec<(i64, Joint)> = Vec::new();
        for &x in &o0 {
            for &y in &o1 {
                if crate::doubles::twin_switch(x, y) || jv.rows.contains(&(x, y)) {
                    continue;
                }
                if let Some(g) = gain(line_pairings(sim, side, &act, prev, (x, y))).filter(|&g| g >= pb.gain) {
                    extra.push((-(100.0 * g).round() as i64, (x, y)));
                }
            }
        }
        extra.sort_by_key(|e| e.0);
        jv.add_best(sim, extra.into_iter().map(|(_, j)| j), pb.extra, pb.band, usize::MAX);
    }
    let rows = jv.rows.clone();
    let gains: Vec<Option<f64>> = rows.iter().map(|&j| gain(line_pairings(sim, side, &act, prev, j))).collect();
    pair_pick(sim, jv, &gains, pb)
}

/// A slot submission's shipped doubles share (switches, rests and empty lanes last).
fn slot_share(sim: &mut Sim, side: u8, mon: u32, m: Mv) -> u8 {
    if mon == EMPTY_LANE {
        return u8::MAX;
    }
    move_share(DOUBLES_SHIPPED_SHARE, m, slot_label(sim, side, mon, m))
}

impl Bot for DoublesValueBot {
    fn decide(&mut self, ctx: &mut DecisionCtx<'_>) -> Action {
        let (sim, side) = (&mut *ctx.sim, ctx.seat.cpu);
        let bk = sim.battle_key;
        let (lever, bitmap, prev) = (self.lever, self.bitmap, self.last);
        let normal = matches!(lever, DoublesLever::Pair(_)) && turn_id(sim, bk) > 0 && chomp_engine::Engine::getBattleContext(&mut sim.world, bk).playerSwitchForTurnFlag == 2;
        let vetoed = self.stall.vetoes(sim);
        let mut policy = |sim: &mut Sim, jv: &mut JointValues| -> usize {
            let pick = match lever {
                DoublesLever::Pair(pb) => pair_joint(sim, jv, side, bitmap, &prev, pb),
                DoublesLever::Rare(band) => rare_joint(sim, jv, side, bitmap, band),
            };
            crate::persona::avoid(sim, jv, pick, &vetoed)
        };
        let (a, c) = crate::doubles::sparse_styled_with(sim, bk, side, &mut self.bitmap, self.spec, &mut policy);
        self.stall.record((a, c));
        if normal {
            let act = own_actives(sim, side);
            let labels = [slot_label(sim, side, act[0].0, a), slot_label(sim, side, act[1].0, c)];
            self.last = [0, 1].map(|i| act[i].1.map(|id| (id, labels[i].unwrap_or("?"))));
        }
        Action::Slots([a, c])
    }
}

/// The band pick over joints ordered by their rarer move's share, then the other's. The rarest
/// legal joints the candidate generator does not offer join the root first (at most
/// `doubles::EXTRA_JOINTS`). A joint of two switches or rests is never traded.
fn rare_joint(sim: &mut Sim, jv: &mut JointValues, side: u8, bitmap: u32, band: f64) -> usize {
    let bk = sim.battle_key;
    let slots = active_slots(sim, bk);
    let [a0, a1] = side_slots(side);
    let (m0, m1) = (slots[a0], slots[a1]);
    let pref = |sim: &mut Sim, j: Joint| -> (u8, u8) {
        let (x, y) = (slot_share(sim, side, m0, j.0), slot_share(sim, side, m1, j.1));
        (x.min(y), x.max(y))
    };
    let hell_pref = pref(sim, jv.rows[jv.hell]);
    if hell_pref.0 == u8::MAX {
        return jv.hell;
    }
    let (o0, o1) = (slot_options(sim, bk, side, a0, bitmap), slot_options(sim, bk, side, a1, bitmap));
    let mut extra: Vec<((u8, u8), Joint)> = Vec::new();
    for &x in &o0 {
        for &y in &o1 {
            if crate::doubles::twin_switch(x, y) {
                continue;
            }
            let p = pref(sim, (x, y));
            if p < hell_pref && !jv.rows.contains(&(x, y)) {
                extra.push((p, (x, y)));
            }
        }
    }
    extra.sort_by_key(|e| e.0);
    jv.add_best(sim, extra.into_iter().map(|(_, j)| j), crate::doubles::EXTRA_JOINTS, band, usize::MAX);
    let rows = jv.rows.clone();
    let prefs: Vec<(u8, u8)> = rows.iter().map(|&j| pref(sim, j)).collect();
    band_pick(sim, jv, &vec![false; prefs.len()], &prefs, band, 0.0)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::evaluator::HELL_WEIGHTS;
    use crate::game::{play, OnExecute, Turn};
    use crate::jsrng::JsRng;
    use crate::search::{decide_with, SearchOpts};
    use crate::view::capture_view;

    /// The doubles Maverick's unlocked loadouts swap each fifth move in for the default move the
    /// shipped search plays least.
    #[test]
    fn unlocked_loadouts_drop_the_least_played_default() {
        let roster = crate::testutil::roster();
        let names = |v: Values, mon: &str| -> Vec<String> {
            let m = roster.mons.iter().find(|m| m.name == mon).expect("mon in roster");
            v.loadout(m).expect("an unlocked loadout").iter().map(|&i| m.catalog[i].name.clone()).collect()
        };
        assert_eq!(names(Values::MaverickDoubles, "Malalien"), ["Federal Investigation", "Negative Thoughts", "Infinite Love", "Foul Language"]);
        assert_eq!(names(Values::MaverickDoubles, "Ghouliath"), ["Eternal Grudge", "Infernal Flame", "Osteoporosis", "Grave Affliction"]);
        let gorillax = roster.mons.iter().find(|m| m.name == "Gorillax").unwrap();
        assert_eq!(Values::MaverickDoubles.loadout(gorillax), None);
    }

    /// On the same drafts, the Remixer's lines pair more rarely under the field's table than the
    /// shipped search's (a mean over the familiar lines its seat plays).
    #[test]
    fn the_remixer_pairs_its_moves_more_rarely() {
        let book = crate::testutil::book();
        let ship = crate::config::Pilot::named("search-shipped");
        let mean_pairing = |pilot: &str| -> f64 {
            let cand = crate::config::Pilot::named(pilot);
            let matches = crate::testutil::basket(BattleMode::Singles, 6, &[[cand, ship]], false);
            let (mut sum, mut n) = (0.0, 0);
            for m in &matches {
                let mut last: Option<(u32, &'static str)> = None;
                play(m, book, &mut OnExecute(|sim: &mut Sim, turn: &Turn| {
                    let Some(mv) = turn.mv(0).filter(|_| turn.t > 0 && turn.flag == 2) else { return };
                    let (seat, bk) = (Seat { cpu: 0 }, sim.battle_key);
                    let view = capture_view(sim, seat, bk);
                    let b = action_label(sim, seat, bk, VCPU, view.cpu_active, mv).unwrap_or("?");
                    let id = view.cpu_active_id;
                    if let Some(s) = last.filter(|l| l.0 == id).and_then(|(_, a)| crate::pairing::line(BattleMode::Singles, a, b)) {
                        sum += s;
                        n += 1;
                    }
                    last = Some((id, b));
                }));
            }
            assert!(n > 50, "too few lines: {n}");
            sum / n as f64
        };
        let (remixer, shipped) = (mean_pairing("remixer"), mean_pairing("search-shipped"));
        assert!(remixer > shipped + 0.05, "remixer {remixer:.3} vs shipped {shipped:.3}");
    }

    /// A value system equal to the shipped evaluator (no extra lanes, maximin) decides exactly as
    /// the shipped search, so a value persona differs from it only by its own values.
    #[test]
    fn shipped_values_play_the_shipped_search() {
        let book = crate::testutil::book();
        let ship = crate::config::Pilot::named("search-shipped");
        let matches = crate::testutil::basket(BattleMode::Singles, 4, &[[ship; 2]], false);
        let spec = ValueSpec { w: HELL_WEIGHTS, hp_sqrt: 0.0, risk: 0.0 };
        let mut checked = 0;
        for m in &matches {
            play(m, book, &mut OnExecute(|sim: &mut Sim, turn: &Turn| {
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
