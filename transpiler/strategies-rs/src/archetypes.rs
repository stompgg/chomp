//! Ordering personas: preference orderings over the PEEKING shipped Hell search, read from move
//! ROLES (`plans::ROLES`) and a few board facts, through the tolerance band (`persona.rs`). Nothing
//! here names a mon: a persona works on any team whose moves carry its roles, and plays Hell (up to
//! the band) wherever its rule does not apply.
//!
//! * Sweeper: its curated setup move (`Role::Setup`) first on a fresh stint, once.
//! * Brawler: no rest while an attack is affordable; a KO that strikes first, then attacks by damage.
//! * Hexer: statuses every opposing mon it meets before committing to damage, then cashes the
//!   status in (status-conditional moves; the free turn a sleeping / zapped target gives).
//! * Fortress: guards and heals when hurt, rests to bank stamina, chips with status.
//! * Countdown: casts delayed payoffs (timers, stored hits, lingering fields), then plays on.
//! * FieldLord: keeps battlefield effects up and plays to its own: switch-ins under Chain
//!   Expansion, the field's user under Storm / Overclock, rests under Hard Reset.
//!
//! Outside its rule every row ties, so the band keeps Hell's pick: a persona never borrows another's
//! ordering (ranking attacks by damage is the Brawler's).

use std::cmp::Reverse;

use crate::bot::{Action, Bot, DecisionCtx};
use crate::bots::SearchBot;
use crate::evaluator::{stat_sat_score, HELL_WEIGHTS};
use crate::persona::{band_decide, row_bases, Pref, RowBase};
use crate::plans::{lane_has, read_field, roles_of, FieldState, Fld, Lanes, Role};
use crate::roster::move_name_of;
use crate::search::{RootValues, MUNCH_SINGLES, MUNCH_SINGLES_DEPTH};
use crate::sim::Sim;
use crate::view::{
    front_of, is_statused, mon_current_hp, mon_current_stamina, mon_status_class, move_slot, skips_turn, turn_id, Mv,
    NO_OP_INDEX, STATUS_BURN, STATUS_FROSTBITE, STATUS_PANIC, VCPU, VOPP,
};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Arch {
    Sweeper,
    Brawler,
    /// The Brawler's ordering without its no-rest rule (the Ramp's late phase, `plans.rs`).
    BrawlerOrder,
    Hexer,
    Fortress,
    Countdown,
    FieldLord,
}

pub const ARCHES: [(Arch, &str); 6] = [
    (Arch::Sweeper, "sweeper"),
    (Arch::Brawler, "brawler"),
    (Arch::Hexer, "hexer"),
    (Arch::Fortress, "fortress"),
    (Arch::Countdown, "countdown"),
    (Arch::FieldLord, "fieldlord"),
];

impl Arch {
    /// (delta, cat): the band below the best allowed value inside which preference decides, and the
    /// catastrophe margin that brings forbidden rows back (eval units).
    fn band(self) -> (f64, f64) {
        match self {
            Arch::Sweeper => (20.0, 120.0),
            Arch::Brawler | Arch::BrawlerOrder => (10.0, 120.0),
            _ => (40.0, 120.0),
        }
    }
}

/// Own stat_sat above this counts as "boosted".
const BOOSTED: f64 = 0.05;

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
    /// The own active is boosted; the lane holding its curated setup move.
    boosted: bool,
    setup_lane: Option<u8>,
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
    inner: SearchBot,
    /// Own active of the current stint (any change of active starts one) and the lanes it used.
    stint_mon: usize,
    used: u8,
    base_fields: Option<usize>,
}

impl ArchBot {
    pub fn new(name: &'static str, arch: Arch) -> Self {
        ArchBot {
            name,
            arch,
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

/// The persona's tools are on the active (otherwise it plays the shipped pick).
fn tooled(arch: Arch, rows: &[Row], f: &Facts) -> bool {
    match arch {
        Arch::Sweeper => f.setup_lane.is_some() || f.boosted,
        Arch::Brawler | Arch::BrawlerOrder => rows.iter().any(|r| r.base.attack.is_some()),
        _ => true,
    }
}

/// (forbid, preference) for one row. Rank 0 is most preferred; ties go to guidance value.
fn order(arch: Arch, r: &Row, f: &Facts, used: u8) -> (bool, Pref) {
    let rank = |k: u8| (false, (k, Reverse(0)));
    match arch {
        Arch::Sweeper if r.base.attack.is_none() && r.base.lane == f.setup_lane && r.fresh(used) && !f.boosted => rank(0),
        // Brawler (only asked when an attack is on offer): no rest while it can attack.
        Arch::Brawler | Arch::BrawlerOrder => match r.base {
            RowBase { attack: Some(dmg), ko: true, first: true, .. } => (false, (0, Reverse(dmg))),
            RowBase { attack: Some(dmg), .. } => (false, (1, Reverse(dmg))),
            RowBase { rest: true, .. } => (arch == Arch::Brawler, (3, Reverse(0))),
            RowBase { switch_to: Some(_), .. } => rank(3),
            _ => rank(2),
        },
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

    fn decide(&mut self, ctx: &mut DecisionCtx<'_>) -> Action {
        let view = ctx.singles_view();
        let (bk, seat, me) = (view.bk, ctx.seat, view.cpu_active);
        let field = read_field(ctx.sim, seat, bk);
        let base_fields = *self.base_fields.get_or_insert(field.count);
        if me != self.stint_mon {
            self.stint_mon = me;
            self.used = 0;
        }
        if view.switch_flag != 2 || turn_id(ctx.sim, bk) == 0 {
            return self.inner.decide(ctx); // forced replacement / lead pick: plain Hell
        }
        let front = front_of(view, ctx.peek);
        let opp = ctx.peek.unwrap_or(Mv { move_index: NO_OP_INDEX, extra_data: 0 });
        let lanes: Lanes = std::array::from_fn(|i| move_slot(ctx.sim, seat, bk, VCPU, me, i).and_then(move_name_of));
        let facts = Facts {
            hp: frac(view.p1[me].hp, view.p1[me].max_hp),
            stamina: mon_current_stamina(ctx.sim, seat, bk, VCPU, me),
            boosted: stat_sat_score(ctx.sim, seat, bk, VCPU, me) > BOOSTED,
            setup_lane: lane_has(&lanes, &|r| r == Role::Setup),
            fields: field.count.saturating_sub(base_fields),
            front_status: mon_status_class(ctx.sim, seat, bk, VOPP, front),
            front_skips: skips_turn(ctx.sim, seat, bk, VOPP, front),
            own_hp_abs: mon_current_hp(ctx.sim, seat, bk, VCPU, me),
            front_hp_abs: mon_current_hp(ctx.sim, seat, bk, VOPP, front),
            field,
        };
        let (arch, used) = (self.arch, self.used);
        let mut rule = |sim: &mut Sim, rv: &RootValues| {
            let rows: Vec<Row> = row_bases(sim, seat, view, front, opp, &rv.rows).into_iter().map(Row::of).collect();
            tooled(arch, &rows, &facts).then(|| rows.iter().map(|r| order(arch, r, &facts, used)).unzip())
        };
        let (delta, cat) = arch.band();
        let mv = band_decide(&mut self.inner, ctx, delta, cat, &mut rule);
        if mv.move_index < 4 {
            self.used |= 1 << mv.move_index;
        }
        Action::Single(mv)
    }
}
