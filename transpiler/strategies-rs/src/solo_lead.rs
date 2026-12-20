//! Persona leads (singles): a persona's turn-0 pick, through the same tolerance band as its free
//! decisions (`persona.rs`), over the shipped search's lead rows. A lead rule scores the own mons it
//! would like in front (higher first; `None` = no preference); the band plays the most preferred
//! lead within [`LEAD_DELTA`] of the search's lead value, or the search's own lead. A team without
//! the rule's pieces leads as the search does.

use std::cmp::Reverse;

use crate::bots::SearchBot;
use crate::bot::DecisionCtx;
use crate::persona::{band_decide, Pref};
use crate::plans::{roles_of, Chg, Lanes, Role};
use crate::roster::move_name_of;
use crate::search::RootValues;
use crate::sim::Sim;
use crate::view::{front_of, move_slot, BattleView, Mv, Seat, SWITCH_MOVE_INDEX, VCPU};

/// A persona's lead rule.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Lead {
    /// The best offensive matchup against the revealed opposing lead.
    Brawler,
    /// A delayed-damage mon.
    Countdown,
    /// Any plan's opening piece: a boost, a primer, a trap, a field setter, a charge.
    Ramp,
}

/// Lead band (eval units): the orderings' band (100 led differently more often for more cost).
const LEAD_DELTA: f64 = 40.0;
const LEAD_CAT: f64 = 120.0;

/// Each own mon's lead score under `lead` (None = no preference).
pub(crate) fn lead_scores(lead: Lead, sim: &mut Sim, seat: Seat, view: &BattleView, peek: Option<Mv>) -> Vec<Option<i64>> {
    let n = view.p1.len();
    let lanes: Vec<Lanes> = (0..n).map(|m| std::array::from_fn(|i| move_slot(sim, seat, view.bk, VCPU, m, i).and_then(move_name_of))).collect();
    let count = |m: usize, pred: &dyn Fn(Role) -> bool| lanes[m].iter().flatten().filter(|name| roles_of(name).any(pred)).count() as i64;
    let some = |v: i64| (v > 0).then_some(v);
    match lead {
        Lead::Brawler => {
            let front = front_of(view, peek);
            let hp = view.p0[front].hp.max(1);
            (0..n).map(|m| Some(1000 * crate::shared::best_damage(sim, seat, view.bk, VCPU, m, front).min(hp) / hp)).collect()
        }
        Lead::Countdown => (0..n).map(|m| some(count(m, &|r| r == Role::Delayed))).collect(),
        Lead::Ramp => (0..n)
            .map(|m| {
                some(lanes[m].iter().flatten().filter(|name| crate::plans::boost_setup(name) || crate::plans::is_primer(name, None)).count() as i64
                    + count(m, &|r| matches!(r, Role::Trap | Role::SetField(_) | Role::Charge(Chg::Chrono))))
            })
            .collect(),
    }
}

/// The lead pick under `lead`: the shipped search's lead rows through the band, ordered by the
/// rule's scores. Where every lead row would rank alike, the plain search leads (the band would
/// return its pick).
pub(crate) fn lead_decide(inner: &mut SearchBot, ctx: &mut DecisionCtx<'_>, lead: Lead) -> Mv {
    let view = ctx.singles_view();
    let scores = lead_scores(lead, ctx.sim, ctx.seat, view, ctx.peek);
    let pref_of = |m: &Mv| -> Pref {
        match (m.move_index == SWITCH_MOVE_INDEX).then(|| scores.get(m.extra_data as usize).copied().flatten()).flatten() {
            Some(s) => (0, Reverse(s)),
            None => (1, Reverse(0)),
        }
    };
    let alive: Vec<Pref> = (0..view.p1.len()).filter(|&m| !view.p1[m].ko).map(|m| pref_of(&Mv { move_index: SWITCH_MOVE_INDEX, extra_data: m as u16 })).collect();
    if alive.iter().all(|p| *p == alive[0]) {
        return crate::persona::plain(inner, ctx).single();
    }
    let mut rule = |_: &mut Sim, rv: &RootValues| -> Option<(Vec<bool>, Vec<Pref>)> { Some((vec![false; rv.rows.len()], rv.rows.iter().map(pref_of).collect())) };
    band_decide(inner, ctx, LEAD_DELTA, LEAD_CAT, &mut rule)
}
