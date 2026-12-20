//! Persona lead pairs in doubles: a style's preferred pair among the shipped lead search's near-best.
//!
//! The shipped search leads with the maximin pair over both sides' lead pairs at depth 0
//! (`doubles::lead_values`). A persona with a lead rule ranks every own pair by what its two mons
//! carry (move roles, bulk, threat against the opposing team), then plays the most preferred pair
//! whose maximin value is within [`LEAD_BAND`] of the best (ties by value, then the search's order). A
//! rule's preference is a rank (does the pair carry the rule's pieces) and a tie-break within the
//! rank (threat); on a team where every pair has the same rank, the rule's pieces are missing and it
//! leaves the shipped lead.
//!
//! The lead search is nearly blind (most of a team's pairs sit within a few eval points of the best),
//! so a narrow band still lets the rule choose: at 3, 38-72% of leads differ from the shipped one.

use std::cmp::Reverse;

use chomp_rt::{B256, U256};

use crate::doubles::Joint;
use crate::persona::Pref;
use crate::plans::{roles_of, Role};
use crate::sim::Sim;
use crate::view::{move_slot, read_team, OBS};

/// The band (eval units) below the best lead value inside which a persona's rule picks its pair.
pub(crate) const LEAD_BAND: f64 = 3.0;

/// What a lead rule reads about one own mon.
#[derive(Clone, Debug, Default)]
pub(crate) struct MonRead {
    names: Vec<&'static str>,
    /// The best share of an opposing mon's HP it takes in one hit.
    threat: f64,
}

impl MonRead {
    fn has(&self, pred: impl Fn(Role) -> bool) -> bool {
        self.names.iter().any(|n| roles_of(n).any(&pred))
    }
    fn status(&self) -> bool {
        self.has(|r| matches!(r, Role::Status(_, c) if c >= 50))
    }
    fn guard(&self) -> bool {
        self.has(|r| r == Role::Guard)
    }
    fn delayed(&self) -> bool {
        self.has(|r| r == Role::Delayed)
    }
}

/// Every own mon's read, against the opposing team.
fn read_mons(sim: &mut Sim, bk: B256, side: u8) -> Vec<MonRead> {
    let theirs = read_team(sim, bk, U256::from(1 - side), 0, 0);
    let (n, m) = (sim.team_size_phys(U256::from(side)), sim.team_size_phys(U256::from(1 - side)));
    (0..n)
        .map(|i| {
            let mut r = MonRead::default();
            for lane in 0..4 {
                let Some(w) = move_slot(sim, OBS, bk, side, i, lane) else { continue };
                if let Some(name) = crate::roster::move_name_of(w) {
                    r.names.push(name);
                }
            }
            for (j, t) in theirs.iter().enumerate().take(m) {
                r.threat = r.threat.max(crate::shared::best_damage(sim, OBS, bk, side, i, j) as f64 / t.max_hp.max(1) as f64);
            }
            r
        })
        .collect()
}

/// A lead rule: a pair's preference (lower is more preferred) from its two mons' reads and the
/// whole team's (for "who is held back").
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum LeadRule {
    /// Status spreaders (Hexer).
    Spread,
    /// Attrition pieces (status, guard) up front, the ace held back (Late Bloomer).
    Bloom,
    /// Delayed payoffs up front (Countdown).
    Timers,
}

fn milli(x: f64) -> i64 {
    (1000.0 * x) as i64
}

impl LeadRule {
    fn pref(self, mons: &[MonRead], a: usize, b: usize) -> Pref {
        let (x, y) = (&mons[a], &mons[b]);
        let both = |f: &dyn Fn(&MonRead) -> bool| f(x) as u8 + f(y) as u8;
        let ace = (0..mons.len()).max_by(|&i, &j| mons[i].threat.total_cmp(&mons[j].threat));
        let holds_ace = ace.is_some_and(|k| k != a && k != b);
        let threat = milli(x.threat + y.threat);
        match self {
            LeadRule::Spread => (2 - both(&|m| m.status()), Reverse(threat)),
            LeadRule::Bloom => {
                let attrition = both(&|m| m.status() || m.guard());
                (if holds_ace { 2 - attrition } else { 3 }, Reverse(threat))
            }
            LeadRule::Timers => (2 - both(&|m| m.delayed()), Reverse(threat)),
        }
    }
}

/// `rule`'s lead pair for `side` within [`LEAD_BAND`] of the shipped lead search's best maximin
/// value, or None to play the shipped lead (the rule's pieces are missing on this team).
pub(crate) fn styled_lead(sim: &mut Sim, bk: B256, side: u8, rule: LeadRule) -> Option<Joint> {
    let band = LEAD_BAND;
    let mons = read_mons(sim, bk, side);
    let mon_of = |m: &crate::view::Mv| m.extra_data as usize;
    let pairs = crate::doubles::lead_values(sim, bk, side, band);
    let prefs: Vec<Pref> = pairs.iter().map(|(j, _)| rule.pref(&mons, mon_of(&j.0), mon_of(&j.1))).collect();
    if prefs.iter().all(|p| p.0 == prefs[0].0) {
        return None;
    }
    let best = pairs.iter().map(|(_, v)| *v).fold(f64::NEG_INFINITY, f64::max);
    (0..pairs.len())
        .filter(|&i| pairs[i].1 >= best - band)
        .min_by(|&i, &k| prefs[i].cmp(&prefs[k]).then(pairs[k].1.total_cmp(&pairs[i].1)).then(i.cmp(&k)))
        .map(|i| pairs[i].0)
}
