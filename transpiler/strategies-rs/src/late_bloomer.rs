//! The Late Bloomer: a doubles-native persona, a joint rule over the doubles sparse search's root
//! ([`crate::doubles::JointValues`]) through the same tolerance band as every persona
//! (`persona.rs`). Until its sixth turn it grinds (guard when hurt, status the unstatused, rest when
//! spent, attack last), then boosts and sweeps. The rule reads both own slots at once, and its
//! preferred joints the shipped candidate generator never offers come in through
//! [`extend_joints`]. Forced switches play the plain search, the lead is `duo_lead::LeadRule::Bloom`,
//! and a turn the rule finds nothing to prefer plays the search's pick.

use std::cmp::Reverse;
use std::collections::HashMap;

use chomp_rt::B256;

use crate::view::OBS;
use crate::bot::{Action, Bot, DecisionCtx};
use crate::doubles::{side_slots, slot_options, sparse_styled, Joint, JointValues, SideBoard};
use crate::persona::{band_pick, slot_row_base, Pref, RowBase};
use crate::plans::{roles_of, Role};
use crate::sim::Sim;
use crate::view::{turn_id, Mv, Side};

/// (delta, cat), as for the orderings.
const BAND: (f64, f64) = (40.0, 120.0);
/// Stat boosts a mon can stack (repeatable, or a level the mon keeps raising).
const STACK_MOVES: [&str; 5] = ["Triple Think", "Deadlift", "Get Slippery", "Loop", "Initialize"];
/// The first cash-out turn.
const LATE_TURN: u64 = 6;
const NEUTRAL: Pref = (9, Reverse(0));

/// A joint and the rule's (forbid, preference) for it.
type Rated = (Joint, (bool, Pref));

/// What the rule reads about one slot's submission.
#[derive(Clone, Copy, Debug, Default)]
struct Read {
    base: RowBase,
    /// The opposing absolute slot an attack aims at.
    target: Option<usize>,
    guard: bool,
    status_chance: u32,
    setup: bool,
    stack: bool,
}

/// The decision's board, own-side view.
struct Board {
    side: u8,
    slots: [u32; 4],
    teams: [Side; 2],
    /// Own slot -> its mon, when standing.
    mine: [Option<usize>; 2],
    /// Opposing absolute slot -> its mon, when standing.
    theirs: [Option<(usize, usize)>; 2],
    opp_status: [u8; 2],
    turn: u64,
}

impl Board {
    fn read(sim: &mut Sim, bk: B256, side: u8) -> Board {
        let sb = SideBoard::read(sim, bk);
        let slots = sb.slots;
        let mine = side_slots(side).map(|a| sb.live(a).then_some(slots[a] as usize));
        let theirs = side_slots(1 - side).map(|a| sb.live(a).then_some((a, slots[a] as usize)));
        let opp_status = theirs.map(|t| t.map_or(0, |(_, m)| crate::view::mon_status_class(sim, OBS, bk, 1 - side, m)));
        Board { side, slots, teams: sb.teams, mine, theirs, opp_status, turn: turn_id(sim, bk) }
    }

    /// The opposing slot index (0 / 1) holding absolute slot `abs`.
    fn opp_index(&self, abs: usize) -> Option<usize> {
        self.theirs.iter().position(|t| t.is_some_and(|(a, _)| a == abs))
    }

    fn opp_statused(&self, abs: usize) -> bool {
        self.opp_index(abs).is_some_and(|i| crate::view::is_statused(self.opp_status[i]))
    }
}

fn read_move(sim: &mut Sim, bk: B256, b: &Board, s: usize, m: Mv) -> Read {
    let Some(me) = b.mine[s] else { return Read::default() };
    let base = slot_row_base(sim, bk, b.side, me, m, &b.slots, &b.teams);
    let mut r = Read { base, ..Default::default() };
    if m.move_index < 4 {
        r.target = side_slots(1 - b.side).into_iter().find(|&a| (m.extra_data >> 12) & (1 << a) != 0 && b.opp_index(a).is_some());
        if let Some(n) = base.name {
            for x in roles_of(n) {
                match x {
                    Role::Guard => r.guard = true,
                    Role::Status(_, c) => r.status_chance += c as u32,
                    Role::Setup => r.setup = true,
                    _ => {}
                }
            }
            r.stack = STACK_MOVES.contains(&n);
        }
    }
    r
}

/// One slot's preference: lower is more preferred, [`NEUTRAL`] for an empty slot.
fn slot_pref(b: &Board, s: usize, r: &Read) -> Pref {
    let Some(me) = b.mine[s] else { return NEUTRAL };
    let mine = &b.teams[b.side as usize][me];
    let hurt = (mine.hp.max(0) as f64 / mine.max_hp.max(1) as f64) < 0.7;
    if b.turn < LATE_TURN {
        // Attrition: guard when hurt, status the unstatused, rest when spent; attack last.
        let fresh_target = r.target.is_some_and(|t| !b.opp_statused(t));
        if r.guard && hurt {
            (0, Reverse(0))
        } else if r.status_chance > 0 && fresh_target && r.base.attack.is_none() {
            (0, Reverse(r.status_chance as i64))
        } else if r.base.rest && mine.stamina() <= 1 {
            (0, Reverse(0))
        } else if r.base.attack.is_some() {
            (2, Reverse(0))
        } else {
            (1, Reverse(0))
        }
    } else {
        // Cash-out: a boost first while unboosted, then KOs and damage.
        match r.base {
            _ if (r.stack || r.setup) && mine.stat_sat_score() <= 0.05 => (0, Reverse(0)),
            RowBase { attack: Some(dmg), ko: true, .. } => (0, Reverse(dmg)),
            RowBase { attack: Some(dmg), .. } => (1, Reverse(dmg)),
            _ => (2, Reverse(0)),
        }
    }
}

/// The rule: a joint's preference is its better slot's (it forbids nothing).
fn rate(b: &Board, a: &Read, c: &Read) -> (bool, Pref) {
    let (x, y) = (slot_pref(b, 0, a), slot_pref(b, 1, c));
    (false, if x <= y { x } else { y })
}

/// The rule's own joints the search does not hold: the most preferred allowed joints over every
/// legal pair of slot submissions, at most `doubles::EXTRA_JOINTS`, added through
/// [`JointValues::add_row`] with guidance gated at the band's reach.
fn extend_joints(sim: &mut Sim, jv: &mut JointValues, rated: &[Rated], gate: f64) {
    let Some(best) = rated.iter().filter(|(_, (f, p))| !f && *p < NEUTRAL).map(|(_, (_, p))| p.0).min() else { return };
    let mut want: Vec<&Rated> = rated.iter().filter(|(j, (f, p))| !f && p.0 == best && !jv.rows.contains(j)).collect();
    want.sort_by_key(|(_, (_, p))| *p);
    jv.add_best(sim, want.into_iter().map(|(j, _)| *j), crate::doubles::EXTRA_JOINTS, gate, usize::MAX);
}

/// The Late Bloomer over doubles-sparse-shipped.
#[derive(Default)]
pub struct LateBloomerBot {
    bitmap: u32,
    stall: crate::persona::StallGuard,
}

impl Bot for LateBloomerBot {
    fn decide(&mut self, ctx: &mut DecisionCtx<'_>) -> Action {
        let (sim, seat) = (&mut *ctx.sim, ctx.seat);
        let (bk, side) = (sim.battle_key, seat.cpu);
        if turn_id(sim, bk) == 0 {
            if let Some(j) = crate::duo_lead::styled_lead(sim, bk, side, crate::duo_lead::LeadRule::Bloom) {
                self.bitmap = 0;
                return Action::Slots([j.0, j.1]);
            }
        }
        let (delta, cat) = BAND;
        let bitmap = self.bitmap;
        let rule = |sim: &mut Sim, jv: &mut JointValues| -> usize {
            let b = Board::read(sim, bk, side);
            let opts = [0, 1].map(|s| slot_options(sim, bk, side, side_slots(side)[s], bitmap));
            let mut reads: [HashMap<Mv, Read>; 2] = [HashMap::new(), HashMap::new()];
            let mut read = |sim: &mut Sim, s: usize, m: Mv| *reads[s].entry(m).or_insert_with(|| read_move(sim, bk, &b, s, m));
            let mut rated: Vec<Rated> = Vec::new();
            for &x in &opts[0] {
                for &y in &opts[1] {
                    if crate::doubles::twin_switch(x, y) {
                        continue;
                    }
                    let (ra, rc) = (read(sim, 0, x), read(sim, 1, y));
                    rated.push(((x, y), rate(&b, &ra, &rc)));
                }
            }
            if rated.iter().all(|(_, (fb, p))| !fb && *p >= NEUTRAL) {
                return jv.hell;
            }
            extend_joints(sim, jv, &rated, delta.max(cat));
            let rows = jv.rows.clone();
            let (forbid, pref): (Vec<bool>, Vec<Pref>) = rows
                .iter()
                .map(|j| match rated.iter().find(|(r, _)| r == j) {
                    Some((_, r)) => *r,
                    None => {
                        let (ra, rc) = (read(sim, 0, j.0), read(sim, 1, j.1));
                        rate(&b, &ra, &rc)
                    }
                })
                .unzip();
            band_pick(sim, jv, &forbid, &pref, delta, cat)
        };
        let vetoed = self.stall.vetoes(sim);
        let mut guarded = |sim: &mut Sim, jv: &mut JointValues| {
            let i = rule(sim, jv);
            crate::persona::avoid(sim, jv, i, &vetoed)
        };
        let (a, c) = sparse_styled(sim, bk, side, &mut self.bitmap, &mut guarded);
        self.stall.record((a, c));
        Action::Slots([a, c])
    }
}
