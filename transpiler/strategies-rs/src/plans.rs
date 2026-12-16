//! Plan personas (prototype): multi-turn plans run through the tolerance band over the PEEKING
//! shipped Hell search (`persona.rs`).
//!
//! A plan ([`PlanDef`]) is data plus small predicates: which pieces it binds on the board
//! (`enable`), the current step's preference/forbid rule (`step`), and how a turn arms, pays off or
//! aborts it (`check` at the next decision, `observe` right after both seats commit). Steps go through
//! the same band as the play styles, so a step never costs more than `delta` against Hell's best
//! row (`cat` for forbids).
//!
//! Selection runs at plan boundaries only: each enabled instance is rolled out for a few turns
//! against a player model (blind, on fresh salts) next to a plain-Hell rollout of the same turns.
//! An instance qualifies if it reaches its payoff in every rollout and gives up at most `eps`; the
//! best by (flavour, gain) starts. Selection never sees the reveal.
//!
//! Habits come from the opponent's past actions only ([`Habits`], fed by `Bot::observe`). A trap
//! move that the reveal would make free (Rock Pull) is `reserved`: outside its own step it is
//! forbidden, and inside the step it is committed from BLIND root values, so the reveal cannot
//! decide whether the trap is sprung.
//!
//! With no plan running and no reserved move on the active, the persona is the shipped search.

use std::cell::Cell;
use std::cmp::Reverse;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::time::{Duration, Instant};

use chomp_engine::Engine;
use chomp_rt::U256;

use crate::bot::{Action, BotConfig, Bot, DecisionCtx};
use crate::bots::{self, SearchBot};
use crate::evaluator::{score_state, HELL_WEIGHTS};
use crate::jsrng::{derive, random_salt, JsRng};
use crate::persona::{add_decide_time, band_pick};
use crate::search::{decide_styled, decide_with, RootValues, MUNCH_SINGLES, MUNCH_SINGLES_DEPTH};
use crate::sim::Sim;
use crate::view::{capture_view, move_slot, turn_id, BattleView, Mv, Seat, NO_OP_INDEX, SWITCH_MOVE_INDEX, VCPU};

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
    /// Own team's equipped move names per lane.
    pub lanes: Vec<[Option<&'static str>; 4]>,
}

impl Board {
    pub fn lane(&self, mon: usize, name: &str) -> Option<u8> {
        self.lanes.get(mon)?.iter().position(|n| *n == Some(name)).map(|l| l as u8)
    }

    /// The first living own mon carrying `name`, with its lane.
    pub fn find(&self, name: &str) -> Option<(usize, u8)> {
        (0..self.lanes.len()).filter(|&m| self.own_alive[m]).find_map(|m| self.lane(m, name).map(|l| (m, l)))
    }

    fn has_piece(&self, name: &str) -> bool {
        (0..self.lanes.len()).any(|m| self.lane(m, name).is_some())
    }
}

const STATUS_FROSTBITE: u8 = 2;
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

// ── Plan records ─────────────────────────────────────────────────────────────────────────────

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Family {
    Prime,
    Trap,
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
    /// Optional first piece (the primer), then the main piece (cash-in / trap): (own mon, lane).
    pub primer: Option<(usize, u8)>,
    pub piece: (usize, u8),
    /// Plan-specific lane (the tabooed move).
    pub lane: u8,
}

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
    pub primed_seen: bool,
    /// Turn the plan's main piece fired (cash-in used / trap set).
    pub armed: Option<u64>,
    /// A cash-in this turn: the target's HP before it, and whether a different mon primed it.
    pub cash: Option<(i64, bool)>,
    /// Pre-turn context of the last free decision: (own active, opposing active).
    pub at: (usize, usize),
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
}

pub const CAUSES: [(Cause, &str); 9] = [
    (Cause::Horizon, "horizon"),
    (Cause::TargetKo, "target-ko"),
    (Cause::PieceKo, "piece-ko"),
    (Cause::Cleansed, "cleansed"),
    (Cause::TargetLeft, "target-left"),
    (Cause::Blocked, "blocked"),
    (Cause::CashMissed, "cash-missed"),
    (Cause::HabitStopped, "habit-stopped"),
    (Cause::TrapMissed, "trap-missed"),
];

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
    /// Moves the team must carry for the plan to exist at all (auto-pick).
    pub pieces: &'static [&'static str],
    /// Moves only this plan's own step may use.
    pub reserved: &'static [&'static str],
    pub enable: fn(&Board, &Habits) -> Vec<Inst>,
    pub step: fn(&Board, &Run) -> Step,
    /// At the next decision, on the post-turn board.
    pub check: fn(&Board, &Habits, &mut Run) -> Option<End>,
    /// Right after both seats committed: (own move, opposing move, turn).
    pub observe: fn(&mut Run, Mv, Option<Mv>, u64) -> Option<End>,
    /// Selection preference among instances that clear the gate (higher first).
    pub flavour: fn(&Board, &Inst) -> u8,
}

fn no_flavour(_: &Board, _: &Inst) -> u8 {
    0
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

// Prime, then cash in.

fn frostbitten(b: &Board, t: usize) -> bool {
    b.opp_status[t] == STATUS_FROSTBITE
}

fn statused(b: &Board, t: usize) -> bool {
    b.opp_status[t] != 0 && b.opp_status[t] != STATUS_BLESSED
}

fn enable_freeze(b: &Board, _: &Habits) -> Vec<Inst> {
    let t = b.opp;
    let Some(piece) = b.find("Deep Freeze") else { return vec![] };
    if !b.opp_alive[t] {
        return vec![];
    }
    if frostbitten(b, t) {
        return vec![Inst { target: t, primer: None, piece, lane: 0 }];
    }
    if b.opp_status[t] != 0 {
        return vec![];
    }
    b.find("Chill Out").map(|p| Inst { target: t, primer: Some(p), piece, lane: 0 }).into_iter().collect()
}

fn enable_grave(b: &Board, _: &Habits) -> Vec<Inst> {
    let t = b.opp;
    let Some(piece) = b.find("Grave Affliction") else { return vec![] };
    if !b.opp_alive[t] {
        return vec![];
    }
    if statused(b, t) {
        return vec![Inst { target: t, primer: None, piece, lane: 0 }];
    }
    if b.opp_status[t] != 0 {
        return vec![];
    }
    ["Chill Out", "Wither Away"]
        .iter()
        .filter_map(|n| b.find(n))
        .map(|p| Inst { target: t, primer: Some(p), piece, lane: 0 })
        .collect()
}

fn prime_ready(def: usize, b: &Board, t: usize) -> bool {
    if PLANS[def].name == "freeze" {
        frostbitten(b, t)
    } else {
        statused(b, t)
    }
}

fn prime_step(b: &Board, r: &Run) -> Step {
    let t = r.inst.target;
    let squat = b.lane(b.me, "Pistol Squat");
    if b.opp != t {
        // Drag the primed target back in.
        return Step { prefer: squat.map(Act::Lane).into_iter().collect(), ..Default::default() };
    }
    // Hold the target in: no forced switch while it is in front.
    let forbid = squat.map(Act::Lane).into_iter().collect();
    let piece = if prime_ready(r.def, b, t) { r.inst.piece } else { r.inst.primer.unwrap_or(r.inst.piece) };
    Step { prefer: vec![use_piece(b, piece)], forbid, blind: false }
}

fn prime_check(b: &Board, _: &Habits, r: &mut Run) -> Option<End> {
    let t = r.inst.target;
    if let Some((before, cross)) = r.cash.take() {
        let ko = !b.opp_alive[t];
        let hp = b.opp_hp[t];
        let landed = ko
            || if PLANS[r.def].name == "freeze" {
                hp < before && !frostbitten(b, t)
            } else {
                (before - hp) * 3 >= before
            };
        return Some(if landed {
            End::Paid { cross }
        } else {
            End::Abort(Cause::CashMissed)
        });
    }
    if !b.opp_alive[t] {
        return Some(End::Abort(Cause::TargetKo));
    }
    if !b.own_alive[r.inst.piece.0] {
        return Some(End::Abort(Cause::PieceKo));
    }
    if prime_ready(r.def, b, t) {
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
/// Somniphobia's duration in rounds.
const SOMNIA_ROUNDS: u64 = 4;

fn enable_taboo(b: &Board, h: &Habits) -> Vec<Inst> {
    let t = b.opp;
    match (b.find("Invoke Taboo"), h.repeat(t, HABIT_N, REPEAT_OF)) {
        (Some(piece), Some(lane)) if b.opp_alive[t] => vec![Inst { target: t, primer: None, piece, lane }],
        _ => vec![],
    }
}

fn enable_rest_trap(name: &str, b: &Board, h: &Habits) -> Vec<Inst> {
    match b.find(name) {
        Some(piece) if h.rests(HABIT_WINDOW) >= HABIT_N => vec![Inst { target: b.opp, primer: None, piece, lane: 0 }],
        _ => vec![],
    }
}

fn enable_somnia(b: &Board, h: &Habits) -> Vec<Inst> {
    enable_rest_trap("Somniphobia", b, h)
}

fn enable_reset(b: &Board, h: &Habits) -> Vec<Inst> {
    enable_rest_trap("Hard Reset", b, h)
}

fn enable_pull(b: &Board, h: &Habits) -> Vec<Inst> {
    match b.find("Rock Pull") {
        Some(piece) if h.switches(SWITCH_WINDOW) >= SWITCH_HABIT_N => vec![Inst { target: b.opp, primer: None, piece, lane: 0 }],
        _ => vec![],
    }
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
        Some(t) if PLANS[r.def].name == "somnia" && b.turn > t + SOMNIA_ROUNDS => Some(End::Abort(Cause::HabitStopped)),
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

/// Every plan in the library; personas pick theirs by index.
pub static PLANS: &[PlanDef] = &[
    PlanDef {
        name: "freeze",
        family: Family::Prime,
        horizon: 5,
        cooldown: 2,
        pieces: &["Deep Freeze"],
        reserved: &[],
        enable: enable_freeze,
        step: prime_step,
        check: prime_check,
        observe: none_observe,
        flavour: cross_mon,
    },
    PlanDef {
        name: "grave",
        family: Family::Prime,
        horizon: 5,
        cooldown: 2,
        pieces: &["Grave Affliction"],
        reserved: &[],
        enable: enable_grave,
        step: prime_step,
        check: prime_check,
        observe: none_observe,
        flavour: cross_mon,
    },
    PlanDef {
        name: "taboo",
        family: Family::Trap,
        horizon: 5,
        cooldown: 3,
        pieces: &["Invoke Taboo"],
        reserved: &[],
        enable: enable_taboo,
        step: taboo_step,
        check: taboo_check,
        observe: taboo_observe,
        flavour: no_flavour,
    },
    PlanDef {
        name: "somnia",
        family: Family::Trap,
        horizon: 6,
        cooldown: 3,
        pieces: &["Somniphobia"],
        reserved: &[],
        enable: enable_somnia,
        step: rest_trap_step,
        check: rest_trap_check,
        observe: rest_trap_observe,
        flavour: no_flavour,
    },
    PlanDef {
        name: "reset",
        family: Family::Trap,
        horizon: 6,
        cooldown: 3,
        pieces: &["Hard Reset"],
        reserved: &[],
        enable: enable_reset,
        step: rest_trap_step,
        check: rest_trap_check,
        observe: rest_trap_observe,
        flavour: no_flavour,
    },
    PlanDef {
        name: "pull",
        family: Family::Trap,
        horizon: 4,
        cooldown: 2,
        pieces: &["Rock Pull"],
        reserved: &["Rock Pull"],
        enable: enable_pull,
        step: pull_step,
        check: pull_check,
        observe: pull_observe,
        flavour: no_flavour,
    },
];

pub const N_PLANS: usize = 6;

// ── Personas ─────────────────────────────────────────────────────────────────────────────────

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Persona {
    /// Prime a status, then cash it in (Deep Freeze, Grave Affliction).
    Alchemist,
    /// Read habits, set the matching trap (Invoke Taboo, Somniphobia, Hard Reset, Rock Pull).
    Trickster,
}

impl Persona {
    pub fn plans(self) -> &'static [usize] {
        match self {
            Persona::Alchemist => &[0, 1],
            Persona::Trickster => &[2, 3, 4, 5],
        }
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
}

pub const ALCHEMIST_DELTA: f64 = 200.0;
pub const TRICKSTER_DELTA: f64 = 200.0;
pub const PLAN_CAT: f64 = 120.0;
pub const PLAN_EPS: f64 = 80.0;

impl PlanCfg {
    pub fn new(persona: Persona) -> Self {
        let delta = match persona {
            Persona::Alchemist => ALCHEMIST_DELTA,
            Persona::Trickster => TRICKSTER_DELTA,
        };
        PlanCfg {
            persona,
            delta,
            cat: PLAN_CAT,
            eps: PLAN_EPS,
            roll_turns: 4,
            roll_salts: 2,
            model: bots::HEURISTIC,
            roll_depth: 2,
            // The Alchemist runs cross-mon cash-ins only: the same-mon Pengym line is already Hell's.
            min_flavour: (persona == Persona::Alchemist) as u8,
        }
    }

    /// The defaults, overridden by `PLAN_DELTA` / `PLAN_CAT` / `PLAN_EPS` / `PLAN_TURNS` /
    /// `PLAN_SALTS` / `PLAN_MODEL` (measurement sweeps).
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
    pub aborted: [[u64; 9]; N_PLANS],
    /// Free decisions spent in finished plans.
    pub length: [u64; N_PLANS],
    /// Rollout value given up against plain Hell at selection (eval units, summed).
    pub gave_up: [f64; N_PLANS],
    /// Selection boundaries that ran rollouts, and their wall time.
    pub selections: u64,
    pub select_time: Duration,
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
            for c in 0..9 {
                self.aborted[i][c] += o.aborted[i][c];
            }
        }
        self.selections += o.selections;
        self.select_time += o.select_time;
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
    lanes: Vec<[Option<&'static str>; 4]>,
    /// Plans the team can ever run (auto-pick); empty = plain Hell.
    usable: Vec<usize>,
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
            usable: Vec::new(),
            status_prev: Vec::new(),
            status_src: Vec::new(),
            prev_me: usize::MAX,
            at: (usize::MAX, usize::MAX, 0),
            sel_wait: 0,
            depth: MUNCH_SINGLES_DEPTH,
            rollout: false,
            fired: false,
            outcome: None,
        }
    }

    fn stat(&self, f: impl FnOnce(&mut PlanStats)) {
        if !self.rollout {
            bump(f);
        }
    }

    fn board(&mut self, sim: &mut Sim, seat: Seat, view: &BattleView) -> Board {
        let bk = view.bk;
        if self.lanes.is_empty() {
            self.lanes = (0..view.p1.len())
                .map(|m| {
                    let mut l = [None; 4];
                    for (i, slot) in l.iter_mut().enumerate() {
                        *slot = move_slot(sim, seat, bk, VCPU, m, i).and_then(crate::roster::move_name_of);
                    }
                    l
                })
                .collect();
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
        Board {
            turn: turn_id(sim, bk),
            me: view.cpu_active,
            opp: view.opp_active,
            own_alive: view.p1.iter().map(|m| !m.ko).collect(),
            opp_alive: view.p0.iter().map(|m| !m.ko).collect(),
            opp_hp: view.p0.iter().map(|m| m.hp).collect(),
            opp_status,
            status_src: self.status_src.clone(),
            lanes: self.lanes.clone(),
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
                cands.extend((PLANS[d].enable)(b, &self.habits).into_iter().filter(|i| (PLANS[d].flavour)(b, i) >= min).map(|i| (d, i)));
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
        let (base, _) = self.roll(sim, seat, None, seed);
        // Best (flavour, gain) among instances that reach their payoff and give up at most `eps`.
        let mut best: Option<((u8, f64), usize, Inst)> = None;
        for &(d, inst) in &cands {
            let run = Run { def: d, inst, age: 0, blocked: 0, absent: 0, primed_seen: false, armed: None, cash: None, at: (b.me, b.opp) };
            let (v, reached) = self.roll(sim, seat, Some(run), seed);
            // A plan must reach its payoff (a trap: get set) in every rollout, not just cost little.
            if reached < self.cfg.roll_salts.max(1) {
                continue;
            }
            let v = v - base;
            if v < -self.cfg.eps {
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
                self.run =
                    Some(Run { def: d, inst, age: 0, blocked: 0, absent: 0, primed_seen: false, armed: None, cash: None, at: (b.me, b.opp) });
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
    fn roll(&self, sim: &mut Sim, seat: Seat, run: Option<Run>, seed: u32) -> (f64, u32) {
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
            let ok = match PLANS.get(run.as_ref().map_or(usize::MAX, |r| r.def)).map(|d| d.family) {
                Some(Family::Prime) => matches!(cpu.outcome, Some(End::Paid { .. })) || (cpu.fired && cpu.run.is_some()),
                Some(Family::Trap) => cpu.fired,
                None => false,
            };
            reached += ok as u32;
        }
        (acc / self.cfg.roll_salts.max(1) as f64, reached)
    }

    /// Reserved lanes on the active that the current step does not ask for.
    fn reserved_forbid(&self, b: &Board, step: &Step) -> Vec<Act> {
        let mut out = Vec::new();
        for &d in &self.usable {
            for name in PLANS[d].reserved {
                if let Some(l) = b.lane(b.me, name) {
                    if !step.prefer.contains(&Act::Lane(l)) {
                        out.push(Act::Lane(l));
                    }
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
        let (mv, dev) = if step.prefer.is_empty() && step.forbid.is_empty() && reserved.is_empty() {
            (self.hell(ctx), false)
        } else {
            self.styled(ctx, step.clone(), reserved)
        };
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
            // A cash-in fired at a primed target in front.
            if PLANS[d].family == Family::Prime
                && b.me == r.inst.piece.0
                && mv.move_index == r.inst.piece.1
                && b.opp == r.inst.target
                && prime_ready(d, b, r.inst.target)
            {
                r.cash = Some((b.opp_hp[r.inst.target], b.status_src[r.inst.target] != Some(b.me)));
                r.armed = Some(b.turn);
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
        let b = self.board(ctx.sim, ctx.seat, view);
        if self.usable.is_empty() && self.at.0 == usize::MAX {
            self.usable = self.cfg.persona.plans().iter().copied().filter(|&d| PLANS[d].pieces.iter().all(|p| b.has_piece(p))).collect();
        }
        let checked = self.run.as_mut().and_then(|r| (PLANS[r.def].check)(&b, &self.habits, r));
        if let Some(e) = checked {
            self.end(e);
        }
        self.at = (b.me, b.opp, b.turn);
        let mv = if view.switch_flag != 2 || b.turn == 0 || self.usable.is_empty() {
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
