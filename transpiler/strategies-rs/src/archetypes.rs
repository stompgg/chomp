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

use chomp_engine::Enums::MoveClass;

use crate::bot::{Action, Bot, DecisionCtx};
use crate::bots::SearchBot;
use crate::persona::{band_decide, row_bases, Pref, RowBase};
use crate::plans::{lane_has, read_field, roles_of, FieldState, Fld, Lanes, Role};
use crate::roster::move_name_of;
use crate::search::RootValues;
use crate::sim::Sim;
use crate::view::{
    decode_meta, front_of, is_statused, mon_status_class, move_slot, skips_turn, turn_id, Mv,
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

impl Arch {
    /// (delta, cat): the band below the best allowed value inside which preference decides, and the
    /// catastrophe margin that brings forbidden rows back (eval units).
    /// The persona's lead rule (`solo_lead.rs`); Field Lord and the Ramp's late ordering lead as the
    /// search does.
    fn lead(self) -> Option<crate::solo_lead::Lead> {
        use crate::solo_lead::Lead;
        match self {
            Arch::Sweeper => Some(Lead::Sweeper),
            Arch::Brawler => Some(Lead::Brawler),
            Arch::BrawlerOrder => None,
            Arch::Hexer => Some(Lead::Hexer),
            Arch::Fortress => Some(Lead::Fortress),
            Arch::Countdown => Some(Lead::Countdown),
            Arch::FieldLord => None,
        }
    }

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
    arch: Arch,
    inner: SearchBot,
    /// Own active of the current stint (any change of active starts one) and the lanes it used.
    stint_mon: usize,
    used: u8,
    base_fields: Option<usize>,
}

impl ArchBot {
    /// `arch`'s ordering over `inner` (the persona rows use the shipped Hell search).
    pub fn new(inner: SearchBot, arch: Arch) -> Self {
        ArchBot {
            arch,
            inner,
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

/// Whether the ordering can move the pick off the shipped search's this decision, decided before
/// the search over every action the active could submit (each equipped lane, a rest, a switch): a
/// superset of the root rows, read as the rows are except for damage values, which only the
/// Brawler's ordering reads. When it cannot (the tools are absent, or every candidate ties and none
/// is forbidden), [`crate::persona::band_pick`] would return the shipped pick, so the plain search
/// decides without the band's wider guidance pass: the same pick for less work.
fn can_apply(arch: Arch, lanes: &[Option<bool>; 4], names: &Lanes, f: &Facts, used: u8) -> bool {
    let mut cands: Vec<Row> = (0..4u8)
        .filter_map(|i| {
            let damaging = lanes[i as usize]?;
            Some(Row::of(RowBase { lane: Some(i), name: names[i as usize], attack: damaging.then_some(0), ..Default::default() }))
        })
        .collect();
    cands.push(Row::of(RowBase { rest: true, ..Default::default() }));
    cands.push(Row::of(RowBase { switch_to: Some(0), ..Default::default() }));
    if !tooled(arch, &cands, f) {
        return false;
    }
    if matches!(arch, Arch::Brawler | Arch::BrawlerOrder) {
        return true; // ranks attacks by their damage
    }
    let o: Vec<(bool, Pref)> = cands.iter().map(|r| order(arch, r, f, used)).collect();
    o.iter().any(|(forbid, p)| *forbid || *p != o[0].1)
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
    fn decide(&mut self, ctx: &mut DecisionCtx<'_>) -> Action {
        let view = ctx.singles_view();
        let (bk, seat, me) = (view.bk, ctx.seat, view.cpu_active);
        let field = read_field(ctx.sim, seat, bk);
        let base_fields = *self.base_fields.get_or_insert(field.count);
        if me != self.stint_mon {
            self.stint_mon = me;
            self.used = 0;
        }
        if view.switch_flag == 2 && turn_id(ctx.sim, bk) == 0 {
            if let Some(lead) = self.arch.lead() {
                return Action::Single(crate::solo_lead::lead_decide(&mut self.inner, ctx, lead));
            }
        }
        if view.switch_flag != 2 || turn_id(ctx.sim, bk) == 0 {
            return crate::persona::plain(&mut self.inner, ctx); // forced replacement / lead pick: plain Hell
        }
        let front = front_of(view, ctx.peek);
        let opp = ctx.peek.unwrap_or(Mv { move_index: NO_OP_INDEX, extra_data: 0 });
        let lanes: Lanes = std::array::from_fn(|i| move_slot(ctx.sim, seat, bk, VCPU, me, i).and_then(move_name_of));
        let (mine, theirs) = (&view.p1[me], &view.p0[front]);
        let front_status = mon_status_class(ctx.sim, seat, bk, VOPP, front);
        let facts = Facts {
            hp: frac(mine.hp, mine.max_hp),
            stamina: mine.stamina(),
            boosted: mine.stat_sat_score() > BOOSTED,
            setup_lane: lane_has(&lanes, &|r| r == Role::Setup),
            fields: field.count.saturating_sub(base_fields),
            front_status,
            front_skips: skips_turn(front_status, theirs),
            own_hp_abs: mine.hp,
            front_hp_abs: theirs.hp,
            field,
        };
        let (arch, used) = (self.arch, self.used);
        // Per lane: None = empty, else whether the move deals damage.
        let kinds: [Option<bool>; 4] = std::array::from_fn(|i| {
            move_slot(ctx.sim, seat, bk, VCPU, me, i)
                .map(|w| matches!(decode_meta(ctx.sim, seat, bk, VCPU, me, w).moveClass, MoveClass::Physical | MoveClass::Special))
        });
        if !can_apply(arch, &kinds, &lanes, &facts, used) {
            let mv = crate::persona::plain(&mut self.inner, ctx).single();
            if mv.move_index < 4 {
                self.used |= 1 << mv.move_index;
            }
            return Action::Single(mv);
        }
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

/// A role ordering over the doubles sparse search (`doubles-sparse-shipped`, the doubles Hell): the
/// same per-row rules, read per slot. Each live slot gets its own facts (its mon, and in front the
/// opposing active in its lane, else the other one) and its own stint; a joint is forbidden when a
/// slot's move is, and joints are ordered by their slots' preferences, best slot first. A slot whose
/// tools are absent (or that is empty) prefers nothing, so the band keeps the search's pick there.
///
/// Cost: the root is exactly the shipped search's work (no guidance band), so a turn the rule
/// leaves alone costs what the shipped search does; rows the guidance pass abandoned come back as
/// upper bounds, which the band gates safely and completes on demand (at most 2 + 3 deepens).
pub struct DoublesArchBot {
    arch: Arch,
    /// The search's one-shot setup bitmap.
    bitmap: u32,
    /// Per own lane: the stint's mon and the lanes it used.
    stint: [(u32, u8); 2],
    base_fields: Option<usize>,
    stall: crate::persona::StallGuard,
    /// The persona's lead rule (`duo_lead.rs`), if it leads its own way.
    lead: Option<crate::duo_lead::LeadRule>,
}

impl DoublesArchBot {
    pub fn new(arch: Arch) -> Self {
        use crate::duo_lead::LeadRule;
        let lead = match arch {
            Arch::Brawler => Some(LeadRule::Hitters),
            Arch::Hexer => Some(LeadRule::Spread),
            Arch::Fortress => Some(LeadRule::Tanks),
            Arch::Countdown => Some(LeadRule::Timers),
            Arch::FieldLord => Some(LeadRule::Field),
            Arch::Sweeper | Arch::BrawlerOrder => None,
        };
        DoublesArchBot { arch, bitmap: 0, stint: [(u32::MAX, 0); 2], base_fields: None, stall: Default::default(), lead }
    }
}

impl Bot for DoublesArchBot {
    fn decide(&mut self, ctx: &mut DecisionCtx<'_>) -> Action {
        use crate::doubles::{active_slots, side_ko_bitmap, side_slots, sparse_styled, EMPTY_LANE};
        let (sim, seat) = (&mut *ctx.sim, ctx.seat);
        let (bk, side) = (sim.battle_key, seat.cpu);
        if let (Some(rule), 0) = (self.lead, turn_id(sim, bk)) {
            if let Some(j) = crate::duo_lead::styled_lead(sim, bk, side, rule) {
                self.bitmap = 0;
                return Action::Slots([j.0, j.1]);
            }
        }
        let field = read_field(sim, seat, bk);
        let base_fields = *self.base_fields.get_or_insert(field.count);
        let slots = active_slots(sim, bk);
        let (mine, theirs) = (side_slots(side), side_slots(1 - side));
        for s in 0..2 {
            if slots[mine[s]] != self.stint[s].0 {
                self.stint[s] = (slots[mine[s]], 0);
            }
        }
        let arch = self.arch;
        let (delta, cat) = self.arch.band();
        let ko = [side_ko_bitmap(sim, bk, 0), side_ko_bitmap(sim, bk, 1)];
        let teams = [0u8, 1].map(|p| crate::view::read_team(sim, bk, chomp_rt::U256::from(p), ko[p as usize], 0));
        let live = |abs: usize| slots[abs] != EMPTY_LANE && ko[abs >> 1] & (1 << slots[abs]) == 0;
        let obs = crate::view::Seat { cpu: 1 }; // virtual index == physical side
        // Per own slot: its mon, the opposing mon in front, and the facts the rules read.
        let mut per: [Option<(usize, usize, Facts)>; 2] = [None, None];
        for s in 0..2 {
            let Some(front) = [theirs[s], theirs[1 - s]].into_iter().find(|&a| live(a)).map(|a| slots[a] as usize) else { continue };
            if !live(mine[s]) {
                continue;
            }
            let me = slots[mine[s]] as usize;
            let m = &teams[side as usize][me];
            let lanes: Lanes = std::array::from_fn(|i| move_slot(sim, obs, bk, side, me, i).and_then(move_name_of));
            let front_status = mon_status_class(sim, obs, bk, 1 - side, front);
            let f = &teams[1 - side as usize][front];
            per[s] = Some((me, front, Facts {
                hp: frac(m.hp, m.max_hp),
                stamina: m.stamina(),
                boosted: m.stat_sat_score() > BOOSTED,
                setup_lane: lane_has(&lanes, &|r| r == Role::Setup),
                fields: field.count.saturating_sub(base_fields),
                front_status,
                front_skips: skips_turn(front_status, f),
                own_hp_abs: m.hp,
                front_hp_abs: f.hp,
                field: field.clone(),
            }));
        }
        let used = [self.stint[0].1, self.stint[1].1];
        let bitmap = self.bitmap;
        let rule = |sim: &mut Sim, jv: &mut crate::doubles::JointValues| -> usize {
            // Per slot: (forbid, preference) of every move it may play, offered by the search or not.
            let mut slot_rule: [Vec<(Mv, (bool, Pref))>; 2] = [Vec::new(), Vec::new()];
            for s in 0..2 {
                let Some((me, _, facts)) = &per[s] else { continue };
                let mut moves = crate::doubles::slot_options(sim, bk, side, mine[s], bitmap);
                moves.extend(jv.rows.iter().map(|r| if s == 0 { r.0 } else { r.1 }));
                moves.sort_by_key(|m| (m.move_index, m.extra_data));
                moves.dedup();
                let rows: Vec<Row> = moves.iter().map(|&m| Row::of(crate::persona::slot_row_base(sim, bk, side, *me, m, &slots, &teams))).collect();
                if tooled(arch, &rows, facts) {
                    slot_rule[s] = moves.into_iter().zip(rows.iter().map(|r| order(arch, r, facts, used[s]))).collect();
                }
            }
            if slot_rule.iter().all(Vec::is_empty) {
                return jv.hell;
            }
            crate::persona::extend_rows(sim, jv, &slot_rule, delta.max(cat));
            let neutral = (false, (1, Reverse(0)));
            let of = |s: usize, m: Mv| slot_rule[s].iter().find(|(x, _)| *x == m).map_or(neutral, |(_, r)| *r);
            let (forbid, pref): (Vec<bool>, Vec<[Pref; 2]>) = jv
                .rows
                .iter()
                .map(|r| {
                    let ((f0, p0), (f1, p1)) = (of(0, r.0), of(1, r.1));
                    (f0 || f1, if p0 <= p1 { [p0, p1] } else { [p1, p0] })
                })
                .unzip();
            crate::persona::band_pick(sim, jv, &forbid, &pref, delta, cat)
        };
        let vetoed = self.stall.vetoes(sim);
        let mut guarded = |sim: &mut Sim, jv: &mut crate::doubles::JointValues| {
            let i = rule(sim, jv);
            crate::persona::avoid(sim, jv, i, &vetoed)
        };
        let (a, b) = sparse_styled(sim, bk, side, &mut self.bitmap, &mut guarded);
        self.stall.record((a, b));
        for (s, m) in [(0, a), (1, b)] {
            if m.move_index < 4 {
                self.stint[s].1 |= 1 << m.move_index;
            }
        }
        Action::Slots([a, b])
    }
}
