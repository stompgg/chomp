//! Archetype CPUs (prototypes): preference orderings over the PEEKING shipped Hell search, read from
//! move ROLES (`plans::ROLES`) and a few board facts, through the tolerance band (`persona::band_pick`).
//! Nothing here names a mon: an archetype works on any team whose moves carry its roles, and plays
//! Hell (up to the band) wherever its rule does not apply.
//!
//! Hypotheses (see `notes/PERSONAS.md`, "Archetype round"; Saboteur, Ace, Snowball and Martyr were
//! measured and dropped):
//! * Hexer: statuses every opposing mon it meets before committing to damage, then cashes the
//!   status in (status-conditional moves; the free turn a sleeping / zapped target gives).
//! * Fortress: guards and heals when hurt, rests to bank stamina, chips with status.
//! * Countdown: casts delayed payoffs (timers, stored hits, lingering fields), then plays on.
//! * FieldLord: keeps battlefield effects up and plays to its own: switch-ins under Chain
//!   Expansion, the field's user under Storm / Overclock, rests under Hard Reset.

use std::cmp::Reverse;

use crate::bot::{Action, Bot, DecisionCtx};
use crate::bots::SearchBot;
use crate::evaluator::HELL_WEIGHTS;
use crate::persona::{band_pick, row_bases, RowBase};
use crate::plans::{env_or, read_field, roles_of, FieldState, Fld, Role};
use crate::search::{decide_styled, RootValues, MUNCH_SINGLES, MUNCH_SINGLES_DEPTH};
use crate::sim::Sim;
use crate::view::{
    front_of, is_statused, mon_current_hp, mon_current_stamina, mon_status_class, skips_turn, turn_id, STATUS_BURN,
    STATUS_FROSTBITE, STATUS_PANIC, VCPU, VOPP,
};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Arch {
    Hexer,
    Fortress,
    Countdown,
    FieldLord,
}

pub const ARCHES: [(Arch, &str); 4] =
    [(Arch::Hexer, "hexer"), (Arch::Fortress, "fortress"), (Arch::Countdown, "countdown"), (Arch::FieldLord, "fieldlord")];

/// Band below the best allowed value and the catastrophe margin (eval units); `STYLE_DELTA` /
/// `STYLE_CAT` override for sweeps.
pub const ARCH_DELTA: f64 = 40.0;
pub const ARCH_CAT: f64 = 120.0;

/// What a root row is, for the orderings: its base read plus the move's roles.
#[derive(Clone, Copy, Debug, Default)]
struct Row {
    base: RowBase,
    status_chance: u32,
    debuff: bool,
    guard: bool,
    delayed: bool,
    global: bool,
    setup: bool,
    pivot: bool,
    /// Pays off on a statused target (`Some(class)` = that class only), and costs the user its
    /// own HP share (Grave Affliction).
    cash_in: Option<Option<u8>>,
    mutual: bool,
    /// Profits from this field.
    use_field: Option<Fld>,
}

impl Row {
    fn of(base: RowBase) -> Row {
        let mut r = Row { base, ..Default::default() };
        let Some(n) = base.name else { return r };
        for x in roles_of(n) {
            match x {
                Role::Status(_, c) => r.status_chance += c as u32,
                Role::Debuff => r.debuff = true,
                Role::Guard => r.guard = true,
                Role::Delayed => r.delayed = true,
                Role::Global => r.global = true,
                Role::Setup => r.setup = true,
                Role::SelfPivot | Role::ForceSwitch => r.pivot = true,
                Role::CashIn(c) => {
                    r.cash_in.get_or_insert(c);
                }
                Role::Mutual => r.mutual = true,
                Role::UseField(f) => {
                    r.use_field.get_or_insert(f);
                }
                _ => {}
            }
        }
        r
    }

    fn fresh(&self, used: u8) -> bool {
        self.base.lane.is_some_and(|l| used & (1 << l) == 0)
    }

    fn rest(&self) -> bool {
        self.base.rest
    }
}

/// Board facts the orderings read (CPU perspective, at the decision).
struct Facts {
    hp: f64,
    stamina: i64,
    /// Battlefield effects up beyond the battle's defaults.
    fields: usize,
    /// Status class of the mon in front, whether it skips its next action (asleep, zapped), and
    /// the own active's and its current HP (absolute, for mutual cash-ins).
    front_status: u8,
    front_skips: bool,
    own_hp_abs: i64,
    front_hp_abs: i64,
    field: FieldState,
}

impl Facts {
    fn front_statused(&self) -> bool {
        is_statused(self.front_status)
    }
}

#[derive(Clone)]
pub struct ArchBot {
    name: &'static str,
    arch: Arch,
    delta: f64,
    cat: f64,
    inner: SearchBot,
    /// Own active of the current stint and the lanes it used.
    stint_mon: usize,
    used: u8,
    base_fields: Option<usize>,
}

impl ArchBot {
    pub fn new(name: &'static str, arch: Arch) -> Self {
        ArchBot {
            name,
            arch,
            delta: env_or("STYLE_DELTA", ARCH_DELTA),
            cat: env_or("STYLE_CAT", ARCH_CAT),
            inner: SearchBot::new(HELL_WEIGHTS, MUNCH_SINGLES_DEPTH, true, false, MUNCH_SINGLES),
            stint_mon: usize::MAX,
            used: 0,
            base_fields: None,
        }
    }
}

fn frac(hp: i64, max: i64) -> f64 {
    hp.max(0) as f64 / max.max(1) as f64
}

type Pref = (u8, Reverse<i64>);

/// The Hexer's cash-ins on a statused target: a status-conditional move (a mutual one only while it
/// trades up); the free turn a sleeping / zapped target hands over, spent on any investment (set-up,
/// field, debuff, or a heal when hurt); and, against damage-over-time statuses (burn, frostbite,
/// panic), stalling for the ticks: guarding when hurt, resting when out of stamina.
fn hexer_cash(r: &Row, f: &Facts, used: u8) -> bool {
    let fresh = r.fresh(used);
    let pays = r.cash_in.is_some_and(|c| c.is_none_or(|k| k == f.front_status)) && (!r.mutual || f.front_hp_abs > f.own_hp_abs);
    let free = f.front_skips && fresh && (r.setup || r.global || r.debuff || (r.guard && f.hp < 0.7));
    let ticking = matches!(f.front_status, STATUS_BURN | STATUS_FROSTBITE | STATUS_PANIC)
        && ((r.guard && fresh && f.hp < 0.7) || (r.rest() && f.stamina <= 1));
    pays || free || ticking
}

/// FieldLord's cash-ins: switch-ins under its Chain Expansion, the field's own user under its Storm
/// / Overclock, a rest under its Hard Reset.
fn fieldlord_cash(r: &Row, f: &Facts) -> bool {
    let own = |x: Fld| f.field.own_left(x) > 0;
    (own(Fld::Chain) && (r.pivot || r.base.switch_to.is_some()))
        || (own(Fld::Storm) && r.use_field == Some(Fld::Storm))
        || (own(Fld::Overclock) && r.use_field == Some(Fld::Overclock))
        || (f.field.hard_reset[1] && r.rest() && (f.hp < 0.8 || f.stamina <= 2))
}

/// (forbid, preference) for one row. Rank 0 is most preferred; ties go to guidance value, so
/// outside an archetype's own rule every row ties and the band keeps Hell's pick (an archetype must
/// not borrow another's ordering, e.g. ranking attacks by damage is the Brawler's).
fn order(arch: Arch, r: &Row, f: &Facts, used: u8) -> (bool, Pref) {
    let rank = |k: u8| (false, (k, Reverse(0)));
    match arch {
        Arch::Hexer if !f.front_statused() && r.status_chance > 0 => (false, (0, Reverse(r.status_chance as i64))),
        Arch::Hexer if f.front_statused() => rank(if hexer_cash(r, f, used) { 0 } else { 1 }),
        Arch::Fortress if r.guard && r.fresh(used) && f.hp < 0.7 => rank(0),
        Arch::Fortress if r.rest() && f.stamina <= 1 => rank(0),
        Arch::Fortress if r.status_chance > 0 && r.base.attack.is_none() && !f.front_statused() => rank(1),
        Arch::Fortress => rank(2),
        Arch::Countdown if r.delayed && r.fresh(used) => rank(0),
        // Play to the own field first, then set another one.
        Arch::FieldLord if fieldlord_cash(r, f) => rank(0),
        Arch::FieldLord if r.global && f.fields < 2 && r.fresh(used) => rank(1),
        Arch::FieldLord => rank(2),
        _ => rank(1),
    }
}

impl Bot for ArchBot {
    fn name(&self) -> &'static str {
        self.name
    }

    fn reset(&mut self) {
        *self = ArchBot::new(self.name, self.arch);
    }

    fn decide(&mut self, ctx: &mut DecisionCtx<'_>) -> Action {
        let view = ctx.singles_view();
        let bk = view.bk;
        let turn = turn_id(ctx.sim, bk);
        let seat = ctx.seat;
        let field = read_field(ctx.sim, seat, bk);
        let base_fields = *self.base_fields.get_or_insert(field.count);
        if view.switch_flag != 2 || turn == 0 {
            return self.inner.decide(ctx); // forced replacement / lead pick: plain Hell
        }
        if view.cpu_active != self.stint_mon {
            self.stint_mon = view.cpu_active;
            self.used = 0;
        }
        let front = front_of(view, ctx.peek);
        let me = view.cpu_active;
        let facts = Facts {
            hp: frac(view.p1[me].hp, view.p1[me].max_hp),
            stamina: mon_current_stamina(ctx.sim, seat, bk, VCPU, me),
            fields: field.count.saturating_sub(base_fields),
            front_status: mon_status_class(ctx.sim, seat, bk, VOPP, front),
            front_skips: skips_turn(ctx.sim, seat, bk, VOPP, front),
            own_hp_abs: mon_current_hp(ctx.sim, seat, bk, VCPU, me),
            front_hp_abs: mon_current_hp(ctx.sim, seat, bk, VOPP, front),
            field,
        };
        let (pm, peek, opts) = self.inner.prepare(ctx);
        let (arch, delta, cat, used) = (self.arch, self.delta, self.cat, self.used);
        let mut policy = |sim: &mut Sim, rv: &mut RootValues| -> usize {
            let (forbid, pref): (Vec<bool>, Vec<Pref>) =
                row_bases(sim, seat, view, front, &rv.rows).into_iter().map(|b| order(arch, &Row::of(b), &facts, used)).unzip();
            band_pick(sim, rv, &forbid, &[], &pref, delta, cat)
        };
        // Guidance band = delta: see persona.rs.
        let mv = decide_styled(ctx.sim, seat, view, pm, &self.inner.weights, MUNCH_SINGLES_DEPTH, peek, ctx.rng, &opts, delta, &mut policy);
        self.inner.record(mv);
        if mv.move_index < 4 {
            self.used |= 1 << mv.move_index;
        }
        Action::Single(mv)
    }
}
