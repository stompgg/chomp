//! Plan personas (prototype): multi-turn plans run through the tolerance band over the PEEKING
//! shipped Hell search (`persona.rs`).
//!
//! A plan ([`PlanDef`]) is data plus small predicates: which pieces it binds on the board
//! (`enable`), the current step's preference/forbid rule (`step`), and how a turn arms, pays off or
//! aborts it (`pick` on the own decision, `check` at the next decision, `observe` right after both
//! seats commit). Plans bind ROLES ([`ROLES`]: status source, cash-in, field setter/user, charge
//! and release, trap per habit), not mons, so any team member that fills a role enrolls; a new mon
//! joins by adding rows. Mon-specific mechanics (Chronoffense, Baselight) stay name-keyed roles. Steps go through
//! the same band as the play styles, so a step never costs more than `delta` against Hell's best
//! row (`cat` for forbids).
//!
//! Selection runs at plan boundaries only: each enabled instance is rolled out for a few turns
//! against a player model (blind, on fresh salts) next to a plain-Hell rollout of the same turns.
//! An instance qualifies if it reaches its payoff in every rollout and gives up at most `eps`; the
//! best by (flavour, gain) starts. Selection never sees the reveal.
//!
//! Habits come from the opponent's past actions only ([`Habits`], fed by `Bot::observe`). A trap
//! role that the reveal would make free (Rock Pull, parked) is `reserved`: outside its own step it is
//! forbidden, and inside the step it is committed from BLIND root values, so the reveal cannot
//! decide whether the trap is sprung.
//!
//! With no plan running and no reserved move on the active, the persona is the shipped search.

use std::cell::Cell;
use std::cmp::Reverse;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::time::{Duration, Instant};

use chomp_engine::Engine;
use chomp_engine::Enums::Type;
use chomp_rt::{Address, B256, U256};

use crate::bot::{Action, BotConfig, Bot, DecisionCtx};
use crate::bots::{self, SearchBot};
use crate::evaluator::{score_state, HELL_WEIGHTS};
use crate::jsrng::{derive, random_salt, JsRng};
use crate::roster::addr_of;
use crate::persona::{add_decide_time, band_pick, note_free_decision};
use crate::search::{decide_styled, decide_with, RootValues, MUNCH_SINGLES, MUNCH_SINGLES_DEPTH};
use crate::sim::{HypoMove, Sim};
use crate::view::{
    capture_view, decode_meta, mon_current_stamina, mon_skip_turn, move_slot, slot_is_damaging, turn_id, BattleView, Mv, Seat, NO_OP_INDEX, SWITCH_MOVE_INDEX,
    VCPU,
};

// ── Board: what plan predicates read ─────────────────────────────────────────────────────────

/// One decision's view of the pieces plans care about (CPU perspective).
pub struct Board {
    pub turn: u64,
    /// Own active / opposing active.
    pub me: usize,
    pub opp: usize,
    pub own_alive: Vec<bool>,
    pub opp_alive: Vec<bool>,
    pub opp_hp: Vec<i64>,
    /// Status class per opposing mon (0 none, 1 burn, 2 frostbite, 3 sleep, 4 panic, 5 zap, 6 blessed).
    pub opp_status: Vec<u8>,
    /// Per opposing mon: the own mon that was in front when its current status appeared.
    pub status_src: Vec<Option<usize>>,
    /// Own team's equipped move names per lane, whether each lane deals damage, its base power.
    pub lanes: Vec<Lanes>,
    pub damaging: Vec<[bool; 4]>,
    pub power: Vec<[u32; 4]>,
    /// The opposing mon that will be in front when moves land (the peeked switch target when the
    /// opponent is switching), and each own lane's type effectiveness against it (4 = neutral, 0 = immune).
    pub front: usize,
    pub eff: Vec<[i64; 4]>,
    /// Per lane of the own active: a one-turn engine simulation against the revealed opposing move
    /// takes HP off the opposing side (immunities, Blessed, entry abilities, a cured prime all
    /// show up here). Filled on free decisions while a plan runs; all true otherwise.
    pub lands: [bool; 4],
    pub own_hp: Vec<i64>,
    pub own_max: Vec<i64>,
    /// Own active: stamina, and whether it skips this turn (Zap / sleep).
    pub me_stamina: i64,
    pub me_skip: bool,
    /// Own active carries net positive stat boosts.
    pub me_boosted: bool,
    pub field: FieldState,
    /// Per own mon: turns since its Chronoffense anchor (None = not anchored).
    pub chrono: Vec<Option<u64>>,
    /// Per own mon: Baselight level; King's Leisure up; Rise From The Grave still unused.
    pub baselight: Vec<u8>,
    pub leisure: Vec<bool>,
    pub rise_ready: Vec<bool>,
    /// Nine Nine Nine's crit window is this turn (own side).
    pub crit: bool,
    /// Lightning effectiveness on the opposing / own active (product over both types, 4 = neutral).
    pub opp_lightning: i64,
    pub own_lightning: i64,
}

impl Board {
    pub fn lane(&self, mon: usize, name: &str) -> Option<u8> {
        self.lanes.get(mon)?.iter().position(|n| *n == Some(name)).map(|l| l as u8)
    }

    /// The first living own mon carrying `name`, with its lane.
    pub fn find(&self, name: &str) -> Option<(usize, u8)> {
        (0..self.lanes.len()).filter(|&m| self.own_alive[m]).find_map(|m| self.lane(m, name).map(|l| (m, l)))
    }

    /// A damaging lane that will connect with the mon in front: simulated for the active, and for
    /// a benched mon (which cannot be simulated from the front) no type immunity.
    pub fn connects(&self, mon: usize, lane: u8) -> bool {
        let l = lane as usize;
        self.damaging[mon][l] && if mon == self.me { self.lands[l] } else { self.eff[mon][l] > 0 }
    }

    fn hp_frac(&self, mon: usize) -> f64 {
        self.own_hp[mon] as f64 / self.own_max[mon].max(1) as f64
    }

    /// Own side (virtual 1) owns the storm / Chain Expansion.
    pub fn storm_left(&self) -> u8 {
        self.field.storm.filter(|s| s.0 == 1).map_or(0, |s| s.1)
    }

    pub fn chain_charges(&self) -> u8 {
        self.field.chain.filter(|c| c.0 == 1).map_or(0, |c| c.1)
    }
}

// ── Field and charge reads (existing Engine getters; sides are virtual: 0 opponent, 1 CPU) ────────

#[derive(Clone, Debug, Default)]
pub struct FieldState {
    /// Storm: (caster side, rounds left).
    pub storm: Option<(u8, u8)>,
    /// Overclock rounds left per side (0 = none).
    pub overclock: [u8; 2],
    /// Chain Expansion: (owner side, charges left).
    pub chain: Option<(u8, u8)>,
    /// Pending Rise From The Grave revivals: (side, mon).
    pub reviving: Vec<(u8, usize)>,
}

fn virt(seat: Seat, phys: u64) -> u8 {
    u64::try_from(seat.phys(phys as u8)).unwrap_or(0) as u8
}

fn low(d: B256, shift: u32, bits: u32) -> u64 {
    let v = chomp_rt::b256_to_u256(d) >> shift;
    (v & ((U256::from(1u64) << bits) - U256::from(1u64))).wrapping_to::<u64>()
}

pub fn read_field(sim: &mut Sim, seat: Seat, bk: B256) -> FieldState {
    let (effects, _) = Engine::getEffects(&mut sim.world, bk, U256::from(2u64), U256::from(2u64));
    let (storm, oc, chain, rise) = (addr_of("Storm"), addr_of("Overclock"), addr_of("ChainExpansion"), addr_of("RiseFromTheGrave"));
    let mut f = FieldState::default();
    for e in effects {
        let d = e.data;
        if e.effect == storm {
            f.storm = Some((virt(seat, low(d, 8, 8)), low(d, 0, 8) as u8));
        } else if e.effect == oc {
            f.overclock[virt(seat, low(d, 0, 8)) as usize & 1] = low(d, 8, 8) as u8;
        } else if e.effect == chain {
            f.chain = Some((virt(seat, low(d, 0, 64)), low(d, 128, 64) as u8));
        } else if e.effect == rise {
            f.reviving.push((virt(seat, low(d, 6, 6)), low(d, 0, 6) as usize));
        }
    }
    f
}

pub fn mon_effect(sim: &mut Sim, seat: Seat, bk: B256, vp: u8, mon: usize, effect: Address) -> Option<B256> {
    let (exists, _, data) = Engine::getEffectData(&mut sim.world, bk, seat.phys(vp), U256::from(mon as u64), effect);
    exists.then_some(data)
}

fn lightning_on(sim: &mut Sim, seat: Seat, bk: B256, vp: u8, mon: usize) -> i64 {
    let (t1, t2) = crate::view::mon_types(sim, seat, bk, vp, mon);
    let e = |t: Type| crate::view::type_effectiveness(Type::Lightning, t, 2);
    e(t1) * if t2 == Type::None { 2 } else { e(t2) }
}

/// One silent turn on a scratch fork: the own active uses `lane` (the CPU is the virtual side 1)
/// against `opp` (a rest when unknown). Did the opposing side lose HP? A turn on which the own
/// active falls before acting reads as no: a payoff is held (and the mon free to leave) rather
/// than thrown into a KO.
fn lands(sim: &mut Sim, seat: Seat, bk: B256, n_opp: usize, lane: u8, opp: Option<Mv>) -> bool {
    let hp = |sim: &mut Sim, k: B256| -> i64 { (0..n_opp).map(|m| crate::view::mon_current_hp(sim, seat, k, 0, m).max(0)).sum() };
    let before = hp(sim, bk);
    let own = HypoMove { move_index: lane, salt: 1, extra_data: 0 };
    let o = opp.unwrap_or(Mv { move_index: NO_OP_INDEX, extra_data: 0 });
    let theirs = HypoMove { move_index: o.move_index, salt: 2, extra_data: o.extra_data };
    let (p0, p1) = if seat.cpu == 1 { (theirs, own) } else { (own, theirs) };
    let r = catch_unwind(AssertUnwindSafe(|| sim.apply_hypothetical_from(bk, Some(p0), Some(p1))));
    match r {
        Ok(fork) => {
            let after = hp(sim, fork);
            sim.dispose_fork(fork);
            after < before
        }
        Err(_) => {
            sim.world.reset_transient();
            true
        }
    }
}

fn kv(sim: &mut Sim, bk: B256, key: u64) -> u64 {
    Engine::getGlobalKV(&mut sim.world, bk, key).wrapping_to::<u64>()
}

/// Turns since `mon`'s Chronoffense anchor, as the move would count them this turn.
pub fn chrono_elapsed(sim: &mut Sim, seat: Seat, bk: B256, vp: u8, mon: usize, turn: u64) -> Option<u64> {
    use chomp_rt::Token;
    let key = chomp_rt::b256_to_u256(chomp_rt::keccak256_abi(&[
        Token::Address(addr_of("Chronoffense")),
        Token::Uint(seat.phys(vp), 256),
        Token::Uint(U256::from(mon as u64), 256),
    ]))
    .wrapping_to::<u64>();
    let v = kv(sim, bk, key);
    (v != 0).then(|| turn.saturating_sub(v - 1))
}

/// Nine Nine Nine's 90% crit applies to `vp`'s moves this turn.
pub fn crit_window(sim: &mut Sim, seat: Seat, bk: B256, vp: u8, turn: u64) -> bool {
    let key = chomp_engine::mons::ekineki::NineNineNineLib::_getKey(seat.phys(vp));
    let v = kv(sim, bk, key);
    v != 0 && v == turn
}

const STATUS_FROSTBITE: u8 = 2;
const STATUS_SLEEP: u8 = 3;
const STATUS_ZAP: u8 = 5;
const STATUS_BLESSED: u8 = 6;

fn status_class(sim: &mut Sim, seat: Seat, bk: chomp_rt::B256, vp: u8, mon: usize) -> u8 {
    u64::try_from(Engine::getMonStatusClass(&mut sim.world, bk, seat.phys(vp), U256::from(mon as u64))).unwrap_or(0) as u8
}

// ── Habit tracker (history only) ─────────────────────────────────────────────────────────────

/// The opponent's past free-turn actions. Fed by `Bot::observe` after the turn was committed, so a
/// habit never includes the move being revealed this turn.
#[derive(Clone, Default)]
pub struct Habits {
    /// (opposing active when it acted, its action), oldest first.
    pub log: Vec<(usize, Mv)>,
}

impl Habits {
    fn recent(&self, window: usize) -> &[(usize, Mv)] {
        &self.log[self.log.len().saturating_sub(window)..]
    }

    pub fn rests(&self, window: usize) -> usize {
        self.recent(window).iter().filter(|(_, m)| m.move_index == NO_OP_INDEX).count()
    }

    pub fn switches(&self, window: usize) -> usize {
        self.recent(window).iter().filter(|(_, m)| m.move_index == SWITCH_MOVE_INDEX).count()
    }

    /// `mon`'s last regular move, if at least `n` of its last `of` regular moves were that move.
    pub fn repeat(&self, mon: usize, n: usize, of: usize) -> Option<u8> {
        let mine: Vec<u8> =
            self.log.iter().rev().filter(|(a, m)| *a == mon && m.move_index < 4).map(|(_, m)| m.move_index).take(of).collect();
        let last = *mine.first()?;
        (mine.iter().filter(|&&l| l == last).count() >= n).then_some(last)
    }
}

// ── Roles: what a move does for a plan (data; new mons enroll by adding rows) ─────────────────

/// A field a setter installs and a user profits from.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Fld {
    Storm,
    Overclock,
    Chain,
}

/// A mon-specific charge-up mechanic.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Chg {
    Chrono,
    Nines,
    Baselight,
    Rise,
}

/// The habit a trap punishes.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Habit {
    Repeat,
    Rest,
    Switch,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Role {
    /// Inflicts status `class` on the opposing active with `chance`% (a move may list several).
    Status(u8, u8),
    /// Pays off on a statused target: `Some(class)` = that class only.
    CashIn(Option<u8>),
    /// Costs the user the same share of its current HP it takes from the target: a gain only while
    /// the target has more HP left than the user.
    Mutual,
    SetField(Fld),
    UseField(Fld),
    /// Forces the opposing active out / pivots the own active out.
    ForceSwitch,
    SelfPivot,
    Trap(Habit),
    /// A curated self-setup move (the Sweeper's tool), recognised by name so a pinned loadout can
    /// put it in any lane.
    Setup,
    /// Lowers the opposing mon's stats.
    Debuff,
    /// Heals or protects the own side.
    Guard,
    /// Pays off on a later turn (a timer, a stored hit, a lingering field).
    Delayed,
    /// Installs a battlefield-wide effect.
    Global,
    /// Spends the user's own HP or life for damage or a debuff.
    Sacrifice,
    /// Charge-up pieces: build, release, and moves that spend the charge early.
    Charge(Chg),
    Release(Chg),
    Spend(Chg),
}

const STATUS_BURN: u8 = 1;
const STATUS_PANIC: u8 = 4;

/// Move name → roles. Somniphobia has no trap role: Hell already plays it as a rest trap.
pub static ROLES: &[(&str, Role)] = &[
    ("Chill Out", Role::Status(STATUS_FROSTBITE, 100)),
    ("Wither Away", Role::Status(STATUS_PANIC, 100)),
    ("Contagious Slumber", Role::Status(STATUS_SLEEP, 100)),
    ("Modal Bolt", Role::Status(STATUS_BURN, 50)),
    ("Modal Bolt", Role::Status(STATUS_FROSTBITE, 50)),
    ("Modal Bolt", Role::Status(STATUS_ZAP, 50)),
    ("Volatile Punch", Role::Status(STATUS_BURN, 25)),
    ("Volatile Punch", Role::Status(STATUS_FROSTBITE, 25)),
    ("Infernal Flame", Role::Status(STATUS_BURN, 30)),
    ("Set Ablaze", Role::Status(STATUS_BURN, 30)),
    ("Deep Freeze", Role::CashIn(Some(STATUS_FROSTBITE))),
    ("Grave Affliction", Role::CashIn(None)),
    ("Grave Affliction", Role::Mutual),
    ("Summon Storm", Role::SetField(Fld::Storm)),
    ("Cloud Strike", Role::UseField(Fld::Storm)),
    ("Dual Shock", Role::SetField(Fld::Overclock)),
    ("Mega Star Blast", Role::UseField(Fld::Overclock)),
    ("Chain Expansion", Role::SetField(Fld::Chain)),
    ("Pistol Squat", Role::ForceSwitch),
    ("Round Trip", Role::SelfPivot),
    ("Hit And Dip", Role::SelfPivot),
    ("Invoke Taboo", Role::Trap(Habit::Repeat)),
    ("Hard Reset", Role::Trap(Habit::Rest)),
    ("Rock Pull", Role::Trap(Habit::Switch)),
    ("Chronoffense", Role::Charge(Chg::Chrono)),
    ("Chronoffense", Role::Release(Chg::Chrono)),
    ("Nine Nine Nine", Role::Charge(Chg::Nines)),
    ("Renormalize", Role::Charge(Chg::Baselight)),
    ("Unbounded Strike", Role::Release(Chg::Baselight)),
    ("Brightback", Role::Spend(Chg::Baselight)),
    ("Eternal Grudge", Role::Charge(Chg::Rise)),
    // Status chances on damaging moves (EFFECT_ACCURACY / ZAP_ACCURACY in moves.csv).
    ("Negative Thoughts", Role::Status(STATUS_PANIC, 10)),
    ("Infinite Love", Role::Status(STATUS_SLEEP, 10)),
    ("Electrocute", Role::Status(STATUS_ZAP, 10)),
    ("Mega Star Blast", Role::Status(STATUS_ZAP, 30)),
    ("Scary Numbers", Role::Status(STATUS_PANIC, 20)),
    ("Thunderclap", Role::Status(STATUS_ZAP, 20)),
    ("Cloud Strike", Role::Status(STATUS_FROSTBITE, 10)),
    ("Quickstorm", Role::Status(STATUS_ZAP, 100)),
    ("Big Bellow", Role::Debuff),
    ("Honey Bribe", Role::Debuff),
    ("Eternal Grudge", Role::Debuff),
    ("Iron Wall", Role::Guard),
    ("Gilded Recovery", Role::Guard),
    ("Snack Break", Role::Guard),
    ("Holy Molt", Role::Guard),
    ("Sanctify", Role::Guard),
    ("Q5", Role::Delayed),
    ("Grand Respite", Role::Delayed),
    ("Somniphobia", Role::Delayed),
    ("Old Vengeance", Role::Delayed),
    ("Hard Reset", Role::Delayed),
    ("Chain Expansion", Role::Global),
    ("Summon Storm", Role::Global),
    ("Dual Shock", Role::Global),
    ("Hard Reset", Role::Global),
    ("Somniphobia", Role::Global),
    ("Eternal Grudge", Role::Sacrifice),
    ("Bull Rush", Role::Sacrifice),
    ("Foul Language", Role::Sacrifice),
    // The heuristic's curated setup moves (`heuristic::better_cpu_config`), by name.
    ("Initialize", Role::Setup),
    ("Triple Think", Role::Setup),
    ("Loop", Role::Setup),
    ("Deadlift", Role::Setup),
    ("Heat Beacon", Role::Setup),
    ("Iron Wall", Role::Setup),
    ("Nine Nine Nine", Role::Setup),
    ("Hard Reset", Role::Setup),
];

pub fn roles_of(name: &str) -> impl Iterator<Item = Role> + '_ {
    ROLES.iter().filter(move |(n, _)| *n == name).map(|(_, r)| *r)
}

/// Equipped move names per own mon (static for a battle).
pub type Lanes = [Option<&'static str>; 4];

fn lane_has(l: &Lanes, pred: &dyn Fn(Role) -> bool) -> Option<u8> {
    l.iter().position(|n| n.is_some_and(|n| roles_of(n).any(pred))).map(|i| i as u8)
}

pub fn team_has(team: &[Lanes], pred: &dyn Fn(Role) -> bool) -> bool {
    team.iter().any(|l| lane_has(l, pred).is_some())
}

/// Chance a move inflicts some status (`class` = Some: that class only).
fn status_chance(name: &str, class: Option<u8>) -> u32 {
    roles_of(name)
        .filter_map(|r| match r {
            Role::Status(c, p) if class.is_none_or(|k| k == c) => Some(p as u32),
            _ => None,
        })
        .sum()
}

/// A primer must land a paying status at least this often (summed over classes; 50 cost a point
/// with lower payoff on the Alchemist team).
const PRIMER_CHANCE: u32 = 100;

fn is_primer(name: &str, class: Option<u8>) -> bool {
    let min = std::env::var("PLAN_PRIMER_CHANCE").ok().and_then(|v| v.parse().ok()).unwrap_or(PRIMER_CHANCE);
    status_chance(name, class) >= min
}

impl Board {
    /// Living own mons' lanes with a role matching `pred`: (mon, lane).
    pub fn pieces(&self, pred: &dyn Fn(Role) -> bool) -> Vec<(usize, u8)> {
        let mut out = Vec::new();
        for m in (0..self.lanes.len()).filter(|&m| self.own_alive[m]) {
            for (i, n) in self.lanes[m].iter().enumerate() {
                if n.is_some_and(|n| roles_of(n).any(pred)) {
                    out.push((m, i as u8));
                }
            }
        }
        out
    }

    fn lane_role(&self, mon: usize, pred: &dyn Fn(Role) -> bool) -> Option<u8> {
        lane_has(self.lanes.get(mon)?, pred)
    }
}

// ── Plan records ─────────────────────────────────────────────────────────────────────────────

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Family {
    Prime,
    Trap,
    Field,
    Charge,
    Setup,
}

/// What a rollout must reach for an instance to start.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Reach {
    /// The payoff, or the cash-in fired and still pending.
    Cash,
    /// The trap was set.
    Fired,
    /// The charge / field is up and the plan still running (its payoff lies past the rollout).
    Set,
}

/// An action a step prefers or forbids.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Act {
    Lane(u8),
    SwitchTo(usize),
    AnySwitch,
    Rest,
}

impl Act {
    fn matches(self, m: Mv) -> bool {
        match self {
            Act::Lane(l) => m.move_index == l,
            Act::SwitchTo(t) => m.move_index == SWITCH_MOVE_INDEX && m.extra_data as usize == t,
            Act::AnySwitch => m.move_index == SWITCH_MOVE_INDEX,
            Act::Rest => m.move_index == NO_OP_INDEX,
        }
    }
}

/// The current step's rule. `prefer` is ordered (first = most preferred).
#[derive(Clone, Debug, Default)]
pub struct Step {
    pub prefer: Vec<Act>,
    pub forbid: Vec<Act>,
    /// Commit to `prefer` from BLIND root values (a trap the reveal would otherwise decide).
    pub blind: bool,
}

/// A plan bound to board pieces.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Inst {
    /// The opposing mon the plan works on.
    pub target: usize,
    /// Optional first piece (primer / field setter), then the main piece (cash-in / trap / field
    /// user / charge): (own mon, lane).
    pub primer: Option<(usize, u8)>,
    pub piece: (usize, u8),
    /// Plan-specific value (the tabooed move; the cash-in's status class, `ANY_STATUS` = any).
    pub lane: u8,
}

const ANY_STATUS: u8 = 0xFF;

/// A running plan.
#[derive(Clone, Debug)]
pub struct Run {
    pub def: usize,
    pub inst: Inst,
    /// Free decisions since the plan started.
    pub age: u32,
    /// Consecutive decisions whose step preference was not taken / target absent.
    pub blocked: u32,
    pub absent: u32,
    /// The prime was seen / the charged mon was seen KO'd.
    pub primed_seen: bool,
    /// Turn the plan's set-up landed (trap set / field up / charge anchored).
    pub armed: Option<u64>,
    /// A cash-in this turn: the target's HP before it, and whether a different mon primed it.
    pub cash: Option<(i64, bool)>,
    /// The charge the cash-in released (Chronoffense: turns elapsed).
    pub charge: u64,
    /// Pre-turn context of the last free decision: (own active, opposing active).
    pub at: (usize, usize),
}

impl Run {
    fn new(def: usize, inst: Inst, at: (usize, usize)) -> Run {
        Run { def, inst, age: 0, blocked: 0, absent: 0, primed_seen: false, armed: None, cash: None, charge: 0, at }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum End {
    Paid { cross: bool },
    Abort(Cause),
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Cause {
    Horizon,
    TargetKo,
    PieceKo,
    Cleansed,
    TargetLeft,
    Blocked,
    CashMissed,
    HabitStopped,
    TrapMissed,
    FieldGone,
    Early,
}

pub const CAUSES: [(Cause, &str); N_CAUSES] = [
    (Cause::Horizon, "horizon"),
    (Cause::TargetKo, "target-ko"),
    (Cause::PieceKo, "piece-ko"),
    (Cause::Cleansed, "cleansed"),
    (Cause::TargetLeft, "target-left"),
    (Cause::Blocked, "blocked"),
    (Cause::CashMissed, "cash-missed"),
    (Cause::HabitStopped, "habit-stopped"),
    (Cause::TrapMissed, "trap-missed"),
    (Cause::FieldGone, "field-gone"),
    (Cause::Early, "early-release"),
];
pub const N_CAUSES: usize = 11;

fn cause_idx(c: Cause) -> usize {
    CAUSES.iter().position(|(x, _)| *x == c).unwrap()
}

/// A plan: data plus small predicates. New families add entries here.
pub struct PlanDef {
    pub name: &'static str,
    pub family: Family,
    /// Free decisions the plan has to pay off.
    pub horizon: u32,
    /// Free decisions before the same plan may start again.
    pub cooldown: u32,
    /// The team fills the plan's roles (auto-pick).
    pub support: fn(&[Lanes]) -> bool,
    /// Roles only this plan's own step may use.
    pub reserved: fn(Role) -> bool,
    pub enable: fn(&Board, &Habits) -> Vec<Inst>,
    pub step: fn(&Board, &Run) -> Step,
    /// At the next decision, on the post-turn board.
    pub check: fn(&Board, &Habits, &mut Run) -> Option<End>,
    /// Right after the own decision, on the pre-turn board: did the main piece fire?
    pub pick: fn(&Board, &mut Run, Mv) -> bool,
    /// Right after both seats committed: (own move, opposing move, turn).
    pub observe: fn(&mut Run, Mv, Option<Mv>, u64) -> Option<End>,
    pub reach: Reach,
    /// Selection preference among instances that clear the gate (higher first).
    pub flavour: fn(&Board, &Inst) -> u8,
}

fn no_flavour(_: &Board, _: &Inst) -> u8 {
    0
}

fn no_reserved(_: Role) -> bool {
    false
}

fn no_pick(_: &Board, _: &mut Run, _: Mv) -> bool {
    false
}

/// A cash-in by a different mon than the primer: the line the depth-3 search does not play itself.
fn cross_mon(b: &Board, i: &Inst) -> u8 {
    let primer = i.primer.map(|p| p.0).or(b.status_src[i.target]);
    (primer != Some(i.piece.0)) as u8
}

fn none_observe(_: &mut Run, _: Mv, _: Option<Mv>, _: u64) -> Option<End> {
    None
}

/// Prefer a lane on `mon`, switching to it first if it is not in front.
fn use_piece(b: &Board, (mon, lane): (usize, u8)) -> Act {
    if b.me == mon {
        Act::Lane(lane)
    } else {
        Act::SwitchTo(mon)
    }
}

/// Record a hit; the next decision checks the opposing team lost HP (a switch-in takes it too).
fn mark_hit(b: &Board, r: &mut Run) -> bool {
    r.inst.target = b.opp;
    r.cash = Some((b.opp_hp.iter().map(|h| h.max(&0)).sum(), false));
    true
}

fn hit_landed(b: &Board, r: &mut Run) -> Option<End> {
    let (before, _) = r.cash.take()?;
    let now: i64 = b.opp_hp.iter().map(|h| h.max(&0)).sum();
    Some(if now < before { End::Paid { cross: false } } else { End::Abort(Cause::CashMissed) })
}

/// Record a cash-in against the opposing active; the next decision checks it landed.
fn mark_cash(b: &Board, r: &mut Run, cross: bool) -> bool {
    r.inst.target = b.opp;
    r.cash = Some((b.opp_hp[b.opp], cross));
    true
}

/// The cash-in recorded last turn landed: the target lost HP (or `strict`: a third of it) or fell.
fn cash_landed(b: &Board, r: &mut Run, strict: bool) -> Option<End> {
    let (before, cross) = r.cash.take()?;
    let t = r.inst.target;
    let hp = b.opp_hp[t];
    let landed = !b.opp_alive[t] || if strict { (before - hp) * 3 >= before } else { hp < before };
    Some(if landed { End::Paid { cross } } else { End::Abort(Cause::CashMissed) })
}

// Prime, then cash in: any status source, then any status-conditional cash-in.

fn statused(b: &Board, t: usize) -> bool {
    b.opp_status[t] != 0 && b.opp_status[t] != STATUS_BLESSED
}

/// A mutual cash-in (Grave Affliction) only trades up: the target has more HP left than the user.
fn trades_up(b: &Board, i: &Inst) -> bool {
    let (m, l) = i.piece;
    let mutual = b.lanes[m][l as usize].is_some_and(|n| roles_of(n).any(|r| r == Role::Mutual));
    !mutual || b.opp_hp[i.target] > b.own_hp[m]
}

fn prime_ready(b: &Board, i: &Inst) -> bool {
    if i.lane == ANY_STATUS {
        statused(b, i.target)
    } else {
        b.opp_status[i.target] == i.lane
    }
}

/// Instances for cash-ins whose class filter passes `specific` (Some = one class, None = any).
fn enable_prime(b: &Board, specific: bool) -> Vec<Inst> {
    let t = b.opp;
    if !b.opp_alive[t] {
        return vec![];
    }
    let mut out = Vec::new();
    for (m, l) in b.pieces(&|r| matches!(r, Role::CashIn(c) if c.is_some() == specific)) {
        let class = b.lanes[m][l as usize].and_then(|n| roles_of(n).find_map(|r| if let Role::CashIn(c) = r { Some(c) } else { None }));
        let class = class.flatten();
        let inst = Inst { target: t, primer: None, piece: (m, l), lane: class.unwrap_or(ANY_STATUS) };
        if !trades_up(b, &inst) {
            continue;
        }
        if prime_ready(b, &inst) {
            out.push(inst);
            continue;
        }
        if b.opp_status[t] != 0 {
            continue;
        }
        for p in b.pieces(&|r| matches!(r, Role::Status(..))) {
            if b.lanes[p.0][p.1 as usize].is_some_and(|n| is_primer(n, class)) {
                out.push(Inst { primer: Some(p), ..inst });
            }
        }
    }
    out
}

fn enable_prime_one(b: &Board, _: &Habits) -> Vec<Inst> {
    enable_prime(b, true)
}

fn enable_prime_any(b: &Board, _: &Habits) -> Vec<Inst> {
    enable_prime(b, false)
}

/// A cash-in with a primer on ANOTHER mon: prime plans run cross-mon only (`cross_mon`; the
/// same-mon line, e.g. Pengym's Chill Out into Deep Freeze, is one the shipped search already plays).
fn support_prime(team: &[Lanes], specific: bool) -> bool {
    team.iter().enumerate().any(|(cm, cl)| {
        cl.iter().flatten().any(|n| {
            roles_of(n).any(|r| match r {
                Role::CashIn(c) if c.is_some() == specific => team
                    .iter()
                    .enumerate()
                    .any(|(pm, pl)| pm != cm && pl.iter().flatten().any(|p| is_primer(p, c))),
                _ => false,
            })
        })
    })
}

fn support_prime_one(t: &[Lanes]) -> bool {
    support_prime(t, true)
}

fn support_prime_any(t: &[Lanes]) -> bool {
    support_prime(t, false)
}

fn prime_step(b: &Board, r: &Run) -> Step {
    let t = r.inst.target;
    let squat = b.lane_role(b.me, &|r| r == Role::ForceSwitch);
    if b.opp != t {
        // Drag the primed target back in.
        return Step { prefer: squat.map(Act::Lane).into_iter().collect(), ..Default::default() };
    }
    // Hold the target in: no forced switch while it is in front.
    let forbid = squat.map(Act::Lane).into_iter().collect();
    let ready = prime_ready(b, &r.inst);
    let (pm, pl) = r.inst.piece;
    // A cash-in only pays on the primed target: not into its revealed switch-out, nor when the
    // engine says it would not take HP (immunity, Blessed, the prime gone).
    if ready && b.me == pm && (b.front != t || !b.lands[pl as usize] || !trades_up(b, &r.inst)) {
        return Step { forbid, ..Default::default() };
    }
    let piece = if ready { r.inst.piece } else { r.inst.primer.unwrap_or(r.inst.piece) };
    Step { prefer: vec![use_piece(b, piece)], forbid, blind: false }
}

fn prime_pick(b: &Board, r: &mut Run, mv: Mv) -> bool {
    if b.me == r.inst.piece.0 && mv.move_index == r.inst.piece.1 && b.opp == r.inst.target && prime_ready(b, &r.inst) {
        r.armed = Some(b.turn);
        let cross = b.status_src[r.inst.target] != Some(b.me);
        return mark_cash(b, r, cross);
    }
    false
}

fn prime_check(b: &Board, _: &Habits, r: &mut Run) -> Option<End> {
    let t = r.inst.target;
    // A specific-status cash-in consumes the status; an any-status one must take a third.
    if r.cash.is_some() {
        let before = r.cash.unwrap().0;
        let consumed = r.inst.lane != ANY_STATUS;
        let e = cash_landed(b, r, !consumed);
        return if consumed && b.opp_alive[t] && b.opp_hp[t] < before && prime_ready(b, &r.inst) {
            Some(End::Abort(Cause::CashMissed))
        } else {
            e
        };
    }
    if !b.opp_alive[t] {
        return Some(End::Abort(Cause::TargetKo));
    }
    if !b.own_alive[r.inst.piece.0] {
        return Some(End::Abort(Cause::PieceKo));
    }
    if prime_ready(b, &r.inst) {
        r.primed_seen = true;
    } else if r.primed_seen || r.inst.primer.is_none() {
        return Some(End::Abort(Cause::Cleansed));
    } else if r.inst.primer.is_some_and(|(m, _)| !b.own_alive[m]) {
        return Some(End::Abort(Cause::PieceKo));
    }
    if b.opp != t {
        r.absent += 1;
        if r.absent > 2 {
            return Some(End::Abort(Cause::TargetLeft));
        }
    } else {
        r.absent = 0;
    }
    None
}

// Trap: read a habit from history, set the matching trap, keep the habit tempting.

/// Observations before a habit counts, and the window they are counted over.
const HABIT_N: usize = 2;
const HABIT_WINDOW: usize = 6;
const REPEAT_OF: usize = 3;
/// Switching is common play (about 1 in 5 free turns): a switch habit needs 3 of the last 4.
const SWITCH_WINDOW: usize = 4;
const SWITCH_HABIT_N: usize = 3;

fn trap_piece(b: &Board, h: Habit) -> Option<(usize, u8)> {
    b.pieces(&|r| r == Role::Trap(h)).into_iter().next()
}

fn support_trap(t: &[Lanes], h: Habit) -> bool {
    team_has(t, &|r| r == Role::Trap(h))
}

fn enable_taboo(b: &Board, h: &Habits) -> Vec<Inst> {
    let t = b.opp;
    match (trap_piece(b, Habit::Repeat), h.repeat(t, HABIT_N, REPEAT_OF)) {
        (Some(piece), Some(lane)) if b.opp_alive[t] => vec![Inst { target: t, primer: None, piece, lane }],
        _ => vec![],
    }
}

fn enable_rest_trap(b: &Board, h: &Habits) -> Vec<Inst> {
    match trap_piece(b, Habit::Rest) {
        Some(piece) if h.rests(HABIT_WINDOW) >= HABIT_N => vec![Inst { target: b.opp, primer: None, piece, lane: 0 }],
        _ => vec![],
    }
}

fn enable_pull(b: &Board, h: &Habits) -> Vec<Inst> {
    match trap_piece(b, Habit::Switch) {
        Some(piece) if h.switches(SWITCH_WINDOW) >= SWITCH_HABIT_N => vec![Inst { target: b.opp, primer: None, piece, lane: 0 }],
        _ => vec![],
    }
}

fn support_taboo(t: &[Lanes]) -> bool {
    support_trap(t, Habit::Repeat)
}

fn support_rest_trap(t: &[Lanes]) -> bool {
    support_trap(t, Habit::Rest)
}

fn support_pull(t: &[Lanes]) -> bool {
    support_trap(t, Habit::Switch)
}

fn reserved_pull(r: Role) -> bool {
    r == Role::Trap(Habit::Switch)
}

fn taboo_step(b: &Board, r: &Run) -> Step {
    if r.armed.is_none() {
        return Step { prefer: vec![use_piece(b, r.inst.piece)], ..Default::default() };
    }
    // Armed: keep the matchup (and the tabooed move tempting) — no voluntary switch.
    Step { forbid: vec![Act::AnySwitch], ..Default::default() }
}

fn taboo_check(b: &Board, h: &Habits, r: &mut Run) -> Option<End> {
    let t = r.inst.target;
    if !b.opp_alive[t] {
        return Some(End::Abort(Cause::TargetKo));
    }
    if b.opp != t {
        return Some(End::Abort(if r.armed.is_some() { Cause::HabitStopped } else { Cause::TargetLeft }));
    }
    if r.armed.is_none() {
        if !b.own_alive[r.inst.piece.0] {
            return Some(End::Abort(Cause::PieceKo));
        }
        if h.repeat(t, HABIT_N, REPEAT_OF).is_none() {
            return Some(End::Abort(Cause::HabitStopped));
        }
    }
    None
}

fn taboo_observe(r: &mut Run, own: Mv, opp: Option<Mv>, turn: u64) -> Option<End> {
    let (me, opp_active) = r.at;
    let opp = opp?;
    if r.armed.is_none() {
        if me == r.inst.piece.0 && own.move_index == r.inst.piece.1 && opp.move_index != SWITCH_MOVE_INDEX {
            r.armed = Some(turn);
            if opp.move_index < 4 {
                r.inst.lane = opp.move_index; // Invoke Taboo moves last: it taboos this turn's move
            }
        }
        return None;
    }
    if opp_active == r.inst.target && opp.move_index == r.inst.lane {
        return Some(End::Paid { cross: false });
    }
    None
}

fn rest_trap_step(b: &Board, r: &Run) -> Step {
    if r.armed.is_none() {
        return Step { prefer: vec![use_piece(b, r.inst.piece)], ..Default::default() };
    }
    // Armed: drain stamina so resting stays tempting.
    Step { prefer: b.lane(b.me, "Vital Siphon").map(Act::Lane).into_iter().collect(), ..Default::default() }
}

fn rest_trap_check(b: &Board, h: &Habits, r: &mut Run) -> Option<End> {
    match r.armed {
        None if !b.own_alive[r.inst.piece.0] => Some(End::Abort(Cause::PieceKo)),
        None if h.rests(HABIT_WINDOW) < HABIT_N => Some(End::Abort(Cause::HabitStopped)),
        _ => None,
    }
}

fn rest_trap_observe(r: &mut Run, own: Mv, opp: Option<Mv>, turn: u64) -> Option<End> {
    let me = r.at.0;
    if r.armed.is_none() {
        if me == r.inst.piece.0 && own.move_index == r.inst.piece.1 {
            r.armed = Some(turn);
        }
        return None;
    }
    (opp?.move_index == NO_OP_INDEX).then_some(End::Paid { cross: false })
}

fn pull_step(b: &Board, r: &Run) -> Step {
    let act = use_piece(b, r.inst.piece);
    Step { prefer: vec![act], forbid: vec![], blind: matches!(act, Act::Lane(_)) }
}

fn pull_check(b: &Board, h: &Habits, r: &mut Run) -> Option<End> {
    if !b.own_alive[r.inst.piece.0] {
        return Some(End::Abort(Cause::PieceKo));
    }
    (h.switches(SWITCH_WINDOW) < SWITCH_HABIT_N).then_some(End::Abort(Cause::HabitStopped))
}

fn pull_observe(r: &mut Run, own: Mv, opp: Option<Mv>, turn: u64) -> Option<End> {
    if r.at.0 != r.inst.piece.0 || own.move_index != r.inst.piece.1 {
        return None;
    }
    r.armed = Some(turn);
    Some(if opp.is_some_and(|o| o.move_index == SWITCH_MOVE_INDEX) { End::Paid { cross: false } } else { End::Abort(Cause::TrapMissed) })
}

// Field: set the field while the setter is safe, play to its window, cash in before it expires.

/// A setter needs this share of its HP to set the field.
const SETTER_HP: f64 = 0.4;
const STORM_SETTER_HP: f64 = 0.6;
/// Chain Expansion pays once this many charges were consumed.
const CHAIN_PAID_AT: u8 = 2;

/// Rounds (charges for Chain Expansion) left on the own field.
fn field_left(b: &Board, f: Fld) -> u8 {
    match f {
        Fld::Storm => b.storm_left(),
        Fld::Overclock => b.field.overclock[1],
        Fld::Chain => b.chain_charges(),
    }
}

/// The own side can set `f` now (Storm re-latches an opposing storm; Chain Expansion is one per battle).
fn field_settable(b: &Board, f: Fld) -> bool {
    match f {
        Fld::Chain => b.field.chain.is_none(),
        _ => field_left(b, f) == 0,
    }
}

fn plan_fld(def: usize) -> Fld {
    match PLANS[def].name {
        "storm" => Fld::Storm,
        "overclock" => Fld::Overclock,
        _ => Fld::Chain,
    }
}

fn enable_field(b: &Board, f: Fld) -> Vec<Inst> {
    if !b.opp_alive[b.opp] {
        return vec![];
    }
    let setters = b.pieces(&|r| r == Role::SetField(f));
    // Chain Expansion pays from any switch-in; its "user" is the setter.
    let users = if f == Fld::Chain { setters.clone() } else { b.pieces(&|r| r == Role::UseField(f)) };
    let mut out = Vec::new();
    for &u in &users {
        if field_left(b, f) > 0 {
            out.push(Inst { target: b.opp, primer: None, piece: u, lane: 0 });
            continue;
        }
        if !field_settable(b, f) {
            continue;
        }
        // A storm hits both actives: set it from the front, healthy, when it favours the CPU.
        let storm_ok = |s: &(usize, u8)| b.me == s.0 && b.hp_frac(s.0) >= STORM_SETTER_HP && b.opp_lightning >= b.own_lightning;
        for &s in setters.iter().filter(|s| b.hp_frac(s.0) >= SETTER_HP && (f != Fld::Storm || storm_ok(s))) {
            out.push(Inst { target: b.opp, primer: Some(s), piece: u, lane: 0 });
        }
    }
    out.truncate(2);
    out
}

fn support_field(t: &[Lanes], f: Fld) -> bool {
    team_has(t, &|r| r == Role::SetField(f)) && (f == Fld::Chain || team_has(t, &|r| r == Role::UseField(f)))
}

fn enable_storm(b: &Board, _: &Habits) -> Vec<Inst> {
    enable_field(b, Fld::Storm)
}

fn enable_overclock(b: &Board, _: &Habits) -> Vec<Inst> {
    enable_field(b, Fld::Overclock)
}

fn enable_chain(b: &Board, _: &Habits) -> Vec<Inst> {
    enable_field(b, Fld::Chain)
}

fn support_storm(t: &[Lanes]) -> bool {
    support_field(t, Fld::Storm)
}

fn support_overclock(t: &[Lanes]) -> bool {
    support_field(t, Fld::Overclock)
}

fn support_chain(t: &[Lanes]) -> bool {
    support_field(t, Fld::Chain)
}

fn field_step(b: &Board, r: &Run) -> Step {
    let f = plan_fld(r.def);
    let left = field_left(b, f);
    if left == 0 {
        return match r.inst.primer {
            Some(s) if field_settable(b, f) => Step { prefer: vec![use_piece(b, s)], ..Default::default() },
            _ => Step::default(),
        };
    }
    if f == Fld::Chain {
        // Cash the charges: force the opposing active out, or pivot for the friendly heal.
        let prefer = [Role::ForceSwitch, Role::SelfPivot]
            .iter()
            .filter_map(|&k| b.lane_role(b.me, &|r| r == k))
            .map(Act::Lane)
            .collect();
        return Step { prefer, ..Default::default() };
    }
    let (user, lane) = r.inst.piece;
    // Overclock's window is two turns: hold the user in. A storm's five turns are not worth a lock.
    let hold = f == Fld::Overclock;
    if b.me != user {
        let prefer = if hold && left >= 2 { vec![Act::SwitchTo(user)] } else { vec![] };
        return Step { prefer, ..Default::default() };
    }
    // King's Leisure halves the user's damage early: strike once it lapses or the field is ending.
    let wait = f == Fld::Storm && b.leisure[user] && left > 2;
    let prefer = if b.me_skip || wait || !b.connects(user, lane) { vec![] } else { vec![Act::Lane(lane)] };
    let forbid = if hold { vec![Act::AnySwitch] } else { vec![] };
    Step { prefer, forbid, blind: false }
}

fn field_pick(b: &Board, r: &mut Run, mv: Mv) -> bool {
    let f = plan_fld(r.def);
    if f == Fld::Chain || b.me_skip || field_left(b, f) == 0 {
        return false;
    }
    b.me == r.inst.piece.0 && mv.move_index == r.inst.piece.1 && mark_hit(b, r)
}

fn field_check(b: &Board, _: &Habits, r: &mut Run) -> Option<End> {
    if r.cash.is_some() {
        return hit_landed(b, r);
    }
    let f = plan_fld(r.def);
    let left = field_left(b, f);
    if left > 0 {
        r.armed.get_or_insert(b.turn);
        if f == Fld::Chain && left <= 4 - CHAIN_PAID_AT {
            return Some(End::Paid { cross: false });
        }
    } else if r.armed.is_some() {
        // Chain Expansion only ends by spending its charges.
        return Some(if f == Fld::Chain { End::Paid { cross: false } } else { End::Abort(Cause::FieldGone) });
    } else if r.inst.primer.is_none_or(|(m, _)| !b.own_alive[m]) {
        return Some(End::Abort(Cause::PieceKo));
    }
    if !b.own_alive[r.inst.piece.0] {
        return Some(End::Abort(Cause::PieceKo));
    }
    None
}

// Charge-up: charge, protect the charge, release in the window.

/// Chronoffense releases once this many turns have passed (BP = 20·t², so 4 → 320).
fn chrono_release() -> u64 {
    std::env::var("PLAN_CHRONO_T").ok().and_then(|v| v.parse().ok()).unwrap_or(4)
}

/// Charges below this many turns are an early release.
const CHRONO_MIN_PAID: u64 = 3;

fn plan_chg(def: usize) -> Chg {
    match PLANS[def].name {
        "chrono" => Chg::Chrono,
        "nines" => Chg::Nines,
        "baselight" => Chg::Baselight,
        _ => Chg::Rise,
    }
}

fn enable_chrono(b: &Board, _: &Habits) -> Vec<Inst> {
    if !b.opp_alive[b.opp] {
        return vec![];
    }
    b.pieces(&|r| r == Role::Charge(Chg::Chrono))
        .into_iter()
        .filter(|&(m, _)| b.chrono[m].is_some() || b.hp_frac(m) >= SETTER_HP)
        .map(|piece| Inst { target: b.opp, primer: None, piece, lane: 0 })
        .take(1)
        .collect()
}

/// Nine Nine Nine: the player is likely to stay in (switched at most once in the last 4).
fn enable_nines(b: &Board, h: &Habits) -> Vec<Inst> {
    if !b.opp_alive[b.opp] || h.switches(SWITCH_WINDOW) > 1 {
        return vec![];
    }
    let Some(l) = b.lane_role(b.me, &|r| r == Role::Charge(Chg::Nines)) else { return vec![] };
    let hits = (0..4).any(|i| b.damaging[b.me][i]);
    if !hits || b.hp_frac(b.me) < 0.5 || b.me_stamina < 3 {
        return vec![];
    }
    vec![Inst { target: b.opp, primer: None, piece: (b.me, l), lane: 0 }]
}

fn enable_baselight(b: &Board, _: &Habits) -> Vec<Inst> {
    let Some(l) = b.lane_role(b.me, &|r| r == Role::Release(Chg::Baselight)) else { return vec![] };
    if !b.opp_alive[b.opp] || b.hp_frac(b.me) < SETTER_HP {
        return vec![];
    }
    vec![Inst { target: b.opp, primer: None, piece: (b.me, l), lane: 0 }]
}

const RISE_MAX_HP: f64 = 0.7;

/// A deliberate early trade on a mon that will revive.
fn enable_rise(b: &Board, _: &Habits) -> Vec<Inst> {
    let Some(l) = b.lane_role(b.me, &|r| r == Role::Charge(Chg::Rise)) else { return vec![] };
    let alive = b.own_alive.iter().filter(|&&a| a).count();
    let t = b.opp;
    // A healthy sacrifice gives away too much HP (measured: 1.0 cost about 3.5 points, 0.7 about 0).
    if !b.rise_ready[b.me] || alive < 3 || !b.opp_alive[t] || b.hp_frac(b.me) > RISE_MAX_HP {
        return vec![];
    }
    vec![Inst { target: t, primer: None, piece: (b.me, l), lane: 0 }]
}

fn support_chg(t: &[Lanes], c: Chg) -> bool {
    team_has(t, &|r| r == Role::Charge(c) || r == Role::Release(c))
}

fn support_chrono(t: &[Lanes]) -> bool {
    support_chg(t, Chg::Chrono)
}

fn support_nines(t: &[Lanes]) -> bool {
    support_chg(t, Chg::Nines)
}

fn support_baselight(t: &[Lanes]) -> bool {
    team_has(t, &|r| r == Role::Release(Chg::Baselight))
}

fn support_rise(t: &[Lanes]) -> bool {
    support_chg(t, Chg::Rise)
}

/// Damaging lanes on the active, highest base power first.
fn big_hits(b: &Board) -> Vec<Act> {
    let mut l: Vec<u8> = (0..4u8).filter(|&i| b.connects(b.me, i)).collect();
    l.sort_by_key(|&i| Reverse(b.power[b.me][i as usize]));
    l.into_iter().map(Act::Lane).collect()
}

fn charge_step(b: &Board, r: &Run) -> Step {
    let (mon, lane) = r.inst.piece;
    match plan_chg(r.def) {
        Chg::Chrono => match b.chrono[mon] {
            None => Step { prefer: vec![use_piece(b, r.inst.piece)], ..Default::default() },
            Some(t) if b.me == mon => {
                let ripe = t >= chrono_release();
                if ripe && !b.me_skip && b.connects(mon, lane) {
                    Step { prefer: vec![Act::Lane(lane)], ..Default::default() }
                } else if ripe {
                    // Ripe but it would not land (an immunity or Blessed in front, or the charger
                    // falls first): keep the charge, free to leave (the anchor survives a switch-out).
                    Step { forbid: vec![Act::Lane(lane)], ..Default::default() }
                } else {
                    // Protect the charge: no early release, no voluntary switch (measured: letting
                    // the search switch out while charging cost about 3 points in tempo).
                    Step { forbid: vec![Act::Lane(lane), Act::AnySwitch], ..Default::default() }
                }
            }
            Some(t) => {
                // Bring the charge back for the release, unless the mon in front is immune to it.
                let prefer = if t + 1 >= chrono_release() && b.connects(mon, lane) { vec![Act::SwitchTo(mon)] } else { vec![] };
                Step { prefer, ..Default::default() }
            }
        },
        Chg::Nines => {
            if r.armed.is_none() {
                Step { prefer: vec![Act::Lane(lane)], ..Default::default() }
            } else {
                Step { prefer: big_hits(b), ..Default::default() }
            }
        }
        Chg::Baselight => {
            if b.baselight[mon] >= 3 {
                return Step { prefer: vec![Act::Lane(lane)], ..Default::default() };
            }
            // Bank stacks by taking hits: stay in, don't spend.
            let mut forbid = vec![Act::Lane(lane), Act::AnySwitch];
            forbid.extend(b.lane_role(mon, &|r| r == Role::Spend(Chg::Baselight)).map(Act::Lane));
            Step { forbid, ..Default::default() }
        }
        Chg::Rise => {
            if r.armed.is_none() {
                Step { prefer: vec![Act::Lane(lane)], ..Default::default() }
            } else {
                Step::default()
            }
        }
    }
}

fn charge_pick(b: &Board, r: &mut Run, mv: Mv) -> bool {
    let (mon, lane) = r.inst.piece;
    if b.me != mon || b.me_skip {
        return false;
    }
    match plan_chg(r.def) {
        Chg::Chrono => match b.chrono[mon] {
            Some(t) if mv.move_index == lane => {
                r.charge = t;
                mark_hit(b, r)
            }
            _ => false,
        },
        Chg::Nines => b.crit && r.armed.is_some() && mv.move_index < 4 && b.damaging[mon][mv.move_index as usize] && mark_hit(b, r),
        Chg::Baselight => b.baselight[mon] >= 3 && mv.move_index == lane && mark_hit(b, r),
        Chg::Rise => {
            if mv.move_index == lane && r.armed.is_none() {
                r.armed = Some(b.turn);
                return true;
            }
            false
        }
    }
}

fn charge_check(b: &Board, _: &Habits, r: &mut Run) -> Option<End> {
    let (mon, _) = r.inst.piece;
    let c = plan_chg(r.def);
    if r.cash.is_some() {
        if c == Chg::Chrono && r.charge < CHRONO_MIN_PAID {
            r.cash = None;
            return Some(End::Abort(Cause::Early));
        }
        return hit_landed(b, r);
    }
    match c {
        Chg::Rise => {
            let Some(at) = r.armed else {
                return (!b.own_alive[mon]).then_some(End::Abort(Cause::PieceKo));
            };
            if !b.own_alive[mon] {
                r.primed_seen = true;
            } else if r.primed_seen {
                return Some(End::Paid { cross: false });
            } else if b.turn > at + 1 {
                return Some(End::Abort(Cause::CashMissed));
            }
            None
        }
        _ if !b.own_alive[mon] => Some(End::Abort(Cause::PieceKo)),
        Chg::Chrono => {
            if b.chrono[mon].is_some() {
                r.armed.get_or_insert(b.turn);
            } else if r.armed.is_some() {
                return Some(End::Abort(Cause::Early));
            }
            None
        }
        Chg::Nines => match r.armed {
            Some(t) if b.turn > t + 1 => Some(End::Abort(Cause::CashMissed)),
            Some(_) if b.me != mon => Some(End::Abort(Cause::TargetLeft)),
            _ => None,
        },
        Chg::Baselight => (b.me != mon).then_some(End::Abort(Cause::TargetLeft)),
    }
}

fn nines_observe(r: &mut Run, own: Mv, _: Option<Mv>, turn: u64) -> Option<End> {
    if r.armed.is_none() && r.at.0 == r.inst.piece.0 && own.move_index == r.inst.piece.1 {
        r.armed = Some(turn);
    }
    None
}

// Set-up sweep: boost on the active, keep it in, cash the boost with hits that land.

/// A set-up move that only boosts (a `Setup` role and nothing else: Hard Reset and Nine Nine Nine
/// carry their own roles).
fn boost_setup(name: &str) -> bool {
    roles_of(name).any(|r| r == Role::Setup) && roles_of(name).all(|r| r == Role::Setup)
}

const SWEEP_HP: f64 = 0.5;

fn support_sweep(t: &[Lanes]) -> bool {
    t.iter().any(|l| l.iter().flatten().any(|n| boost_setup(n)))
}

fn enable_sweep(b: &Board, _: &Habits) -> Vec<Inst> {
    let lane = b.lanes[b.me].iter().position(|n| n.is_some_and(boost_setup));
    match lane {
        Some(l) if !b.me_boosted && !b.me_skip && b.opp_alive[b.opp] && b.hp_frac(b.me) >= SWEEP_HP => {
            vec![Inst { target: b.opp, primer: None, piece: (b.me, l as u8), lane: 0 }]
        }
        _ => vec![],
    }
}

fn sweep_step(b: &Board, r: &Run) -> Step {
    if r.armed.is_none() {
        return Step { prefer: vec![Act::Lane(r.inst.piece.1)], ..Default::default() };
    }
    // Boosted: stay in and swing the biggest hit that lands.
    Step { prefer: big_hits(b), forbid: vec![Act::AnySwitch], blind: false }
}

fn sweep_pick(b: &Board, r: &mut Run, mv: Mv) -> bool {
    let (mon, lane) = r.inst.piece;
    if b.me != mon {
        return false;
    }
    if r.armed.is_none() {
        if mv.move_index == lane {
            r.armed = Some(b.turn);
        }
        return false;
    }
    b.me_boosted && mv.move_index < 4 && b.connects(mon, mv.move_index) && mark_hit(b, r)
}

fn sweep_check(b: &Board, _: &Habits, r: &mut Run) -> Option<End> {
    if r.cash.is_some() {
        return hit_landed(b, r);
    }
    let mon = r.inst.piece.0;
    if !b.own_alive[mon] {
        return Some(End::Abort(Cause::PieceKo));
    }
    match r.armed {
        Some(_) if b.me != mon => Some(End::Abort(Cause::TargetLeft)),
        Some(_) if !b.me_boosted => Some(End::Abort(Cause::Cleansed)),
        None if b.me != mon => Some(End::Abort(Cause::TargetLeft)),
        _ => None,
    }
}

/// Every plan in the library; personas pick theirs by index.
pub static PLANS: &[PlanDef] = &[
    PlanDef {
        name: "prime1",
        family: Family::Prime,
        horizon: 5,
        cooldown: 2,
        support: support_prime_one,
        reserved: no_reserved,
        enable: enable_prime_one,
        step: prime_step,
        check: prime_check,
        pick: prime_pick,
        observe: none_observe,
        reach: Reach::Cash,
        flavour: cross_mon,
    },
    PlanDef {
        name: "prime*",
        family: Family::Prime,
        horizon: 5,
        cooldown: 2,
        support: support_prime_any,
        reserved: no_reserved,
        enable: enable_prime_any,
        step: prime_step,
        check: prime_check,
        pick: prime_pick,
        observe: none_observe,
        reach: Reach::Cash,
        flavour: cross_mon,
    },
    PlanDef {
        name: "taboo",
        family: Family::Trap,
        horizon: 5,
        cooldown: 3,
        support: support_taboo,
        reserved: no_reserved,
        enable: enable_taboo,
        step: taboo_step,
        check: taboo_check,
        pick: no_pick,
        observe: taboo_observe,
        reach: Reach::Fired,
        flavour: no_flavour,
    },
    PlanDef {
        name: "rest",
        family: Family::Trap,
        horizon: 6,
        cooldown: 3,
        support: support_rest_trap,
        reserved: no_reserved,
        enable: enable_rest_trap,
        step: rest_trap_step,
        check: rest_trap_check,
        pick: no_pick,
        observe: rest_trap_observe,
        reach: Reach::Fired,
        flavour: no_flavour,
    },
    PlanDef {
        name: "pull",
        family: Family::Trap,
        horizon: 4,
        cooldown: 2,
        support: support_pull,
        reserved: reserved_pull,
        enable: enable_pull,
        step: pull_step,
        check: pull_check,
        pick: no_pick,
        observe: pull_observe,
        reach: Reach::Fired,
        flavour: no_flavour,
    },
    PlanDef {
        name: "storm",
        family: Family::Field,
        horizon: 6,
        cooldown: 3,
        support: support_storm,
        reserved: no_reserved,
        enable: enable_storm,
        step: field_step,
        check: field_check,
        pick: field_pick,
        observe: none_observe,
        reach: Reach::Cash,
        flavour: no_flavour,
    },
    PlanDef {
        name: "overclock",
        family: Family::Field,
        horizon: 5,
        cooldown: 3,
        support: support_overclock,
        reserved: no_reserved,
        enable: enable_overclock,
        step: field_step,
        check: field_check,
        pick: field_pick,
        observe: none_observe,
        reach: Reach::Cash,
        flavour: no_flavour,
    },
    PlanDef {
        name: "chain",
        family: Family::Field,
        horizon: 7,
        cooldown: 3,
        support: support_chain,
        reserved: no_reserved,
        enable: enable_chain,
        step: field_step,
        check: field_check,
        pick: field_pick,
        observe: none_observe,
        reach: Reach::Set,
        flavour: no_flavour,
    },
    PlanDef {
        name: "chrono",
        family: Family::Charge,
        horizon: 7,
        cooldown: 2,
        support: support_chrono,
        reserved: no_reserved,
        enable: enable_chrono,
        step: charge_step,
        check: charge_check,
        pick: charge_pick,
        observe: none_observe,
        reach: Reach::Set,
        flavour: no_flavour,
    },
    PlanDef {
        name: "nines",
        family: Family::Charge,
        horizon: 3,
        cooldown: 3,
        support: support_nines,
        reserved: no_reserved,
        enable: enable_nines,
        step: charge_step,
        check: charge_check,
        pick: charge_pick,
        observe: nines_observe,
        reach: Reach::Cash,
        flavour: no_flavour,
    },
    PlanDef {
        name: "baselight",
        family: Family::Charge,
        horizon: 5,
        cooldown: 3,
        support: support_baselight,
        reserved: no_reserved,
        enable: enable_baselight,
        step: charge_step,
        check: charge_check,
        pick: charge_pick,
        observe: none_observe,
        reach: Reach::Cash,
        flavour: no_flavour,
    },
    PlanDef {
        name: "rise",
        family: Family::Charge,
        horizon: 7,
        cooldown: 99,
        support: support_rise,
        reserved: no_reserved,
        enable: enable_rise,
        step: charge_step,
        check: charge_check,
        pick: charge_pick,
        observe: none_observe,
        reach: Reach::Set,
        flavour: no_flavour,
    },
    PlanDef {
        name: "sweep",
        family: Family::Setup,
        horizon: 5,
        cooldown: 2,
        support: support_sweep,
        reserved: no_reserved,
        enable: enable_sweep,
        step: sweep_step,
        check: sweep_check,
        pick: sweep_pick,
        observe: none_observe,
        reach: Reach::Cash,
        flavour: no_flavour,
    },
];

pub const N_PLANS: usize = 13;

// ── Personas ─────────────────────────────────────────────────────────────────────────────────

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Persona {
    /// Prime a status, then cash it in (any status source into a status-conditional cash-in).
    Alchemist,
    /// Read habits, set the matching trap (repeat → Invoke Taboo, rest → Hard Reset).
    Trickster,
    /// Set a field, then cash its window (Overclock, Chain Expansion; Storm parked).
    Stormcaller,
    /// Wind up, then release (Chronoffense, Rise From The Grave; Nine Nine Nine and Baselight parked).
    Clockwork,
    /// Weak early, strong late: every plan family plus set-up sweeps, with a wide cost budget that
    /// shrinks to zero over the first `persona::ramp_turns()` turns, then the Brawler's ordering.
    Ramp,
}

pub const PERSONAS: [(Persona, &str); 5] = [
    (Persona::Alchemist, "alchemist"),
    (Persona::Trickster, "trickster"),
    (Persona::Stormcaller, "stormcaller"),
    (Persona::Clockwork, "clockwork"),
    (Persona::Ramp, "ramp"),
];

/// The Ramp's opening selection budget (eval units a plan may give up against plain Hell); it
/// shrinks linearly to 0 by `persona::ramp_turns()`.
pub const RAMP_EPS: f64 = 200.0;

impl Persona {
    pub fn plans(self) -> &'static [usize] {
        match self {
            Persona::Alchemist => &[0, 1],
            Persona::Trickster => &[2],
            Persona::Stormcaller => &[6, 7],
            Persona::Clockwork => &[8],
            Persona::Ramp => &[12, 0, 1, 2, 6, 7, 8],
        }
    }

    /// Plans kept in the table but switched off (`PLAN_UNPARK=1` runs them). Rock Pull waits for
    /// human switch data; storm turns net negative HP; Nine Nine Nine, Baselight and the Hard Reset
    /// rest trap are lines Hell already plays (the rest trap was set as often as by Hell); the
    /// Rise From The Grave sacrifice cost 3-4 points on an alternate team for a tell under 2x Hell's.
    pub fn parked(self) -> &'static [usize] {
        match self {
            Persona::Trickster => &[3, 4],
            Persona::Stormcaller => &[5],
            Persona::Clockwork => &[9, 10, 11],
            _ => &[],
        }
    }

    /// The plans this team supports (empty = the persona plays plain Hell on it).
    pub fn support(self, team: &[Lanes], unpark: bool) -> Vec<usize> {
        let parked: &[usize] = if unpark { self.parked() } else { &[] };
        self.plans().iter().chain(parked).copied().filter(|&d| (PLANS[d].support)(team)).collect()
    }
}

#[derive(Clone, Copy, Debug)]
pub struct PlanCfg {
    pub persona: Persona,
    /// Step band below the best row (eval units) and the catastrophe margin for forbids.
    pub delta: f64,
    pub cat: f64,
    /// Selection: start a plan whose rollout gives up at most this much against plain Hell.
    pub eps: f64,
    /// Rollout turns and salts per candidate.
    pub roll_turns: u32,
    pub roll_salts: u32,
    /// The player model in rollouts (a registered bot, blind).
    pub model: &'static str,
    /// Search depth of the persona's own policy inside rollouts.
    pub roll_depth: u32,
    /// Instances below this flavour never start (e.g. 1 = cross-mon cash-ins only).
    pub min_flavour: u8,
    /// Run parked plans; keep parked plans' reserved moves forbidden while they are parked.
    pub unpark: bool,
    pub reserve_parked: bool,
}

pub const PLAN_DELTA: f64 = 200.0;
pub const PLAN_CAT: f64 = 120.0;
pub const PLAN_EPS: f64 = 80.0;

impl PlanCfg {
    pub fn new(persona: Persona) -> Self {
        PlanCfg {
            persona,
            delta: PLAN_DELTA,
            cat: PLAN_CAT,
            eps: if persona == Persona::Ramp { RAMP_EPS } else { PLAN_EPS },
            roll_turns: 4,
            // One salt: half the selection cost, strength within noise (measured on Clockwork and
            // Stormcaller, 300 drafts vs search-shipped and heuristic).
            roll_salts: 1,
            model: bots::HEURISTIC,
            roll_depth: 2,
            // The Alchemist runs cross-mon cash-ins only: the same-mon Pengym line is already Hell's.
            min_flavour: matches!(persona, Persona::Alchemist | Persona::Ramp) as u8,
            unpark: false,
            reserve_parked: false,
        }
    }

    /// The defaults, overridden by `PLAN_DELTA` / `PLAN_CAT` / `PLAN_EPS` / `PLAN_TURNS` /
    /// `PLAN_SALTS` / `PLAN_MODEL` / `PLAN_UNPARK` / `PLAN_RESERVE_PARKED` (measurement sweeps).
    pub fn from_env(persona: Persona) -> Self {
        let mut c = Self::new(persona);
        let read = |k: &str| std::env::var(k).ok().and_then(|v| v.parse::<f64>().ok());
        if let Some(v) = read("PLAN_DELTA") {
            c.delta = v;
        }
        if let Some(v) = read("PLAN_CAT") {
            c.cat = v;
        }
        if let Some(v) = read("PLAN_EPS") {
            c.eps = v;
        }
        if let Some(v) = read("PLAN_TURNS") {
            c.roll_turns = v as u32;
        }
        if let Some(v) = read("PLAN_SALTS") {
            c.roll_salts = v as u32;
        }
        if let Some(v) = read("PLAN_MIN_FLAVOUR") {
            c.min_flavour = v as u8;
        }
        if let Some(v) = read("PLAN_ROLL_DEPTH") {
            c.roll_depth = v as u32;
        }
        if let Some(v) = read("PLAN_UNPARK") {
            c.unpark = v != 0.0;
        }
        if let Some(v) = read("PLAN_RESERVE_PARKED") {
            c.reserve_parked = v != 0.0;
        }
        if let Ok(m) = std::env::var("PLAN_MODEL") {
            c.model = bots::parse(&m).expect("PLAN_MODEL");
        }
        c
    }
}

// ── Telemetry ────────────────────────────────────────────────────────────────────────────────

/// Per-thread plan counters, read by `bin/humanlab.rs`. Indexed by [`PLANS`] position.
#[derive(Clone, Copy, Debug, Default)]
pub struct PlanStats {
    pub decisions: u64,
    /// Free decisions taken with a plan running; ... whose pick differs from Hell's.
    pub in_plan: u64,
    pub deviations: u64,
    pub started: [u64; N_PLANS],
    /// The main piece fired (cash-in used / trap set).
    pub completed: [u64; N_PLANS],
    pub paid: [u64; N_PLANS],
    /// Paid with the status primed by a different mon than the one cashing it.
    pub cross: [u64; N_PLANS],
    pub aborted: [[u64; N_CAUSES]; N_PLANS],
    /// Free decisions spent in finished plans.
    pub length: [u64; N_PLANS],
    /// Rollout value given up against plain Hell at selection (eval units, summed).
    pub gave_up: [f64; N_PLANS],
    /// Selection boundaries that ran rollouts, and their wall time.
    pub selections: u64,
    pub select_time: Duration,
    /// Wall time building boards and running `lands` probes (non-rollout decisions).
    pub board_time: Duration,
    pub lands_time: Duration,
}

impl PlanStats {
    pub fn add(&mut self, o: &PlanStats) {
        self.decisions += o.decisions;
        self.in_plan += o.in_plan;
        self.deviations += o.deviations;
        for i in 0..N_PLANS {
            self.started[i] += o.started[i];
            self.completed[i] += o.completed[i];
            self.paid[i] += o.paid[i];
            self.cross[i] += o.cross[i];
            self.length[i] += o.length[i];
            self.gave_up[i] += o.gave_up[i];
            for c in 0..N_CAUSES {
                self.aborted[i][c] += o.aborted[i][c];
            }
        }
        self.selections += o.selections;
        self.select_time += o.select_time;
        self.board_time += o.board_time;
        self.lands_time += o.lands_time;
    }
}

thread_local! {
    static STATS: Cell<PlanStats> = Cell::new(PlanStats::default());
}

pub fn take_plan_stats() -> PlanStats {
    STATS.with(|s| s.replace(PlanStats::default()))
}

fn bump(f: impl FnOnce(&mut PlanStats)) {
    STATS.with(|s| {
        let mut v = s.get();
        f(&mut v);
        s.set(v);
    });
}

// ── The persona bot ──────────────────────────────────────────────────────────────────────────

const ROLL_TERMINAL: f64 = 1500.0;
/// Candidates rolled out per boundary (after the plain-Hell baseline).
const MAX_CANDIDATES: usize = 3;
/// Decisions to wait before re-running a selection that started nothing on an unchanged board.
const RESELECT_WAIT: u32 = 2;
/// A step whose preference is not taken this many decisions in a row aborts the plan.
const MAX_BLOCKED: u32 = 2;

#[derive(Clone)]
pub struct PlanBot {
    name: &'static str,
    cfg: PlanCfg,
    inner: SearchBot,
    habits: Habits,
    run: Option<Run>,
    cooldown: [u32; N_PLANS],
    lanes: Vec<Lanes>,
    damaging: Vec<[bool; 4]>,
    power: Vec<[u32; 4]>,
    mtype: Vec<[Type; 4]>,
    /// Plans the team can ever run (auto-pick); empty = plain Hell.
    usable: Vec<usize>,
    /// Plans whose reserved roles are forbidden outside their step (usable, plus parked if configured).
    reserving: Vec<usize>,
    status_prev: Vec<u8>,
    status_src: Vec<Option<usize>>,
    prev_me: usize,
    /// (own active, opposing active, turn) at the last decision.
    at: (usize, usize, u64),
    sel_wait: u32,
    /// Search depth (rollout copies may search shallower).
    depth: u32,
    /// A rollout copy: no selection, no telemetry.
    rollout: bool,
    /// Ramp: the late-game style (the Brawler's ordering) for free decisions with no plan running.
    late: Option<crate::persona::StyleBot>,
    /// Rollout copies: whether the forced plan fired its main piece, and how it ended.
    fired: bool,
    outcome: Option<End>,
}

impl PlanBot {
    pub fn new(name: &'static str, cfg: PlanCfg) -> Self {
        PlanBot {
            name,
            cfg,
            inner: SearchBot::new(HELL_WEIGHTS, MUNCH_SINGLES_DEPTH, true, false, MUNCH_SINGLES),
            habits: Habits::default(),
            run: None,
            cooldown: [0; N_PLANS],
            lanes: Vec::new(),
            damaging: Vec::new(),
            power: Vec::new(),
            mtype: Vec::new(),
            usable: Vec::new(),
            reserving: Vec::new(),
            status_prev: Vec::new(),
            status_src: Vec::new(),
            prev_me: usize::MAX,
            at: (usize::MAX, usize::MAX, 0),
            sel_wait: 0,
            depth: MUNCH_SINGLES_DEPTH,
            rollout: false,
            late: (cfg.persona == Persona::Ramp).then(|| {
                use crate::persona::{Style, StyleBot, StyleCfg};
                StyleBot::new(name, StyleCfg { rules: 4, ..StyleCfg::new(Style::Brawler) })
            }),
            fired: false,
            outcome: None,
        }
    }

    /// Selection budget: the Ramp's shrinks linearly to 0 over its opening.
    fn eps_now(&self, turn: u64) -> f64 {
        if self.cfg.persona == Persona::Ramp {
            self.cfg.eps * (1.0 - turn as f64 / crate::persona::ramp_turns() as f64).max(0.0)
        } else {
            self.cfg.eps
        }
    }

    fn stat(&self, f: impl FnOnce(&mut PlanStats)) {
        if !self.rollout {
            bump(f);
        }
    }

    fn board(&mut self, sim: &mut Sim, seat: Seat, view: &BattleView, peek: Option<Mv>) -> Board {
        let bk = view.bk;
        if self.lanes.is_empty() {
            for m in 0..view.p1.len() {
                let (mut l, mut d, mut p, mut ty) = ([None; 4], [false; 4], [0u32; 4], [Type::None; 4]);
                for i in 0..4 {
                    if let Some(w) = move_slot(sim, seat, bk, VCPU, m, i) {
                        l[i] = crate::roster::move_name_of(w);
                        d[i] = slot_is_damaging(sim, bk, w);
                        let meta = decode_meta(sim, seat, bk, VCPU, m, w);
                        p[i] = meta.basePower;
                        ty[i] = meta.moveType;
                    }
                }
                self.lanes.push(l);
                self.damaging.push(d);
                self.power.push(p);
                self.mtype.push(ty);
            }
        }
        let opp_status: Vec<u8> = (0..view.p0.len()).map(|m| status_class(sim, seat, bk, 0, m)).collect();
        if self.status_prev.len() != opp_status.len() {
            self.status_prev = vec![0; opp_status.len()];
            self.status_src = vec![None; opp_status.len()];
        }
        for (m, &s) in opp_status.iter().enumerate() {
            if s != self.status_prev[m] {
                // A status that appeared since the last decision came from the mon in front then.
                self.status_src[m] = if s == 0 { None } else { (self.prev_me != usize::MAX).then_some(self.prev_me) };
            }
        }
        self.status_prev = opp_status.clone();
        self.prev_me = view.cpu_active;
        let turn = turn_id(sim, bk);
        let n = view.p1.len();
        let me = view.cpu_active;
        let (bl, kl, rise) = (addr_of("Baselight"), addr_of("KingsLeisure"), addr_of("RiseFromTheGrave"));
        let chrono = (0..n)
            .map(|m| if self.lanes[m].contains(&Some("Chronoffense")) { chrono_elapsed(sim, seat, bk, VCPU, m, turn) } else { None })
            .collect();
        let baselight = (0..n).map(|m| mon_effect(sim, seat, bk, VCPU, m, bl).map_or(0, |d| low(d, 0, 8) as u8)).collect();
        let leisure = (0..n).map(|m| mon_effect(sim, seat, bk, VCPU, m, kl).is_some()).collect();
        let rise_ready = (0..n).map(|m| mon_effect(sim, seat, bk, VCPU, m, rise).is_some()).collect();
        let front = match peek {
            Some(m) if m.move_index == SWITCH_MOVE_INDEX && (m.extra_data as usize) < view.p0.len() => m.extra_data as usize,
            _ => view.opp_active,
        };
        let (d1, d2) = crate::view::mon_types(sim, seat, bk, 0, front);
        let eff = self
            .mtype
            .iter()
            .map(|lanes| {
                lanes.map(|t| {
                    let e = |d: Type| crate::view::type_effectiveness(t, d, 2);
                    e(d1) * if d2 == Type::None { 2 } else { e(d2) }
                })
            })
            .collect();
        let me_status = status_class(sim, seat, bk, VCPU, me);
        let me_skip = me < n && (mon_skip_turn(sim, seat, bk, VCPU, me) || me_status == STATUS_ZAP || me_status == STATUS_SLEEP);
        Board {
            own_hp: view.p1.iter().map(|m| m.hp).collect(),
            own_max: view.p1.iter().map(|m| m.max_hp).collect(),
            me_stamina: if me < n { mon_current_stamina(sim, seat, bk, VCPU, me) } else { 0 },
            me_skip,
            me_boosted: me < n && crate::evaluator::stat_sat_score(sim, seat, bk, VCPU, me) > 0.05,
            field: read_field(sim, seat, bk),
            chrono,
            baselight,
            leisure,
            rise_ready,
            crit: crit_window(sim, seat, bk, VCPU, turn),
            opp_lightning: lightning_on(sim, seat, bk, 0, view.opp_active),
            own_lightning: if me < n { lightning_on(sim, seat, bk, VCPU, me) } else { 4 },
            turn,
            me: view.cpu_active,
            opp: view.opp_active,
            own_alive: view.p1.iter().map(|m| !m.ko).collect(),
            opp_alive: view.p0.iter().map(|m| !m.ko).collect(),
            opp_hp: view.p0.iter().map(|m| m.hp).collect(),
            opp_status,
            status_src: self.status_src.clone(),
            lanes: self.lanes.clone(),
            damaging: self.damaging.clone(),
            power: self.power.clone(),
            front,
            eff,
            lands: [true; 4],
        }
    }

    fn end(&mut self, end: End) {
        let Some(r) = self.run.take() else { return };
        self.outcome = Some(end);
        let d = r.def;
        self.cooldown[d] = PLANS[d].cooldown;
        self.stat(|s| {
            s.length[d] += r.age as u64;
            match end {
                End::Paid { cross } => {
                    s.paid[d] += 1;
                    s.cross[d] += cross as u64;
                }
                End::Abort(c) => s.aborted[d][cause_idx(c)] += 1,
            }
        });
    }

    /// Plan boundary: value every enabled instance by rollouts against plain Hell, start the best.
    fn select(&mut self, sim: &mut Sim, seat: Seat, b: &Board) {
        let mut cands: Vec<(usize, Inst)> = Vec::new();
        for &d in &self.usable {
            if self.cooldown[d] == 0 {
                let min = self.cfg.min_flavour;
                // The flavour floor (cross-mon only) applies to prime plans.
                let ok = |i: &Inst| PLANS[d].family != Family::Prime || (PLANS[d].flavour)(b, i) >= min;
                cands.extend((PLANS[d].enable)(b, &self.habits).into_iter().filter(ok).map(|i| (d, i)));
            }
        }
        if cands.is_empty() {
            return;
        }
        cands.sort_by_key(|(d, i)| Reverse((PLANS[*d].flavour)(b, i)));
        cands.truncate(MAX_CANDIDATES);
        if self.sel_wait > 0 {
            self.sel_wait -= 1;
            return;
        }
        let t0 = Instant::now();
        let seed = (b.turn as u32).wrapping_mul(0x9e37_79b9) ^ 0x5eed;
        // Best (flavour, gain) among instances that reach their payoff and give up at most `eps`.
        // Every rollout restores the live state, so their order does not matter: the plain-Hell
        // baseline is rolled only once some instance qualifies on payoff, an instance stops at its
        // first missed payoff, and instances whose flavour can no longer win are skipped (`cands`
        // is sorted by flavour). Same decisions, fewer rollouts.
        let mut base: Option<f64> = None;
        let mut best: Option<((u8, f64), usize, Inst)> = None;
        for &(d, inst) in &cands {
            if best.is_some_and(|(bk, _, _)| (PLANS[d].flavour)(b, &inst) < bk.0) {
                break;
            }
            let run = Run::new(d, inst, (b.me, b.opp));
            let (v, reached) = self.roll(sim, seat, Some(run), seed, true);
            // A plan must reach its payoff (a trap: get set) in every rollout, not just cost little.
            if reached < self.cfg.roll_salts.max(1) {
                continue;
            }
            let base = *base.get_or_insert_with(|| self.roll(sim, seat, None, seed, false).0);
            let v = v - base;
            if v < -self.eps_now(b.turn) {
                continue;
            }
            let key = ((PLANS[d].flavour)(b, &inst), v);
            if best.is_none_or(|(bk, _, _)| key.0 > bk.0 || (key.0 == bk.0 && key.1 > bk.1)) {
                best = Some((key, d, inst));
            }
        }
        let el = t0.elapsed();
        self.stat(|s| {
            s.selections += 1;
            s.select_time += el;
        });
        match best {
            Some(((_, gain), d, inst)) => {
                self.run = Some(Run::new(d, inst, (b.me, b.opp)));
                self.sel_wait = 0;
                self.stat(|s| {
                    s.started[d] += 1;
                    s.gave_up[d] += (-gain).max(0.0);
                });
            }
            _ => self.sel_wait = RESELECT_WAIT,
        }
    }

    /// Mean rollout value (CPU perspective) over the configured salts: this bot with `run` forced
    /// (None = plain Hell) against the blind player model, which commits first each turn.
    /// Also returns in how many salts the plan reached its payoff (a trap: was set).
    /// `stop_on_miss`: return as soon as one salt misses the payoff (the value is then meaningless).
    fn roll(&self, sim: &mut Sim, seat: Seat, run: Option<Run>, seed: u32, stop_on_miss: bool) -> (f64, u32) {
        let (mut acc, mut reached) = (0.0, 0);
        for s in 0..self.cfg.roll_salts.max(1) {
            let mut cpu = self.clone();
            cpu.rollout = true;
            cpu.run = run.clone();
            cpu.fired = false;
            cpu.outcome = None;
            cpu.depth = self.cfg.roll_depth;
            cpu.cooldown = [u32::MAX / 2; N_PLANS]; // no new plans inside a rollout
            acc += rollout_value(sim, seat, &mut cpu, self.cfg.model, self.cfg.roll_turns, seed.wrapping_add(s * 7919));
            let paid = matches!(cpu.outcome, Some(End::Paid { .. }));
            let ok = match PLANS.get(run.as_ref().map_or(usize::MAX, |r| r.def)).map(|d| d.reach) {
                Some(Reach::Cash) => paid || (cpu.fired && cpu.run.is_some()),
                Some(Reach::Fired) => cpu.fired,
                Some(Reach::Set) => paid || cpu.run.as_ref().is_some_and(|r| r.armed.is_some()),
                None => false,
            };
            reached += ok as u32;
            if stop_on_miss && !ok {
                return (f64::NAN, reached);
            }
        }
        (acc / self.cfg.roll_salts.max(1) as f64, reached)
    }

    /// Reserved lanes on the active that the current step does not ask for.
    fn reserved_forbid(&self, b: &Board, step: &Step) -> Vec<Act> {
        let mut out = Vec::new();
        for &d in &self.reserving {
            if let Some(l) = b.lane_role(b.me, &|r| (PLANS[d].reserved)(r)) {
                if !step.prefer.contains(&Act::Lane(l)) {
                    out.push(Act::Lane(l));
                }
            }
        }
        out
    }

    /// `hard` forbids (reserved moves) never come back under the catastrophe margin.
    fn band(sim: &mut Sim, rv: &mut RootValues, step: &Step, hard: &[Act], cfg: &PlanCfg) -> usize {
        let forbid: Vec<bool> = rv.rows.iter().map(|&m| step.forbid.iter().any(|a| a.matches(m))).collect();
        let hard: Vec<bool> = rv.rows.iter().map(|&m| hard.iter().any(|a| a.matches(m))).collect();
        let pref: Vec<(u8, Reverse<i64>)> = rv
            .rows
            .iter()
            .map(|&m| (step.prefer.iter().position(|a| a.matches(m)).map_or(u8::MAX, |p| p as u8), Reverse(0)))
            .collect();
        band_pick(sim, rv, &forbid, &hard, &pref, cfg.delta, cfg.cat).row
    }

    /// One free decision under `step` (plus reserved forbids). Returns the move and whether it
    /// differs from the shipped pick.
    fn styled(&mut self, ctx: &mut DecisionCtx<'_>, step: Step, reserved: Vec<Act>) -> (Mv, bool) {
        let view = ctx.singles_view();
        let (pm, peek, opts) = self.inner.prepare(ctx);
        let cfg = self.cfg;
        let band = cfg.delta.max(cfg.cat);
        let w = self.inner.weights;
        let mut step = step;
        let mut reserved = reserved;
        if step.blind && !step.prefer.is_empty() {
            // Commit to the trap from blind root values; the reveal never decides it.
            let mut committed = false;
            let mut policy = |sim: &mut Sim, rv: &mut RootValues| -> usize {
                let i = Self::band(sim, rv, &step, &reserved, &cfg);
                committed = step.prefer.iter().any(|a| a.matches(rv.rows[i]));
                i
            };
            let mv = decide_styled(ctx.sim, ctx.seat, view, pm, &w, self.depth, false, ctx.rng, &opts, band, &mut policy);
            if committed {
                self.inner.record(mv);
                return (mv, true);
            }
            reserved.extend(step.prefer.drain(..));
        }
        let mut dev = false;
        let mut policy = |sim: &mut Sim, rv: &mut RootValues| -> usize {
            let i = Self::band(sim, rv, &step, &reserved, &cfg);
            dev = i != rv.hell;
            i
        };
        let mv = decide_styled(ctx.sim, ctx.seat, view, pm, &w, self.depth, peek, ctx.rng, &opts, band, &mut policy);
        self.inner.record(mv);
        (mv, dev)
    }

    fn hell(&mut self, ctx: &mut DecisionCtx<'_>) -> Mv {
        let (pm, peek, opts) = self.inner.prepare(ctx);
        let mv = decide_with(ctx.sim, ctx.seat, ctx.singles_view(), pm, &self.inner.weights, self.depth, peek, false, ctx.rng, &opts);
        self.inner.record(mv);
        mv
    }

    fn decide_free(&mut self, ctx: &mut DecisionCtx<'_>, b: &Board) -> Mv {
        for c in self.cooldown.iter_mut() {
            *c = c.saturating_sub(1);
        }
        if self.run.is_none() && !self.rollout {
            self.select(ctx.sim, ctx.seat, b);
        }
        if self.run.as_ref().is_some_and(|r| r.age + 1 > PLANS[r.def].horizon) {
            self.end(End::Abort(Cause::Horizon));
        }
        let step = self.run.as_mut().map(|r| {
            r.age += 1;
            r.at = (b.me, b.opp);
            (PLANS[r.def].step)(b, r)
        });
        let running = step.is_some();
        let step = step.unwrap_or_default();
        let reserved = self.reserved_forbid(b, &step);
        let late = !self.rollout && !running && b.turn >= crate::persona::ramp_turns();
        let (mv, dev) = if step.prefer.is_empty() && step.forbid.is_empty() && reserved.is_empty() {
            match self.late.as_mut().filter(|_| late) {
                Some(style) => (style.decide(ctx).single(), true),
                None => (self.hell(ctx), false),
            }
        } else {
            self.styled(ctx, step.clone(), reserved)
        };
        if !self.rollout {
            note_free_decision(dev);
        }
        self.stat(|s| {
            s.decisions += 1;
            s.in_plan += running as u64;
            s.deviations += dev as u64;
        });
        let rollout = self.rollout;
        let mut blocked = false;
        if let Some(r) = &mut self.run {
            let d = r.def;
            if !step.prefer.is_empty() && !step.prefer.iter().any(|a| a.matches(mv)) {
                r.blocked += 1;
            } else {
                r.blocked = 0;
            }
            // The main piece fired (cash-in used / charge or sacrifice committed).
            if (PLANS[d].pick)(b, r, mv) {
                self.fired = true;
                if !rollout {
                    bump(|s| s.completed[d] += 1);
                }
            }
            blocked = r.blocked >= MAX_BLOCKED && r.cash.is_none();
        }
        if blocked {
            self.end(End::Abort(Cause::Blocked));
        }
        mv
    }
}

impl Bot for PlanBot {
    fn name(&self) -> &'static str {
        self.name
    }

    fn reset(&mut self) {
        *self = PlanBot::new(self.name, self.cfg);
    }

    fn decide(&mut self, ctx: &mut DecisionCtx<'_>) -> Action {
        let t = Instant::now();
        let view = ctx.singles_view();
        let tb = Instant::now();
        let mut b = self.board(ctx.sim, ctx.seat, view, ctx.peek);
        let tl = Instant::now();
        if self.run.is_some() && view.switch_flag == 2 && b.turn > 0 && b.me < b.lanes.len() {
            for l in 0..4u8 {
                let cash_in = b.lanes[b.me][l as usize].is_some_and(|n| roles_of(n).any(|r| matches!(r, Role::CashIn(_))));
                if b.damaging[b.me][l as usize] || cash_in {
                    b.lands[l as usize] = lands(ctx.sim, ctx.seat, view.bk, view.p0.len(), l, ctx.peek);
                }
            }
        }
        if !self.rollout {
            let (db, dl) = (tl - tb, tl.elapsed());
            bump(|s| {
                s.board_time += db;
                s.lands_time += dl;
            });
        }
        if self.usable.is_empty() && self.at.0 == usize::MAX {
            let p = self.cfg.persona;
            self.usable = p.support(&b.lanes, self.cfg.unpark);
            // Ablation: `PLAN_ONLY=name[,name]` keeps just those plans.
            if let Ok(only) = std::env::var("PLAN_ONLY") {
                self.usable.retain(|&d| only.split(',').any(|n| n == PLANS[d].name));
            }
            self.reserving = self.usable.clone();
            if self.cfg.reserve_parked && !self.cfg.unpark {
                self.reserving.extend(p.parked().iter().copied().filter(|&d| (PLANS[d].support)(&b.lanes)));
            }
        }
        let checked = self.run.as_mut().and_then(|r| (PLANS[r.def].check)(&b, &self.habits, r));
        if let Some(e) = checked {
            self.end(e);
        }
        self.at = (b.me, b.opp, b.turn);
        let mv = if view.switch_flag != 2 || b.turn == 0 || (self.usable.is_empty() && self.reserving.is_empty()) {
            self.hell(ctx) // forced replacement / lead pick / no plan on this team: plain Hell
        } else {
            self.decide_free(ctx, &b)
        };
        if !self.rollout {
            add_decide_time(t.elapsed());
        }
        Action::Single(mv)
    }

    fn observe(&mut self, own: Option<Mv>, opp: Option<Mv>, flag: u8) {
        if flag != 2 {
            return;
        }
        let (_, opp_active, turn) = self.at;
        if let Some(o) = opp {
            if turn > 0 {
                self.habits.log.push((opp_active, o));
            }
        }
        let Some(own) = own else { return };
        let rollout = self.rollout;
        let e = self.run.as_mut().map(|r| {
            let d = r.def;
            let was_armed = r.armed.is_some();
            let e = (PLANS[d].observe)(r, own, opp, turn);
            let fired = !was_armed && r.armed.is_some() && PLANS[d].family == Family::Trap;
            if fired && !rollout {
                bump(|s| s.completed[d] += 1);
            }
            (e, fired)
        });
        let e = match e {
            Some((e, fired)) => {
                self.fired |= fired;
                e
            }
            None => None,
        };
        if let Some(e) = e {
            self.end(e);
        }
    }
}

/// Play `turns` turns from the live position on a scratch fork, `cpu` on `seat` against a fresh
/// blind `model` that commits first (the CPU sees the model's move, as the live CPU sees the
/// player's), then score the position for the CPU. State, key and fork counter are restored.
fn rollout_value(sim: &mut Sim, seat: Seat, cpu: &mut PlanBot, model: &'static str, turns: u32, seed: u32) -> f64 {
    let live = sim.battle_key;
    let fc = sim.fork_counter();
    let ts = sim.world.env.block_timestamp;
    let fork = sim.snapshot(live);
    sim.battle_key = fork;
    let mut mbot = bots::build(model, BotConfig::default()).expect("model bot");
    let opp_seat = Seat { cpu: 1 - seat.cpu };
    let mut rng_c: JsRng = derive(seed, 0);
    let mut rng_m: JsRng = derive(seed, 1);
    let mut rng_s: JsRng = derive(seed, 2);
    let me = seat.cpu as usize;
    let r = catch_unwind(AssertUnwindSafe(|| {
        for _ in 0..turns {
            if sim.world.Engine.battleData.get(&sim.battle_key).winnerIndex != 2 {
                break;
            }
            let bk = sim.battle_key;
            let flag = Engine::getBattleContext(&mut sim.world, bk).playerSwitchForTurnFlag;
            let acts = |p: usize| flag != (1 - p as u8);
            let m_mv = if acts(1 - me) {
                let view = capture_view(sim, opp_seat, bk);
                let mut c = DecisionCtx { sim, seat: opp_seat, mode: crate::bot::BattleMode::Singles, view: Some(&view), peek: None, rng: &mut rng_m };
                Some(mbot.decide(&mut c).single())
            } else {
                None
            };
            let c_mv = if acts(me) {
                let view = capture_view(sim, seat, bk);
                let mut c = DecisionCtx { sim, seat, mode: crate::bot::BattleMode::Singles, view: Some(&view), peek: m_mv, rng: &mut rng_c };
                Some(cpu.decide(&mut c).single())
            } else {
                None
            };
            cpu.observe(c_mv, m_mv, flag);
            let (p0, p1) = if me == 0 { (c_mv, m_mv) } else { (m_mv, c_mv) };
            let s0 = if p0.is_some() { random_salt(&mut rng_s) } else { 0 };
            let s1 = if p1.is_some() { random_salt(&mut rng_s) } else { 0 };
            sim.execute_turn(
                p0.map_or(NO_OP_INDEX, |m| m.move_index), s0, p0.map_or(0, |m| m.extra_data),
                p1.map_or(NO_OP_INDEX, |m| m.move_index), s1, p1.map_or(0, |m| m.extra_data),
            );
        }
        let w = sim.world.Engine.battleData.get(&sim.battle_key).winnerIndex;
        if w == seat.cpu {
            ROLL_TERMINAL
        } else if w != 2 {
            -ROLL_TERMINAL
        } else {
            let bk = sim.battle_key;
            let view = capture_view(sim, seat, bk);
            score_state(sim, seat, &view, &HELL_WEIGHTS)
        }
    }));
    let v = match r {
        Ok(v) => v,
        Err(_) => {
            sim.world.reset_transient();
            0.0
        }
    };
    sim.battle_key = live;
    sim.world.env.block_timestamp = ts;
    sim.dispose_fork(fork);
    sim.set_fork_counter(fc);
    v
}
