//! Archetype CPUs (prototypes): preference orderings over the PEEKING shipped Hell search, read from
//! move ROLES (`plans::ROLES`) and a few board facts, through the tolerance band (`persona::band_pick`).
//! Nothing here names a mon: an archetype works on any team whose moves carry its roles, and plays
//! Hell (up to the band) wherever its rule does not apply.
//!
//! Hypotheses (see `notes/PERSONAS.md`, "Archetype round"):
//! * Hexer: statuses every opposing mon it meets before committing to damage, then cashes the
//!   status in (status-conditional moves; the free turn a sleeping / zapped target gives).
//! * Saboteur: debuffs the opposing active (stat-lowering moves, status) before attacking.
//! * Fortress: guards and heals when hurt, rests to bank stamina, chips with status.
//! * Countdown: casts delayed payoffs (timers, stored hits, lingering fields), then plays on.
//! * FieldLord: keeps battlefield effects up and plays to its own: switch-ins under Chain
//!   Expansion, the field's user under Storm / Overclock, rests under Hard Reset.
//! * Ace: picks a star mon, pulls it out when low and brings it back to close.
//! * Snowball: on the free switch-in after its own KO, invests (set-up, field, status) then swings.
//! * Martyr: a low-HP mon never retreats and spends itself (sacrifice moves, its biggest hit).

use std::cmp::Reverse;

use chomp_engine::Engine;
use chomp_rt::U256;

use crate::bot::{Action, Bot, DecisionCtx};
use crate::bots::SearchBot;
use crate::evaluator::{stat_sat_score, HELL_WEIGHTS};
use crate::persona::{add_decide_time, band_pick, bump, note_free_decision};
use crate::plans::{read_field, roles_of, Fld, Role};
use crate::search::{decide_styled, RootValues, MUNCH_SINGLES, MUNCH_SINGLES_DEPTH};
use crate::shared::{build_damage_calc_context, estimate_damage_meta};
use crate::sim::Sim;
use crate::view::{
    decode_meta, mon_current_hp, mon_current_stamina, mon_max_hp, mon_skip_turn, move_slot, turn_id, BattleView, Mv, Seat, NO_OP_INDEX,
    SWITCH_MOVE_INDEX, VCPU, VOPP,
};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Arch {
    Hexer,
    Saboteur,
    Fortress,
    Countdown,
    FieldLord,
    Ace,
    Snowball,
    Martyr,
}

pub const ARCHES: [(Arch, &str); 8] = [
    (Arch::Hexer, "hexer"),
    (Arch::Saboteur, "saboteur"),
    (Arch::Fortress, "fortress"),
    (Arch::Countdown, "countdown"),
    (Arch::FieldLord, "fieldlord"),
    (Arch::Ace, "ace"),
    (Arch::Snowball, "snowball"),
    (Arch::Martyr, "martyr"),
];

/// Band below the best allowed value and the catastrophe margin (eval units); `STYLE_DELTA` /
/// `STYLE_CAT` override for sweeps.
pub const ARCH_DELTA: f64 = 40.0;
pub const ARCH_CAT: f64 = 120.0;

/// What a root row is, for the orderings.
#[derive(Clone, Copy, Debug, Default)]
struct Row {
    attack: Option<i64>,
    priority_ko: bool,
    switch_to: Option<usize>,
    rest: bool,
    lane: Option<u8>,
    status_chance: u32,
    debuff: bool,
    guard: bool,
    delayed: bool,
    global: bool,
    sacrifice: bool,
    setup: bool,
    pivot: bool,
    /// Pays off on a statused target (`Some(class)` = that class only), and costs the user its
    /// own HP share (Grave Affliction).
    cash_in: Option<Option<u8>>,
    mutual: bool,
    /// Profits from this field.
    use_field: Option<Fld>,
}

/// Board facts the orderings read (CPU perspective, at the decision).
struct Facts {
    me: usize,
    hp: f64,
    stamina: i64,
    front_statused: bool,
    front_debuffed: bool,
    front_hp: f64,
    opp_hp_avg: f64,
    /// Battlefield effects up beyond the battle's defaults.
    fields: usize,
    /// Status class of the mon in front, whether it skips its next action (asleep, zapped), and
    /// the own active's and its current HP (absolute, for mutual cash-ins).
    front_status: u8,
    front_skips: bool,
    own_hp_abs: i64,
    front_hp_abs: i64,
    /// The CPU's own fields: Chain Expansion, Storm, Overclock, Hard Reset.
    own_chain: bool,
    own_storm: bool,
    own_overclock: bool,
    own_hard_reset: bool,
}

#[derive(Clone)]
pub struct ArchBot {
    name: &'static str,
    arch: Arch,
    delta: f64,
    cat: f64,
    inner: SearchBot,
    stint_mon: usize,
    /// Lanes used this stint, free decisions this stint, whether it began on a forced replacement.
    used: u8,
    stint_n: u32,
    free_entry: bool,
    pending_free_entry: bool,
    base_fields: Option<usize>,
    ace: Option<usize>,
    /// Cash-in rules on (`ARCH_CASH=0` turns them off, for A/B).
    cash: bool,
}

impl ArchBot {
    pub fn new(name: &'static str, arch: Arch) -> Self {
        let read = |k: &str, d: f64| std::env::var(k).ok().and_then(|v| v.parse().ok()).unwrap_or(d);
        ArchBot {
            name,
            arch,
            delta: read("STYLE_DELTA", ARCH_DELTA),
            cat: read("STYLE_CAT", ARCH_CAT),
            inner: SearchBot::new(HELL_WEIGHTS, MUNCH_SINGLES_DEPTH, true, false, MUNCH_SINGLES),
            stint_mon: usize::MAX,
            used: 0,
            stint_n: 0,
            free_entry: false,
            pending_free_entry: false,
            base_fields: None,
            ace: None,
            cash: std::env::var("ARCH_CASH").map_or(true, |v| v != "0"),
        }
    }
}

fn front_of(view: &BattleView, peek: Option<Mv>) -> usize {
    match peek {
        Some(m) if m.move_index == SWITCH_MOVE_INDEX && (m.extra_data as usize) < view.p0.len() => m.extra_data as usize,
        _ => view.opp_active,
    }
}

fn frac(hp: i64, max: i64) -> f64 {
    hp.max(0) as f64 / max.max(1) as f64
}

fn fields_up(sim: &mut Sim, bk: chomp_rt::B256) -> usize {
    Engine::getEffects(&mut sim.world, bk, U256::from(2u64), U256::from(2u64)).0.len()
}

fn rows_of(sim: &mut Sim, seat: Seat, view: &BattleView, front: usize, rows: &[Mv]) -> Vec<Row> {
    let bk = view.bk;
    let me = view.cpu_active;
    let def_hp = mon_current_hp(sim, seat, bk, VOPP, front);
    let mut dctx = None;
    rows.iter()
        .map(|m| {
            let mut r = Row::default();
            match m.move_index {
                SWITCH_MOVE_INDEX => r.switch_to = Some(m.extra_data as usize),
                NO_OP_INDEX => r.rest = true,
                i if i < 4 => {
                    r.lane = Some(i);
                    let Some(slot) = move_slot(sim, seat, bk, VCPU, me, i as usize) else { return r };
                    let meta = decode_meta(sim, seat, bk, VCPU, me, slot);
                    use chomp_engine::Enums::MoveClass;
                    if matches!(meta.moveClass, MoveClass::Physical | MoveClass::Special) {
                        let ctx = dctx.get_or_insert_with(|| build_damage_calc_context(sim, seat, bk, VCPU, me, VOPP, front));
                        let dmg = estimate_damage_meta(ctx, &meta);
                        r.attack = Some(dmg);
                        r.priority_ko = meta.priority > 3 && dmg >= def_hp;
                    }
                    if let Some(n) = crate::roster::move_name_of(slot) {
                        let roles: Vec<Role> = roles_of(n).collect();
                        r.status_chance = roles.iter().filter_map(|x| if let Role::Status(_, c) = x { Some(*c as u32) } else { None }).sum();
                        r.debuff = roles.contains(&Role::Debuff);
                        r.guard = roles.contains(&Role::Guard);
                        r.delayed = roles.contains(&Role::Delayed);
                        r.global = roles.contains(&Role::Global);
                        r.sacrifice = roles.contains(&Role::Sacrifice);
                        r.setup = roles.contains(&Role::Setup);
                        r.pivot = roles.iter().any(|x| matches!(x, Role::SelfPivot | Role::ForceSwitch));
                        r.cash_in = roles.iter().find_map(|x| if let Role::CashIn(c) = x { Some(*c) } else { None });
                        r.mutual = roles.contains(&Role::Mutual);
                        r.use_field = roles.iter().find_map(|x| if let Role::UseField(f) = x { Some(*f) } else { None });
                    }
                }
                _ => {}
            }
            r
        })
        .collect()
}

/// The ace: the own mon with the best mean (estimated best-hit damage / HP) into the living
/// opposing team.
fn pick_ace(sim: &mut Sim, seat: Seat, view: &BattleView) -> Option<usize> {
    let bk = view.bk;
    let mut best: Option<(usize, f64)> = None;
    for m in (0..view.p1.len()).filter(|&m| !view.p1[m].ko) {
        let mut tot = 0.0;
        let mut n = 0.0;
        for o in (0..view.p0.len()).filter(|&o| !view.p0[o].ko) {
            let ohp = view.p0[o].hp.max(1) as f64;
            let mut ctx = build_damage_calc_context(sim, seat, bk, VCPU, m, VOPP, o);
            let mut hit = 0i64;
            for i in 0..4 {
                if let Some(w) = move_slot(sim, seat, bk, VCPU, m, i) {
                    let meta = decode_meta(sim, seat, bk, VCPU, m, w);
                    use chomp_engine::Enums::MoveClass;
                    if matches!(meta.moveClass, MoveClass::Physical | MoveClass::Special) {
                        hit = hit.max(estimate_damage_meta(&mut ctx, &meta));
                    }
                }
            }
            tot += (hit as f64 / ohp).min(1.0);
            n += 1.0;
        }
        let v = tot / f64::max(n, 1.0);
        if best.is_none_or(|(_, bv)| v > bv) {
            best = Some((m, v));
        }
    }
    best.map(|(m, _)| m)
}

type Pref = (u8, Reverse<i64>);

/// The Hexer's cash-ins on a statused target: a status-conditional move (a mutual one only while it
/// trades up); the free turn a sleeping / zapped target hands over, spent on any investment (set-up,
/// field, debuff, or a heal when hurt); and, against damage-over-time statuses (burn, frostbite,
/// panic), stalling for the ticks: guarding when hurt, resting when out of stamina.
fn hexer_cash(r: &Row, f: &Facts, used: u8) -> bool {
    let fresh = r.lane.is_some_and(|l| used & (1 << l) == 0);
    let pays = r.cash_in.is_some_and(|c| c.is_none_or(|k| k == f.front_status)) && (!r.mutual || f.front_hp_abs > f.own_hp_abs);
    let free = f.front_skips && fresh && (r.setup || r.global || r.debuff || (r.guard && f.hp < 0.7));
    let ticking = matches!(f.front_status, 1 | 2 | 4) && ((r.guard && fresh && f.hp < 0.7) || (r.rest && f.stamina <= 1));
    pays || free || ticking
}

/// Whether a row is one of the archetype's cash-ins (telemetry: offered / taken vs Hell's pick).
fn is_cash(arch: Arch, r: &Row, f: &Facts, used: u8) -> bool {
    let fresh = r.lane.is_some_and(|l| used & (1 << l) == 0);
    match arch {
        Arch::Hexer => f.front_statused && hexer_cash(r, f, used),
        Arch::FieldLord => {
            (f.own_chain && (r.pivot || r.switch_to.is_some()))
                || (f.own_storm && r.use_field == Some(Fld::Storm))
                || (f.own_overclock && r.use_field == Some(Fld::Overclock))
                || (f.own_hard_reset && r.rest && (f.hp < 0.8 || f.stamina <= 2))
        }
        _ => false,
    }
}

/// (forbid, preference) for one row. Rank 0 is most preferred; ties go to guidance value, so
/// outside an archetype's own rule every row ties and the band keeps Hell's pick (an archetype must
/// not borrow another's ordering, e.g. ranking attacks by damage is the Brawler's).
fn order(arch: Arch, r: &Row, f: &Facts, used: u8, stint: (u32, bool), ace: Option<usize>, view: &BattleView) -> (bool, Pref) {
    let fresh = |r: &Row| r.lane.is_some_and(|l| used & (1 << l) == 0);
    let rank = |k: u8| (false, (k, Reverse(0)));
    match arch {
        Arch::Hexer if !f.front_statused && r.status_chance > 0 => (false, (0, Reverse(r.status_chance as i64))),
        // Cash the status in: a status-conditional move (a mutual one only while it trades up), or
        // the free turn a sleeping / zapped target hands over, spent on a set-up or a field.
        Arch::Hexer if f.front_statused => if hexer_cash(r, f, used) { rank(0) } else { rank(1) },
        Arch::Saboteur if !f.front_debuffed && r.debuff && fresh(r) => (false, (0, Reverse(1000))),
        Arch::Saboteur if !f.front_debuffed && r.status_chance > 0 => (false, (0, Reverse(r.status_chance as i64))),
        Arch::Fortress if r.guard && fresh(r) && f.hp < 0.7 => rank(0),
        Arch::Fortress if r.rest && f.stamina <= 1 => rank(0),
        Arch::Fortress if r.status_chance > 0 && r.attack.is_none() && !f.front_statused => rank(1),
        Arch::Fortress => rank(2),
        Arch::Countdown if r.delayed && fresh(r) => rank(0),
        // Play to the own field first (switch-ins under Chain Expansion, the field's own user, a
        // rest under Hard Reset), then set another one.
        Arch::FieldLord if f.own_chain && (r.pivot || r.switch_to.is_some()) => rank(0),
        Arch::FieldLord if f.own_storm && r.use_field == Some(Fld::Storm) => rank(0),
        Arch::FieldLord if f.own_overclock && r.use_field == Some(Fld::Overclock) => rank(0),
        Arch::FieldLord if f.own_hard_reset && r.rest && (f.hp < 0.8 || f.stamina <= 2) => rank(0),
        Arch::FieldLord if r.global && f.fields < 2 && fresh(r) => rank(1),
        Arch::FieldLord => rank(2),
        Arch::Ace => {
            let Some(a) = ace.filter(|&a| !view.p1[a].ko) else { return rank(1) };
            let ace_hp = frac(view.p1[a].hp, view.p1[a].max_hp);
            if f.me == a && f.hp < 0.4 {
                return match r.switch_to {
                    Some(t) if t != a => (false, (0, Reverse((frac(view.p1[t].hp, view.p1[t].max_hp) * 1000.0) as i64))),
                    _ => rank(1),
                };
            }
            if f.me != a && ace_hp >= 0.4 && (f.opp_hp_avg <= 0.5 || f.front_hp <= 0.35) && r.switch_to == Some(a) {
                return rank(0);
            }
            rank(1)
        }
        Arch::Snowball if stint.1 && stint.0 <= 2 && (r.setup || r.global || (r.status_chance > 0 && r.attack.is_none())) && fresh(r) => rank(0),
        // A spent mon: no retreat, sacrifice moves first, then its biggest hit (its own rule).
        Arch::Martyr if f.hp <= 0.35 => match r {
            r if r.switch_to.is_some() => (true, (3, Reverse(0))),
            r if r.sacrifice => rank(0),
            r if r.attack.is_some() => (false, (1, Reverse(r.attack.unwrap_or(0)))),
            _ => rank(2),
        },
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
        let turn = turn_id(ctx.sim, view.bk);
        if self.base_fields.is_none() {
            self.base_fields = Some(fields_up(ctx.sim, view.bk));
        }
        if view.switch_flag != 2 || turn == 0 {
            // A forced replacement after an own KO: the next stint is a free entry.
            self.pending_free_entry = view.switch_flag != 2 && turn > 0;
            return self.inner.decide(ctx);
        }
        if view.cpu_active != self.stint_mon {
            self.stint_mon = view.cpu_active;
            self.used = 0;
            self.stint_n = 0;
            self.free_entry = std::mem::take(&mut self.pending_free_entry);
        }
        self.stint_n += 1;
        let t = std::time::Instant::now();
        let seat = ctx.seat;
        if self.arch == Arch::Ace && self.ace.is_none() {
            self.ace = pick_ace(ctx.sim, seat, view);
        }
        let front = front_of(view, ctx.peek);
        let bk = view.bk;
        let me = view.cpu_active;
        let st = u64::try_from(Engine::getMonStatusClass(&mut ctx.sim.world, bk, seat.phys(VOPP), U256::from(front as u64))).unwrap_or(0);
        let alive: Vec<_> = view.p0.iter().filter(|m| !m.ko).collect();
        let facts = Facts {
            me,
            hp: frac(view.p1[me].hp, view.p1[me].max_hp),
            stamina: mon_current_stamina(ctx.sim, seat, bk, VCPU, me),
            front_statused: (1..=5).contains(&st),
            front_debuffed: stat_sat_score(ctx.sim, seat, bk, VOPP, front) < -0.05,
            front_hp: frac(mon_current_hp(ctx.sim, seat, bk, VOPP, front), mon_max_hp(ctx.sim, seat, bk, VOPP, front)),
            opp_hp_avg: alive.iter().map(|m| frac(m.hp, m.max_hp)).sum::<f64>() / alive.len().max(1) as f64,
            fields: fields_up(ctx.sim, bk).saturating_sub(self.base_fields.unwrap_or(0)),
            front_status: st as u8,
            front_skips: st == 3 || st == 5 || mon_skip_turn(ctx.sim, seat, bk, VOPP, front),
            own_hp_abs: mon_current_hp(ctx.sim, seat, bk, VCPU, me),
            front_hp_abs: mon_current_hp(ctx.sim, seat, bk, VOPP, front),
            own_chain: false,
            own_storm: false,
            own_overclock: false,
            own_hard_reset: false,
        };
        let mut facts = facts;
        if self.arch == Arch::FieldLord {
            let fs = read_field(ctx.sim, seat, bk);
            facts.own_chain = fs.chain.is_some_and(|c| c.0 == 1 && c.1 > 0);
            facts.own_storm = fs.storm.is_some_and(|x| x.0 == 1 && x.1 > 0);
            facts.own_overclock = fs.overclock[1] > 0;
            // Hard Reset keeps its caster's physical index in bit 0 of its data.
            let hr = crate::roster::addr_of("HardReset");
            let me_phys = seat.phys(VCPU).wrapping_to::<u64>();
            facts.own_hard_reset = Engine::getEffects(&mut ctx.sim.world, bk, U256::from(2u64), U256::from(2u64))
                .0
                .iter()
                .any(|e| e.effect == hr && (chomp_rt::b256_to_u256(e.data).wrapping_to::<u64>() & 1) == me_phys);
        }
        let (pm, peek, opts) = self.inner.prepare(ctx);
        let (arch, delta, cat, used, stint, ace) = (self.arch, self.delta, self.cat, self.used, (self.stint_n, self.free_entry), self.ace);
        let cash_on = self.cash;
        let mut policy = |sim: &mut Sim, rv: &mut RootValues| -> usize {
            let rows = rows_of(sim, seat, view, front, &rv.rows);
            let (forbid, pref): (Vec<bool>, Vec<Pref>) = rows
                .iter()
                .map(|r| {
                    // With cash-ins off, a cash-in row ranks like a row no rule touches.
                    if !cash_on && is_cash(arch, r, &facts, used) {
                        order(arch, &Row::default(), &facts, used, stint, ace, view)
                    } else {
                        order(arch, r, &facts, used, stint, ace, view)
                    }
                })
                .unzip();
            let p = band_pick(sim, rv, &forbid, &[], &pref, delta, cat);
            note_free_decision(p.row != rv.hell);
            let cash: Vec<bool> = rows.iter().map(|r| is_cash(arch, r, &facts, used)).collect();
            let (hell, row) = (rv.hell, p.row);
            bump(|s| {
                s.decisions += 1;
                s.deviations += (row != hell) as u64;
                s.cash_hell += cash[hell] as u64;
                s.cash_avail += cash.iter().enumerate().any(|(i, &c)| c && i != hell) as u64;
                s.cash_taken += (cash[row] && row != hell) as u64;
            });
            p.row
        };
        let mv = decide_styled(ctx.sim, seat, view, pm, &self.inner.weights, MUNCH_SINGLES_DEPTH, peek, ctx.rng, &opts, delta, &mut policy); // guidance band: see persona.rs
        self.inner.record(mv);
        if mv.move_index < 4 {
            self.used |= 1 << mv.move_index;
        }
        add_decide_time(t.elapsed());
        Action::Single(mv)
    }
}
