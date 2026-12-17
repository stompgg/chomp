//! Persona lead pairs in doubles: a style's preferred pair among the shipped lead search's near-best.
//!
//! The shipped search leads with the maximin pair over both sides' lead pairs at depth 0
//! (`doubles::lead_values`). A persona with a lead rule ranks every own pair by what its two mons
//! carry (move roles, bulk, threat against the opposing team), then plays the most preferred pair
//! whose maximin value is within `band` of the best (ties by value, then the search's order). A
//! rule's preference is a rank (does the pair carry the rule's pieces) and a tie-break within the
//! rank (threat, bulk); on a team where every pair has the same rank, the rule's pieces are missing
//! and it leaves the shipped lead. The two pure orderings (Tanks, Hitters) have one rank and always
//! apply.

use std::cmp::Reverse;

use chomp_engine::Enums::MoveClass;
use chomp_rt::{B256, U256};

use crate::doubles::Joint;
use crate::plans::{roles_of, Role};
use crate::sim::Sim;
use crate::view::{decode_meta, move_slot, read_team, Seat};

/// What a lead rule reads about one own mon.
#[derive(Clone, Debug, Default)]
pub(crate) struct MonRead {
    names: Vec<&'static str>,
    /// Damaging moves, and the best share of an opposing mon's HP it takes in one hit (and on whom).
    attacks: usize,
    threat: f64,
    best_target: Option<usize>,
    /// Base HP x (Defense + Special Defense): how much it takes to bring down.
    bulk: f64,
}

impl MonRead {
    fn has(&self, pred: impl Fn(Role) -> bool) -> bool {
        self.names.iter().any(|n| roles_of(n).any(&pred))
    }
    fn named(&self, list: &[&str]) -> bool {
        self.names.iter().any(|n| list.contains(n))
    }
    fn status(&self) -> bool {
        self.has(|r| matches!(r, Role::Status(_, c) if c >= 50))
    }
    fn guard(&self) -> bool {
        self.has(|r| r == Role::Guard)
    }
    fn support(&self) -> bool {
        self.guard() || self.has(|r| r == Role::Debuff)
    }
    fn field(&self) -> bool {
        self.has(|r| matches!(r, Role::SetField(_) | Role::Global))
    }
    fn delayed(&self) -> bool {
        self.has(|r| r == Role::Delayed)
    }
    fn setup(&self) -> bool {
        self.has(|r| r == Role::Setup)
    }
    fn pivot(&self) -> bool {
        self.has(|r| matches!(r, Role::SelfPivot | Role::ForceSwitch))
    }
}

/// Every own mon's read, against the opposing team.
fn read_mons(sim: &mut Sim, bk: B256, side: u8) -> Vec<MonRead> {
    let obs = Seat { cpu: 1 };
    let mine = read_team(sim, bk, U256::from(side), 0, 0);
    let theirs = read_team(sim, bk, U256::from(1 - side), 0, 0);
    let (n, m) = (sim.team_size_phys(U256::from(side)), sim.team_size_phys(U256::from(1 - side)));
    (0..n)
        .map(|i| {
            let mut r = MonRead { bulk: mine[i].base[0] as f64 * (mine[i].base[4] + mine[i].base[6]) as f64, ..Default::default() };
            for lane in 0..4 {
                let Some(w) = move_slot(sim, obs, bk, side, i, lane) else { continue };
                if let Some(name) = crate::roster::move_name_of(w) {
                    r.names.push(name);
                }
                let meta = decode_meta(sim, obs, bk, side, i, w);
                if matches!(meta.moveClass, MoveClass::Physical | MoveClass::Special) {
                    r.attacks += 1;
                }
            }
            for (j, t) in theirs.iter().enumerate().take(m) {
                let share = crate::duo::best_damage(sim, bk, side, i, j) as f64 / t.max_hp.max(1) as f64;
                if share > r.threat {
                    (r.threat, r.best_target) = (share, Some(j));
                }
            }
            r
        })
        .collect()
}

/// A lead rule: a pair's preference (lower is more preferred) from its two mons' reads and the
/// whole team's (for "who is held back").
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum LeadRule {
    /// Two attackers whose best targets differ (Splitter).
    Split,
    /// A support / guard mon beside a hitter (Bodyguard).
    Guarded,
    /// The stacking mon beside a shield (Stacker).
    Stack,
    /// Time Flip beside priority (Tempo).
    Tempo,
    /// Status spreaders (Hexer).
    Spread,
    /// A field setter (Field Lord).
    Field,
    /// The bulkiest pair (Fortress).
    Tanks,
    /// Attrition pieces (status, guard) up front, the ace held back (Late Bloomer).
    Bloom,
    /// Pivots up front (Rotation).
    Pivots,
    /// Delayed payoffs up front (Countdown).
    Timers,
    /// The curated setup mon up front (Sweeper).
    Setup,
    /// The two hardest hitters (Brawler).
    Hitters,
    /// The ace (the hardest hitter) held back, the rest by threat (the singles Anchor's idea).
    Anchor,
}

const STACK_MOVES: [&str; 5] = ["Triple Think", "Deadlift", "Get Slippery", "Loop", "Initialize"];
const PRIORITY_MOVES: [&str; 5] = ["Eternal Grudge", "Mega Star Blast", "Old Vengeance", "Sneak Attack", "Holy Molt"];

type LeadPref = (u8, Reverse<i64>);

fn milli(x: f64) -> i64 {
    (1000.0 * x) as i64
}

impl LeadRule {
    fn pref(self, mons: &[MonRead], a: usize, b: usize) -> LeadPref {
        let (x, y) = (&mons[a], &mons[b]);
        let both = |f: &dyn Fn(&MonRead) -> bool| f(x) as u8 + f(y) as u8;
        let ace = (0..mons.len()).max_by(|&i, &j| mons[i].threat.total_cmp(&mons[j].threat));
        let holds_ace = ace.is_some_and(|k| k != a && k != b);
        let threat = milli(x.threat + y.threat);
        match self {
            LeadRule::Split => {
                let split = x.attacks > 0 && y.attacks > 0 && x.best_target.is_some() && x.best_target != y.best_target;
                (if split { 0 } else { 1 }, Reverse(milli(x.threat.min(y.threat))))
            }
            LeadRule::Guarded => {
                let pair = (x.support() && y.attacks > 0) || (y.support() && x.attacks > 0);
                (if pair { 0 } else { 1 }, Reverse(threat))
            }
            LeadRule::Stack => {
                let st = |m: &MonRead| m.named(&STACK_MOVES);
                let shield = |m: &MonRead| m.support() || m.attacks > 0;
                let rank = if (st(x) && shield(y) && !st(y)) || (st(y) && shield(x) && !st(x)) { 0 } else if st(x) || st(y) { 1 } else { 2 };
                (rank, Reverse(threat))
            }
            LeadRule::Tempo => {
                let tf = |m: &MonRead| m.named(&["Time Flip"]);
                let pr = |m: &MonRead| m.named(&PRIORITY_MOVES);
                let rank = match (tf(x) || tf(y), pr(x) || pr(y)) {
                    (true, true) => 0,
                    (true, false) => 1,
                    _ => 2,
                };
                (rank, Reverse(threat))
            }
            LeadRule::Spread => (2 - both(&|m| m.status()), Reverse(threat)),
            LeadRule::Field => (if x.field() || y.field() { 0 } else { 1 }, Reverse(threat)),
            LeadRule::Tanks => (0, Reverse((x.bulk + y.bulk) as i64 / 1000)),
            LeadRule::Bloom => {
                let attrition = both(&|m| m.status() || m.guard());
                (if holds_ace { 2 - attrition } else { 3 }, Reverse(threat))
            }
            LeadRule::Pivots => (2 - both(&|m| m.pivot()), Reverse(threat)),
            LeadRule::Timers => (2 - both(&|m| m.delayed()), Reverse(threat)),
            LeadRule::Setup => (if x.setup() || y.setup() { 0 } else { 1 }, Reverse(threat)),
            LeadRule::Hitters => (0, Reverse(threat)),
            LeadRule::Anchor => (if holds_ace { 0 } else { 1 }, Reverse(threat)),
        }
    }
}

/// `rule`'s lead pair for `side` within `band` of the shipped lead search's best maximin value, or
/// None to play the shipped lead (the rule ranks every pair alike on this team).
pub(crate) fn styled_lead(sim: &mut Sim, bk: B256, side: u8, rule: LeadRule, band: f64) -> Option<Joint> {
    let mons = read_mons(sim, bk, side);
    let mon_of = |m: &crate::view::Mv| m.extra_data as usize;
    let pairs = crate::doubles::lead_values(sim, bk, side, band);
    let prefs: Vec<LeadPref> = pairs.iter().map(|(j, _)| rule.pref(&mons, mon_of(&j.0), mon_of(&j.1))).collect();
    let ordering = matches!(rule, LeadRule::Tanks | LeadRule::Hitters);
    if prefs.iter().all(|p| if ordering { *p == prefs[0] } else { p.0 == prefs[0].0 }) {
        return None;
    }
    let best = pairs.iter().map(|(_, v)| *v).fold(f64::NEG_INFINITY, f64::max);
    (0..pairs.len())
        .filter(|&i| pairs[i].1 >= best - band)
        .min_by(|&i, &k| prefs[i].cmp(&prefs[k]).then(pairs[k].1.total_cmp(&pairs[i].1)).then(i.cmp(&k)))
        .map(|i| pairs[i].0)
}

/// The exploration's lead band (`CHOMP_LEAD_BAND`, eval units; unset or 0 = the shipped lead), read
/// once per bot. Exploration only: the kept rules fix their band.
pub(crate) fn exploration_band() -> f64 {
    std::env::var("CHOMP_LEAD_BAND").ok().and_then(|v| v.parse().ok()).unwrap_or(0.0)
}

/// The exploration's rule override (`CHOMP_LEAD_RULE`: anchor), for any persona.
pub(crate) fn exploration_rule(default: Option<LeadRule>) -> Option<LeadRule> {
    match std::env::var("CHOMP_LEAD_RULE").ok().as_deref() {
        Some("anchor") => Some(LeadRule::Anchor),
        Some("none") => None,
        _ => default,
    }
}
