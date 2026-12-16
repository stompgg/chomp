//! Plan personas: multi-turn plans run through the tolerance band over the PEEKING shipped Hell
//! search (`persona.rs`).
//!
//! A plan ([`PlanDef`]) is data plus small predicates: which pieces it binds on the board
//! (`enable`), the current step's preference/forbid rule (`step`), and how a turn arms, pays off or
//! aborts it (`pick` on the own decision, `check` at the next decision, `observe` right after both
//! seats commit). Plans bind ROLES ([`ROLES`]: status source, cash-in, field setter/user, charge,
//! trap per habit, set-up), not mons, so any team member that fills a role enrolls; a new mon joins
//! by adding rows. Steps go through the same band as the play styles, so a step never costs more
//! than `delta` against Hell's best row (`cat` for forbids).
//!
//! Selection runs at plan boundaries only: each enabled instance is rolled out for a few turns
//! against a player model (blind, on fresh salts) next to a plain-Hell rollout of the same turns.
//! An instance qualifies if it reaches its payoff in every rollout and gives up at most `eps`; the
//! best by (flavour, gain) starts. Selection never sees the reveal. Habits come from the
//! opponent's past actions only ([`Habits`], fed by `Bot::observe`).
//!
//! With no plan running, the persona is the shipped search (the Ramp: its late style).

use std::cmp::Reverse;
use std::collections::HashMap;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::sync::Arc;
use std::sync::LazyLock;

use chomp_engine::Engine;
use chomp_engine::Enums::Type;
use chomp_rt::{B256, U256};

use crate::bot::{Action, BotConfig, Bot, DecisionCtx};
use crate::bots::{self, SearchBot};
use crate::evaluator::{score_state, HELL_WEIGHTS};
use crate::jsrng::{derive, random_salt, JsRng};
use crate::persona::{band_pick, StyleBot, StyleCfg};
use crate::roster::addr_of;
use crate::search::{decide_styled, decide_with, RootValues, MUNCH_SINGLES, MUNCH_SINGLES_DEPTH};
use crate::sim::{HypoMove, Sim};
use crate::view::{
    capture_view, decode_meta, front_of, is_statused, mon_status_class, move_slot, skips_turn,
    slot_is_damaging, turn_id, BattleView, Mv, Seat, NO_OP_INDEX, STATUS_BURN, STATUS_FROSTBITE, STATUS_PANIC, STATUS_SLEEP,
    STATUS_ZAP, SWITCH_MOVE_INDEX, VCPU,
};

/// An environment override read once per process (measurement sweeps), else `default`.
pub fn env_or<T: std::str::FromStr>(key: &str, default: T) -> T {
    std::env::var(key).ok().and_then(|v| v.parse().ok()).unwrap_or(default)
}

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
    /// Status class per opposing mon (`view::STATUS_*`).
    pub opp_status: Vec<u8>,
    /// Per opposing mon: the own mon that was in front when its current status appeared.
    pub status_src: Vec<Option<usize>>,
    /// Own team's equipped move names per lane, whether each lane deals damage, its base power
    /// (static for a battle, shared with the bot).
    pub lanes: Arc<Vec<Lanes>>,
    pub damaging: Arc<Vec<[bool; 4]>>,
    pub power: Arc<Vec<[u32; 4]>>,
    /// The opposing mon that will be in front when moves land (`view::front_of`), and each own
    /// lane's type effectiveness against it (4 = neutral, 0 = immune).
    pub front: usize,
    pub eff: Vec<[i64; 4]>,
    /// Per lane of the own active: a one-turn engine simulation against the revealed opposing move
    /// takes HP off the opposing side (immunities, Blessed, entry abilities, a cured prime all
    /// show up here). Filled on free decisions while a plan that reads it runs; all true otherwise.
    pub lands: [bool; 4],
    pub own_hp: Vec<i64>,
    pub own_max: Vec<i64>,
    /// Own active: whether it skips this turn (zap / sleep), net positive stat boosts.
    pub me_skip: bool,
    pub me_boosted: bool,
    pub field: FieldState,
    /// Per own mon: turns since its Chronoffense anchor (None = not anchored).
    pub chrono: Vec<Option<u64>>,
}

impl Board {
    /// A damaging lane that will connect with the mon in front: simulated for the active, and for
    /// a benched mon (which cannot be simulated from the front) no type immunity.
    pub fn connects(&self, mon: usize, lane: u8) -> bool {
        let l = lane as usize;
        self.damaging[mon][l] && if mon == self.me { self.lands[l] } else { self.eff[mon][l] > 0 }
    }

    fn hp_frac(&self, mon: usize) -> f64 {
        self.own_hp[mon] as f64 / self.own_max[mon].max(1) as f64
    }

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

// ── Field and charge reads (existing Engine getters; sides are virtual: 0 opponent, 1 CPU) ────────

#[derive(Clone, Debug, Default)]
pub struct FieldState {
    /// Storm: (caster side, rounds left).
    pub storm: Option<(u8, u8)>,
    /// Overclock rounds left per side (0 = none).
    pub overclock: [u8; 2],
    /// Chain Expansion: (owner side, charges left).
    pub chain: Option<(u8, u8)>,
    /// Hard Reset up, per caster side.
    pub hard_reset: [bool; 2],
    /// Battlefield effects up, the battle's defaults included.
    pub count: usize,
}

impl FieldState {
    /// Rounds (charges for Chain Expansion) left on the own (virtual side 1) field `f`.
    pub fn own_left(&self, f: Fld) -> u8 {
        match f {
            Fld::Storm => self.storm.filter(|s| s.0 == 1).map_or(0, |s| s.1),
            Fld::Overclock => self.overclock[1],
            Fld::Chain => self.chain.filter(|c| c.0 == 1).map_or(0, |c| c.1),
        }
    }
}

fn virt(seat: Seat, phys: u64) -> u8 {
    u64::try_from(seat.phys(phys as u8)).unwrap_or(0) as u8
}

fn low(d: B256, shift: u32, bits: u32) -> u64 {
    let v = chomp_rt::b256_to_u256(d) >> shift;
    (v & ((U256::from(1u64) << bits) - U256::from(1u64))).wrapping_to::<u64>()
}

/// The battlefield effects, decoded once.
pub fn read_field(sim: &mut Sim, seat: Seat, bk: B256) -> FieldState {
    let (effects, _) = Engine::getEffects(&mut sim.world, bk, U256::from(2u64), U256::from(2u64));
    let (storm, oc, chain, hr) = (addr_of("Storm"), addr_of("Overclock"), addr_of("ChainExpansion"), addr_of("HardReset"));
    let mut f = FieldState { count: effects.len(), ..Default::default() };
    for e in effects {
        let d = e.data;
        if e.effect == storm {
            f.storm = Some((virt(seat, low(d, 8, 8)), low(d, 0, 8) as u8));
        } else if e.effect == oc {
            f.overclock[virt(seat, low(d, 0, 8)) as usize & 1] = low(d, 8, 8) as u8;
        } else if e.effect == chain {
            f.chain = Some((virt(seat, low(d, 0, 64)), low(d, 128, 64) as u8));
        } else if e.effect == hr {
            // Hard Reset keeps its caster's physical index in bit 0 of its data.
            f.hard_reset[virt(seat, low(d, 0, 1)) as usize & 1] = true;
        }
    }
    f
}

/// One silent turn on a scratch fork: the own active uses `lane` (the CPU is the virtual side 1)
/// against `opp` (a rest when unknown). Did the opposing side lose HP (`before` = its HP now)? A
/// turn on which the own active falls before acting reads as no: a payoff is held (and the mon free
/// to leave) rather than thrown into a KO.
fn lands(sim: &mut Sim, seat: Seat, bk: B256, n_opp: usize, before: i64, lane: u8, opp: Option<Mv>) -> bool {
    let own = HypoMove { move_index: lane, salt: 1, extra_data: 0 };
    let o = opp.unwrap_or(Mv { move_index: NO_OP_INDEX, extra_data: 0 });
    let theirs = HypoMove { move_index: o.move_index, salt: 2, extra_data: o.extra_data };
    let (p0, p1) = if seat.cpu == 1 { (theirs, own) } else { (own, theirs) };
    match catch_unwind(AssertUnwindSafe(|| sim.apply_hypothetical_from(bk, Some(p0), Some(p1)))) {
        Ok(fork) => {
            let after = opp_hp_sum(sim, seat, fork, n_opp);
            sim.dispose_fork(fork);
            after < before
        }
        Err(_) => {
            sim.world.reset_transient();
            true
        }
    }
}

fn opp_hp_sum(sim: &mut Sim, seat: Seat, bk: B256, n_opp: usize) -> i64 {
    (0..n_opp).map(|m| crate::view::mon_current_hp(sim, seat, bk, 0, m).max(0)).sum()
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
    let v = Engine::getGlobalKV(&mut sim.world, bk, key).wrapping_to::<u64>();
    (v != 0).then(|| turn.saturating_sub(v - 1))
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
    /// `mon`'s last regular move, if at least `n` of its last `of` regular moves were that move.
    pub fn repeat(&self, mon: usize, n: usize, of: usize) -> Option<u8> {
        let mine: Vec<u8> =
            self.log.iter().rev().filter(|(a, m)| *a == mon && m.move_index < 4).map(|(_, m)| m.move_index).take(of).collect();
        let last = *mine.first()?;
        (mine.iter().filter(|&&l| l == last).count() >= n).then_some(last)
    }
}

// ── Roles: what a move does for a plan (data; new mons enroll by adding rows) ─────────────────

/// A mon-specific charge-up mechanic: Chronoffense's timer, Nine Nine Nine's crit window.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Chg {
    Chrono,
    Nines,
}

/// A field a setter installs and a user profits from.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Fld {
    Storm,
    Overclock,
    Chain,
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
    /// Punishes a repeated move (Invoke Taboo).
    Trap,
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
    /// Builds a charge (a move with one is not a plain boost: see `boost_setup`).
    Charge(Chg),
}

/// Move name → roles.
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
    ("Invoke Taboo", Role::Trap),
    ("Chronoffense", Role::Charge(Chg::Chrono)),
    ("Nine Nine Nine", Role::Charge(Chg::Nines)),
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

/// `ROLES` grouped by move name, in table order.
static ROLE_INDEX: LazyLock<HashMap<&'static str, Vec<Role>>> = LazyLock::new(|| {
    let mut m: HashMap<&'static str, Vec<Role>> = HashMap::new();
    for (n, r) in ROLES {
        m.entry(*n).or_default().push(*r);
    }
    m
});

pub fn roles_of(name: &str) -> impl Iterator<Item = Role> + '_ {
    ROLE_INDEX.get(name).map_or(&[][..], |v| v.as_slice()).iter().copied()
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
/// with lower payoff). `PLAN_PRIMER_CHANCE` overrides.
static PRIMER_CHANCE: LazyLock<u32> = LazyLock::new(|| env_or("PLAN_PRIMER_CHANCE", 100));

fn is_primer(name: &str, class: Option<u8>) -> bool {
    status_chance(name, class) >= *PRIMER_CHANCE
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
}

impl Act {
    fn matches(self, m: Mv) -> bool {
        match self {
            Act::Lane(l) => m.move_index == l,
            Act::SwitchTo(t) => m.move_index == SWITCH_MOVE_INDEX && m.extra_data as usize == t,
            Act::AnySwitch => m.move_index == SWITCH_MOVE_INDEX,
        }
    }
}

/// The current step's rule. `prefer` is ordered (first = most preferred).
#[derive(Clone, Debug, Default)]
pub struct Step {
    pub prefer: Vec<Act>,
    pub forbid: Vec<Act>,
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
    /// The prime was seen.
    pub primed_seen: bool,
    /// Turn the plan's set-up landed (trap set / field up / charge anchored).
    pub armed: Option<u64>,
    /// A hit or cash-in this turn: the HP it should take off (the target's, or the opposing team's).
    pub cash: Option<i64>,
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


/// How a plan ended: its payoff landed, or it was given up.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum End {
    Paid,
    Abort,
}

/// A plan: data plus small predicates. New families add entries here.
pub struct PlanDef {
    pub name: &'static str,
    pub family: Family,
    /// The field a field plan sets and plays to.
    pub field: Option<Fld>,
    /// Free decisions the plan has to pay off.
    pub horizon: u32,
    /// Free decisions before the same plan may start again.
    pub cooldown: u32,
    /// The team fills the plan's roles (auto-pick).
    pub support: fn(&[Lanes]) -> bool,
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
    /// Steps read `Board::lands` (the per-lane one-turn probe is skipped otherwise).
    pub reads_lands: bool,
}

fn no_flavour(_: &Board, _: &Inst) -> u8 {
    0
}

fn no_pick(_: &Board, _: &mut Run, _: Mv) -> bool {
    false
}

fn no_observe(_: &mut Run, _: Mv, _: Option<Mv>, _: u64) -> Option<End> {
    None
}

/// A cash-in by a different mon than the primer: the line the depth-3 search does not play itself.
fn cross_mon(b: &Board, i: &Inst) -> u8 {
    let primer = i.primer.map(|p| p.0).or(b.status_src[i.target]);
    (primer != Some(i.piece.0)) as u8
}

/// Prefer a lane on `mon`, switching to it first if it is not in front.
fn use_piece(b: &Board, (mon, lane): (usize, u8)) -> Act {
    if b.me == mon {
        Act::Lane(lane)
    } else {
        Act::SwitchTo(mon)
    }
}

fn prefer(a: Act) -> Step {
    Step { prefer: vec![a], ..Default::default() }
}

/// Record a hit; the next decision checks the opposing team lost HP (a switch-in takes it too).
fn mark_hit(b: &Board, r: &mut Run) -> bool {
    r.inst.target = b.opp;
    r.cash = Some(b.opp_hp.iter().map(|h| h.max(&0)).sum());
    true
}

fn hit_landed(b: &Board, r: &mut Run) -> Option<End> {
    let before = r.cash.take()?;
    let now: i64 = b.opp_hp.iter().map(|h| h.max(&0)).sum();
    Some(if now < before { End::Paid } else { End::Abort })
}

/// Record a cash-in against the opposing active; the next decision checks it landed.
fn mark_cash(b: &Board, r: &mut Run) -> bool {
    r.inst.target = b.opp;
    r.cash = Some(b.opp_hp[b.opp]);
    true
}

/// The cash-in recorded last turn landed: the target lost HP (or `strict`: a third of it) or fell.
fn cash_landed(b: &Board, r: &mut Run, strict: bool) -> Option<End> {
    let before = r.cash.take()?;
    let t = r.inst.target;
    let hp = b.opp_hp[t];
    let landed = !b.opp_alive[t] || if strict { (before - hp) * 3 >= before } else { hp < before };
    Some(if landed { End::Paid } else { End::Abort })
}

// Prime, then cash in: a status source on one mon, a status-conditional cash-in on another.

/// A mutual cash-in (Grave Affliction) only trades up: the target has more HP left than the user.
fn trades_up(b: &Board, i: &Inst) -> bool {
    let (m, l) = i.piece;
    let mutual = b.lanes[m][l as usize].is_some_and(|n| roles_of(n).any(|r| r == Role::Mutual));
    !mutual || b.opp_hp[i.target] > b.own_hp[m]
}

fn prime_ready(b: &Board, i: &Inst) -> bool {
    if i.lane == ANY_STATUS {
        is_statused(b.opp_status[i.target])
    } else {
        b.opp_status[i.target] == i.lane
    }
}

/// Cross-mon instances (`cross_mon`; the same-mon line, e.g. Pengym's Chill Out into Deep Freeze,
/// is one the shipped search already plays) for cash-ins whose class filter passes `specific`
/// (Some = one class, None = any).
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
    out.retain(|i| cross_mon(b, i) > 0);
    out
}

/// A cash-in with a primer on ANOTHER mon.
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
    Step { prefer: vec![use_piece(b, piece)], forbid }
}

fn prime_pick(b: &Board, r: &mut Run, mv: Mv) -> bool {
    if b.me == r.inst.piece.0 && mv.move_index == r.inst.piece.1 && b.opp == r.inst.target && prime_ready(b, &r.inst) {
        r.armed = Some(b.turn);
        return mark_cash(b, r);
    }
    false
}

fn prime_check(b: &Board, _: &Habits, r: &mut Run) -> Option<End> {
    let t = r.inst.target;
    // A specific-status cash-in consumes the status; an any-status one must take a third.
    if let Some(before) = r.cash {
        let consumed = r.inst.lane != ANY_STATUS;
        let e = cash_landed(b, r, !consumed);
        return if consumed && b.opp_alive[t] && b.opp_hp[t] < before && prime_ready(b, &r.inst) {
            Some(End::Abort)
        } else {
            e
        };
    }
    if !b.opp_alive[t] {
        return Some(End::Abort);
    }
    if !b.own_alive[r.inst.piece.0] {
        return Some(End::Abort);
    }
    if prime_ready(b, &r.inst) {
        r.primed_seen = true;
    } else if r.primed_seen || r.inst.primer.is_none() {
        return Some(End::Abort);
    } else if r.inst.primer.is_some_and(|(m, _)| !b.own_alive[m]) {
        return Some(End::Abort);
    }
    if b.opp != t {
        r.absent += 1;
        if r.absent > 2 {
            return Some(End::Abort);
        }
    } else {
        r.absent = 0;
    }
    None
}

// Trap: read a repeated move from history, set Invoke Taboo, keep the move tempting.

/// The repeated move must be at least `HABIT_N` of the target's last `REPEAT_OF` regular moves.
const HABIT_N: usize = 2;
const REPEAT_OF: usize = 3;

fn support_taboo(t: &[Lanes]) -> bool {
    team_has(t, &|r| r == Role::Trap)
}

fn enable_taboo(b: &Board, h: &Habits) -> Vec<Inst> {
    let t = b.opp;
    match (b.pieces(&|r| r == Role::Trap).first(), h.repeat(t, HABIT_N, REPEAT_OF)) {
        (Some(&piece), Some(lane)) if b.opp_alive[t] => vec![Inst { target: t, primer: None, piece, lane }],
        _ => vec![],
    }
}

fn taboo_step(b: &Board, r: &Run) -> Step {
    if r.armed.is_none() {
        return prefer(use_piece(b, r.inst.piece));
    }
    // Armed: keep the matchup (and the tabooed move tempting) — no voluntary switch.
    Step { forbid: vec![Act::AnySwitch], ..Default::default() }
}

fn taboo_check(b: &Board, h: &Habits, r: &mut Run) -> Option<End> {
    let t = r.inst.target;
    if !b.opp_alive[t] {
        return Some(End::Abort);
    }
    if b.opp != t {
        return Some(End::Abort);
    }
    if r.armed.is_none() {
        if !b.own_alive[r.inst.piece.0] {
            return Some(End::Abort);
        }
        if h.repeat(t, HABIT_N, REPEAT_OF).is_none() {
            return Some(End::Abort);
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
    (opp_active == r.inst.target && opp.move_index == r.inst.lane).then_some(End::Paid)
}

// Field: set the field while the setter is safe, play to its window, cash in before it expires.

/// A setter needs this share of its HP to set the field.
const SETTER_HP: f64 = 0.4;
/// Chain Expansion pays once this many charges were consumed.
const CHAIN_PAID_AT: u8 = 2;

fn plan_fld(def: usize) -> Fld {
    PLANS[def].field.expect("a field plan")
}

/// The own side can set `f` now (Chain Expansion is one per battle).
fn field_settable(b: &Board, f: Fld) -> bool {
    match f {
        Fld::Chain => b.field.chain.is_none(),
        _ => b.field.own_left(f) == 0,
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
        if b.field.own_left(f) > 0 {
            out.push(Inst { target: b.opp, primer: None, piece: u, lane: 0 });
            continue;
        }
        if !field_settable(b, f) {
            continue;
        }
        for &s in setters.iter().filter(|s| b.hp_frac(s.0) >= SETTER_HP) {
            out.push(Inst { target: b.opp, primer: Some(s), piece: u, lane: 0 });
        }
    }
    out.truncate(2);
    out
}

fn support_field(t: &[Lanes], f: Fld) -> bool {
    team_has(t, &|r| r == Role::SetField(f)) && (f == Fld::Chain || team_has(t, &|r| r == Role::UseField(f)))
}

fn field_step(b: &Board, r: &Run) -> Step {
    let f = plan_fld(r.def);
    let left = b.field.own_left(f);
    if left == 0 {
        return match r.inst.primer {
            Some(s) if field_settable(b, f) => prefer(use_piece(b, s)),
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
    // Overclock's window is two turns: hold the user in.
    let hold = f == Fld::Overclock;
    if b.me != user {
        let prefer = if hold && left >= 2 { vec![Act::SwitchTo(user)] } else { vec![] };
        return Step { prefer, ..Default::default() };
    }
    let prefer = if b.me_skip || !b.connects(user, lane) { vec![] } else { vec![Act::Lane(lane)] };
    let forbid = if hold { vec![Act::AnySwitch] } else { vec![] };
    Step { prefer, forbid }
}

fn field_pick(b: &Board, r: &mut Run, mv: Mv) -> bool {
    let f = plan_fld(r.def);
    if f == Fld::Chain || b.me_skip || b.field.own_left(f) == 0 {
        return false;
    }
    b.me == r.inst.piece.0 && mv.move_index == r.inst.piece.1 && mark_hit(b, r)
}

fn field_check(b: &Board, _: &Habits, r: &mut Run) -> Option<End> {
    if r.cash.is_some() {
        return hit_landed(b, r);
    }
    let f = plan_fld(r.def);
    let left = b.field.own_left(f);
    if left > 0 {
        r.armed.get_or_insert(b.turn);
        if f == Fld::Chain && left <= 4 - CHAIN_PAID_AT {
            return Some(End::Paid);
        }
    } else if r.armed.is_some() {
        // Chain Expansion only ends by spending its charges.
        return Some(if f == Fld::Chain { End::Paid } else { End::Abort });
    } else if r.inst.primer.is_none_or(|(m, _)| !b.own_alive[m]) {
        return Some(End::Abort);
    }
    if !b.own_alive[r.inst.piece.0] {
        return Some(End::Abort);
    }
    None
}

// Charge-up (Chronoffense): anchor, protect the charge, release in the window.

/// Chronoffense releases once this many turns have passed (BP = 20·t², so 4 → 320).
/// `PLAN_CHRONO_T` overrides.
static CHRONO_RELEASE: LazyLock<u64> = LazyLock::new(|| env_or("PLAN_CHRONO_T", 4));

/// Charges below this many turns are an early release.
const CHRONO_MIN_PAID: u64 = 3;

fn support_chrono(t: &[Lanes]) -> bool {
    team_has(t, &|r| r == Role::Charge(Chg::Chrono))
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

fn chrono_step(b: &Board, r: &Run) -> Step {
    let (mon, lane) = r.inst.piece;
    let release = *CHRONO_RELEASE;
    match b.chrono[mon] {
        None => prefer(use_piece(b, r.inst.piece)),
        Some(t) if b.me == mon => {
            let ripe = t >= release;
            if ripe && !b.me_skip && b.connects(mon, lane) {
                prefer(Act::Lane(lane))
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
            let prefer = if t + 1 >= release && b.connects(mon, lane) { vec![Act::SwitchTo(mon)] } else { vec![] };
            Step { prefer, ..Default::default() }
        }
    }
}

fn chrono_pick(b: &Board, r: &mut Run, mv: Mv) -> bool {
    let (mon, lane) = r.inst.piece;
    if b.me != mon || b.me_skip {
        return false;
    }
    match b.chrono[mon] {
        Some(t) if mv.move_index == lane => {
            r.charge = t;
            mark_hit(b, r)
        }
        _ => false,
    }
}

fn chrono_check(b: &Board, _: &Habits, r: &mut Run) -> Option<End> {
    let (mon, _) = r.inst.piece;
    if r.cash.is_some() {
        if r.charge < CHRONO_MIN_PAID {
            r.cash = None;
            return Some(End::Abort);
        }
        return hit_landed(b, r);
    }
    if !b.own_alive[mon] {
        return Some(End::Abort);
    }
    if b.chrono[mon].is_some() {
        r.armed.get_or_insert(b.turn);
    } else if r.armed.is_some() {
        return Some(End::Abort);
    }
    None
}

/// Damaging lanes on the active that land, highest base power first.
fn big_hits(b: &Board) -> Vec<Act> {
    let mut l: Vec<u8> = (0..4u8).filter(|&i| b.connects(b.me, i)).collect();
    l.sort_by_key(|&i| Reverse(b.power[b.me][i as usize]));
    l.into_iter().map(Act::Lane).collect()
}

// Set-up sweep: boost on the active, keep it in, cash the boost with hits that land.

/// A set-up move that only boosts (a `Setup` role and nothing else: Hard Reset and Nine Nine Nine
/// carry other roles too).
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
        return prefer(Act::Lane(r.inst.piece.1));
    }
    // Boosted: stay in and swing the biggest hit that lands.
    Step { prefer: big_hits(b), forbid: vec![Act::AnySwitch] }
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
        return Some(End::Abort);
    }
    match r.armed {
        Some(_) if b.me != mon => Some(End::Abort),
        Some(_) if !b.me_boosted => Some(End::Abort),
        None if b.me != mon => Some(End::Abort),
        _ => None,
    }
}

// ── The plan library ─────────────────────────────────────────────────────────────────────────

pub const N_PLANS: usize = 7;
pub const PRIME1: usize = 0;
pub const PRIME_ANY: usize = 1;
pub const TABOO: usize = 2;
pub const OVERCLOCK: usize = 3;
pub const CHAIN: usize = 4;
pub const CHRONO: usize = 5;
pub const SWEEP: usize = 6;

/// Every plan; personas pick theirs by index. Plans measured and dropped (Storm, the Hard Reset
/// rest trap, Rock Pull, Nine Nine Nine, Baselight, the Rise From The Grave sacrifice) are in git
/// history and `notes/PERSONAS.md`.
pub static PLANS: [PlanDef; N_PLANS] = [
    PlanDef {
        name: "prime1",
        family: Family::Prime,
        field: None,
        horizon: 5,
        cooldown: 2,
        support: |t| support_prime(t, true),
        enable: |b, _| enable_prime(b, true),
        step: prime_step,
        check: prime_check,
        pick: prime_pick,
        observe: no_observe,
        reach: Reach::Cash,
        flavour: cross_mon,
        reads_lands: true,
    },
    PlanDef {
        name: "prime*",
        family: Family::Prime,
        field: None,
        horizon: 5,
        cooldown: 2,
        support: |t| support_prime(t, false),
        enable: |b, _| enable_prime(b, false),
        step: prime_step,
        check: prime_check,
        pick: prime_pick,
        observe: no_observe,
        reach: Reach::Cash,
        flavour: cross_mon,
        reads_lands: true,
    },
    PlanDef {
        name: "taboo",
        family: Family::Trap,
        field: None,
        horizon: 5,
        cooldown: 3,
        support: support_taboo,
        enable: enable_taboo,
        step: taboo_step,
        check: taboo_check,
        pick: no_pick,
        observe: taboo_observe,
        reach: Reach::Fired,
        flavour: no_flavour,
        reads_lands: false,
    },
    PlanDef {
        name: "overclock",
        family: Family::Field,
        field: Some(Fld::Overclock),
        horizon: 5,
        cooldown: 3,
        support: |t| support_field(t, Fld::Overclock),
        enable: |b, _| enable_field(b, Fld::Overclock),
        step: field_step,
        check: field_check,
        pick: field_pick,
        observe: no_observe,
        reach: Reach::Cash,
        flavour: no_flavour,
        reads_lands: true,
    },
    PlanDef {
        name: "chain",
        family: Family::Field,
        field: Some(Fld::Chain),
        horizon: 7,
        cooldown: 3,
        support: |t| support_field(t, Fld::Chain),
        enable: |b, _| enable_field(b, Fld::Chain),
        step: field_step,
        check: field_check,
        pick: field_pick,
        observe: no_observe,
        reach: Reach::Set,
        flavour: no_flavour,
        reads_lands: false,
    },
    PlanDef {
        name: "chrono",
        family: Family::Charge,
        field: None,
        horizon: 7,
        cooldown: 2,
        support: support_chrono,
        enable: enable_chrono,
        step: chrono_step,
        check: chrono_check,
        pick: chrono_pick,
        observe: no_observe,
        reach: Reach::Set,
        flavour: no_flavour,
        reads_lands: true,
    },
    PlanDef {
        name: "sweep",
        family: Family::Setup,
        field: None,
        horizon: 5,
        cooldown: 2,
        support: support_sweep,
        enable: enable_sweep,
        step: sweep_step,
        check: sweep_check,
        pick: sweep_pick,
        observe: no_observe,
        reach: Reach::Cash,
        flavour: no_flavour,
        reads_lands: true,
    },
];

// ── Personas ─────────────────────────────────────────────────────────────────────────────────

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Persona {
    /// Read a repeated move, set Invoke Taboo.
    Trickster,
    /// Set a field, then cash its window (Overclock, Chain Expansion).
    Stormcaller,
    /// Wind up, then release (Chronoffense).
    Clockwork,
    /// Weak early, strong late: every plan family plus set-up sweeps, with a selection budget that
    /// shrinks to zero over the first `persona::ramp_turns()` turns, then the Brawler's ordering.
    Ramp,
}

pub const PERSONAS: [(Persona, &str); 4] = [
    (Persona::Trickster, "trickster"),
    (Persona::Stormcaller, "stormcaller"),
    (Persona::Clockwork, "clockwork"),
    (Persona::Ramp, "ramp"),
];

pub fn persona_by_name(name: &str) -> Persona {
    PERSONAS.iter().find(|(_, n)| *n == name).unwrap_or_else(|| panic!("unknown persona {name}")).0
}

/// The Ramp's opening selection budget (eval units a plan may give up against plain Hell).
pub const RAMP_EPS: f64 = 200.0;

impl Persona {
    /// The persona's plans, in selection order.
    pub fn plans(self) -> &'static [usize] {
        match self {
            Persona::Trickster => &[TABOO],
            Persona::Stormcaller => &[OVERCLOCK, CHAIN],
            Persona::Clockwork => &[CHRONO],
            Persona::Ramp => &[SWEEP, PRIME1, PRIME_ANY, TABOO, OVERCLOCK, CHAIN, CHRONO],
        }
    }

    /// The plans this team supports (empty = the persona plays plain Hell on it).
    pub fn support(self, team: &[Lanes]) -> Vec<usize> {
        self.plans().iter().copied().filter(|&d| (PLANS[d].support)(team)).collect()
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
    /// `eps` shrinks linearly to 0 over this many turns (None = constant).
    pub eps_decay_turns: Option<u64>,
    /// Free decisions with no plan running play this style instead of plain Hell.
    pub late: Option<StyleCfg>,
    /// Rollout turns and salts per candidate.
    pub roll_turns: u32,
    pub roll_salts: u32,
    /// The player model in rollouts (a registered bot, blind).
    pub model: &'static str,
    /// Search depth of the persona's own policy inside rollouts.
    pub roll_depth: u32,
}

pub const PLAN_DELTA: f64 = 200.0;
pub const PLAN_CAT: f64 = 120.0;
pub const PLAN_EPS: f64 = 80.0;

impl PlanCfg {
    pub fn new(persona: Persona) -> Self {
        let ramp = persona == Persona::Ramp;
        PlanCfg {
            persona,
            delta: PLAN_DELTA,
            cat: PLAN_CAT,
            eps: if ramp { RAMP_EPS } else { PLAN_EPS },
            eps_decay_turns: ramp.then(crate::persona::ramp_turns),
            late: ramp.then(|| StyleCfg { rules: 4, ..StyleCfg::new(crate::persona::Style::Brawler) }),
            roll_turns: 4,
            // One salt: half the selection cost, strength within noise (measured on Clockwork and
            // Stormcaller, 300 drafts vs search-shipped and heuristic).
            roll_salts: 1,
            model: bots::HEURISTIC,
            roll_depth: 2,
        }
    }

    /// The defaults, overridden by `PLAN_DELTA` / `PLAN_CAT` / `PLAN_EPS` / `PLAN_TURNS` /
    /// `PLAN_SALTS` / `PLAN_ROLL_DEPTH` / `PLAN_MODEL` (measurement sweeps).
    pub fn from_env(persona: Persona) -> Self {
        let c = Self::new(persona);
        PlanCfg {
            delta: env_or("PLAN_DELTA", c.delta),
            cat: env_or("PLAN_CAT", c.cat),
            eps: env_or("PLAN_EPS", c.eps),
            roll_turns: env_or("PLAN_TURNS", c.roll_turns),
            roll_salts: env_or("PLAN_SALTS", c.roll_salts),
            roll_depth: env_or("PLAN_ROLL_DEPTH", c.roll_depth),
            model: std::env::var("PLAN_MODEL").map_or(c.model, |m| bots::parse(&m).expect("PLAN_MODEL")),
            ..c
        }
    }
}


// ── The persona bot ──────────────────────────────────────────────────────────────────────────

const ROLL_TERMINAL: f64 = 1500.0;
/// Candidates rolled out per boundary.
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
    /// Static per battle (filled at the first decision): lane names, damaging flags, base power,
    /// move types.
    lanes: Arc<Vec<Lanes>>,
    damaging: Arc<Vec<[bool; 4]>>,
    power: Arc<Vec<[u32; 4]>>,
    mtype: Arc<Vec<[Type; 4]>>,
    /// Plans the team can ever run (auto-pick, set at the first decision); empty = plain Hell.
    usable: Option<Vec<usize>>,
    status_prev: Vec<u8>,
    status_src: Vec<Option<usize>>,
    /// (own active, opposing active, turn) at the last decision.
    at: (usize, usize, u64),
    sel_wait: u32,
    /// Search depth (rollout copies may search shallower).
    depth: u32,
    /// A rollout copy: no new plans are selected.
    rollout: bool,
    /// The late style (`PlanCfg::late`). It keeps its own search state, so its stall-breaker
    /// history is separate from `inner`'s.
    late: Option<StyleBot>,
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
            lanes: Arc::default(),
            damaging: Arc::default(),
            power: Arc::default(),
            mtype: Arc::default(),
            usable: None,
            status_prev: Vec::new(),
            status_src: Vec::new(),
            at: (usize::MAX, usize::MAX, 0),
            sel_wait: 0,
            depth: MUNCH_SINGLES_DEPTH,
            rollout: false,
            late: cfg.late.map(|s| StyleBot::new(name, s)),
            fired: false,
            outcome: None,
        }
    }

    /// Selection budget, shrinking over `eps_decay_turns` when set.
    fn eps_now(&self, turn: u64) -> f64 {
        match self.cfg.eps_decay_turns {
            Some(n) => self.cfg.eps * (1.0 - turn as f64 / n as f64).max(0.0),
            None => self.cfg.eps,
        }
    }

    fn board(&mut self, sim: &mut Sim, seat: Seat, view: &BattleView, peek: Option<Mv>) -> Board {
        let bk = view.bk;
        let n = view.p1.len();
        if self.lanes.is_empty() {
            let (mut lanes, mut damaging, mut power, mut mtype) = (Vec::new(), Vec::new(), Vec::new(), Vec::new());
            for m in 0..n {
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
                lanes.push(l);
                damaging.push(d);
                power.push(p);
                mtype.push(ty);
            }
            (self.lanes, self.damaging, self.power, self.mtype) = (Arc::new(lanes), Arc::new(damaging), Arc::new(power), Arc::new(mtype));
        }
        let opp_status: Vec<u8> = (0..view.p0.len()).map(|m| mon_status_class(sim, seat, bk, 0, m)).collect();
        if self.status_prev.len() != opp_status.len() {
            self.status_prev = vec![0; opp_status.len()];
            self.status_src = vec![None; opp_status.len()];
        }
        let prev_me = self.at.0;
        for (m, &s) in opp_status.iter().enumerate() {
            if s != self.status_prev[m] {
                // A status that appeared since the last decision came from the mon in front then.
                self.status_src[m] = if s == 0 { None } else { (prev_me != usize::MAX).then_some(prev_me) };
            }
        }
        self.status_prev.clone_from(&opp_status);
        let turn = turn_id(sim, bk);
        let me = view.cpu_active;
        let chrono = (0..n)
            .map(|m| if self.lanes[m].contains(&Some("Chronoffense")) { chrono_elapsed(sim, seat, bk, VCPU, m, turn) } else { None })
            .collect();
        let front = front_of(view, peek);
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
        Board {
            own_hp: view.p1.iter().map(|m| m.hp).collect(),
            own_max: view.p1.iter().map(|m| m.max_hp).collect(),
            me_skip: me < n && skips_turn(sim, seat, bk, VCPU, me),
            me_boosted: me < n && crate::evaluator::stat_sat_score(sim, seat, bk, VCPU, me) > 0.05,
            field: read_field(sim, seat, bk),
            chrono,
            turn,
            me,
            opp: view.opp_active,
            own_alive: view.p1.iter().map(|m| !m.ko).collect(),
            opp_alive: view.p0.iter().map(|m| !m.ko).collect(),
            opp_hp: view.p0.iter().map(|m| m.hp).collect(),
            opp_status,
            status_src: self.status_src.clone(),
            lanes: Arc::clone(&self.lanes),
            damaging: Arc::clone(&self.damaging),
            power: Arc::clone(&self.power),
            front,
            eff,
            lands: [true; 4],
        }
    }

    fn end(&mut self, end: End) {
        let Some(r) = self.run.take() else { return };
        self.outcome = Some(end);
        self.cooldown[r.def] = PLANS[r.def].cooldown;
    }

    /// Plan boundary: value every enabled instance by rollouts against plain Hell, start the best.
    fn select(&mut self, sim: &mut Sim, seat: Seat, b: &Board) {
        let mut cands: Vec<(usize, Inst)> = Vec::new();
        for &d in self.usable.as_deref().unwrap_or(&[]) {
            if self.cooldown[d] == 0 {
                cands.extend((PLANS[d].enable)(b, &self.habits).into_iter().map(|i| (d, i)));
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
        match best {
            Some((_, d, inst)) => {
                self.run = Some(Run::new(d, inst, (b.me, b.opp)));
                self.sel_wait = 0;
            }
            None => self.sel_wait = RESELECT_WAIT,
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
            let paid = cpu.outcome == Some(End::Paid);
            let ok = match run.as_ref().map(|r| PLANS[r.def].reach) {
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

    /// One free decision under `step`, through the band.
    fn styled(&mut self, ctx: &mut DecisionCtx<'_>, step: &Step) -> Mv {
        let view = ctx.singles_view();
        let (pm, peek, opts) = self.inner.prepare(ctx);
        let cfg = self.cfg;
        let w = self.inner.weights;
        let mut policy = |sim: &mut Sim, rv: &mut RootValues| -> usize {
            let forbid: Vec<bool> = rv.rows.iter().map(|&m| step.forbid.iter().any(|a| a.matches(m))).collect();
            let pref: Vec<(u8, Reverse<i64>)> = rv
                .rows
                .iter()
                .map(|&m| (step.prefer.iter().position(|a| a.matches(m)).map_or(u8::MAX, |p| p as u8), Reverse(0)))
                .collect();
            band_pick(sim, rv, &forbid, &[], &pref, cfg.delta, cfg.cat)
        };
        let band = cfg.delta.max(cfg.cat);
        let mv = decide_styled(ctx.sim, ctx.seat, view, pm, &w, self.depth, peek, ctx.rng, &opts, band, &mut policy);
        self.inner.record(mv);
        mv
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
            self.end(End::Abort);
        }
        let step = self.run.as_mut().map(|r| {
            r.age += 1;
            r.at = (b.me, b.opp);
            (PLANS[r.def].step)(b, r)
        });
        let running = step.is_some();
        let step = step.unwrap_or_default();
        let mv = if !step.prefer.is_empty() || !step.forbid.is_empty() {
            self.styled(ctx, &step)
        } else {
            let late = !self.rollout && !running && b.turn >= self.cfg.eps_decay_turns.unwrap_or(0);
            match self.late.as_mut().filter(|_| late) {
                Some(style) => style.decide(ctx).single(),
                None => self.hell(ctx),
            }
        };
        let mut blocked = false;
        if let Some(r) = &mut self.run {
            let d = r.def;
            if !step.prefer.is_empty() && !step.prefer.iter().any(|a| a.matches(mv)) {
                r.blocked += 1;
            } else {
                r.blocked = 0;
            }
            // The main piece fired (cash-in used / charge committed).
            self.fired |= (PLANS[d].pick)(b, r, mv);
            blocked = r.blocked >= MAX_BLOCKED && r.cash.is_none();
        }
        if blocked {
            self.end(End::Abort);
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
        let view = ctx.singles_view();
        if self.usable.as_ref().is_some_and(|u| u.is_empty()) {
            // No plan on this team: plain Hell, no board.
            self.at = (view.cpu_active, view.opp_active, turn_id(ctx.sim, view.bk));
            return Action::Single(self.hell(ctx));
        }
        let mut b = self.board(ctx.sim, ctx.seat, view, ctx.peek);
        if self.usable.is_none() {
            let mut usable = self.cfg.persona.support(&b.lanes);
            // Ablation: `PLAN_ONLY=name[,name]` keeps just those plans.
            if let Ok(only) = std::env::var("PLAN_ONLY") {
                usable.retain(|&d| only.split(',').any(|n| n == PLANS[d].name));
            }
            self.usable = Some(usable);
        }
        let free = view.switch_flag == 2 && b.turn > 0;
        // Probe before `check`: a plan that ends there can be replaced by one started this decision.
        let reads = self.usable.as_ref().is_some_and(|u| u.iter().any(|&d| PLANS[d].reads_lands));
        if free && reads && self.run.is_some() && b.me < b.lanes.len() {
            let before = opp_hp_sum(ctx.sim, ctx.seat, view.bk, view.p0.len());
            for l in 0..4u8 {
                let cash_in = b.lanes[b.me][l as usize].is_some_and(|n| roles_of(n).any(|r| matches!(r, Role::CashIn(_))));
                if b.damaging[b.me][l as usize] || cash_in {
                    b.lands[l as usize] = lands(ctx.sim, ctx.seat, view.bk, view.p0.len(), before, l, ctx.peek);
                }
            }
        }
        let checked = self.run.as_mut().and_then(|r| (PLANS[r.def].check)(&b, &self.habits, r));
        if let Some(e) = checked {
            self.end(e);
        }
        self.at = (b.me, b.opp, b.turn);
        let mv = if free && self.usable.as_ref().is_some_and(|u| !u.is_empty()) {
            self.decide_free(ctx, &b)
        } else {
            self.hell(ctx) // forced replacement / lead pick: plain Hell
        };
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
        let Some(r) = self.run.as_mut() else { return };
        let d = r.def;
        let was_armed = r.armed.is_some();
        let e = (PLANS[d].observe)(r, own, opp, turn);
        // A trap fires when it is set (its payoff is the player walking into it later).
        self.fired |= !was_armed && r.armed.is_some() && PLANS[d].family == Family::Trap;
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
