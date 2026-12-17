//! Per-mon attribution aggregation over instrumented 4v4 games — the de-confounded
//! mon-vs-mon read of the measurement doctrine (measure.md, ruled 2026-07-08).
//!
//! Folds [`KoRecord`]s into per-mon stats split by whether the mon's team won or
//! lost, plus a mon-vs-mon KO matrix (who KOs whom, by the opponent-active-slot
//! proxy). This replaces teammate-confounded `pairWins` as the effectiveness
//! citation: a KO is credited to the actual mon that landed it, not to all four
//! winners against all four losers.

use std::collections::HashMap;

use crate::game::{Match, Outcome};
use crate::probe::KoRecord;

/// Per-mon accumulators, split by the mon's own team result that game.
#[derive(Default, Clone)]
pub struct MonStat {
    pub games_won: u32,
    pub games_lost: u32,
    pub games_drawn: u32,
    pub active_turns_won: u64,
    pub active_turns_lost: u64,
    pub kos_dealt_won: u32,
    pub kos_dealt_lost: u32,
    pub kos_taken_won: u32,
    pub kos_taken_lost: u32,
}

impl MonStat {
    pub fn games(&self) -> u32 {
        self.games_won + self.games_lost + self.games_drawn
    }
    /// Win share over decisive games (draws excluded).
    pub fn win_rate(&self) -> f64 {
        let d = self.games_won + self.games_lost;
        if d == 0 { 0.0 } else { self.games_won as f64 / d as f64 }
    }
    pub fn kos_dealt(&self) -> u32 {
        self.kos_dealt_won + self.kos_dealt_lost
    }
    pub fn kos_taken(&self) -> u32 {
        self.kos_taken_won + self.kos_taken_lost
    }
    pub fn active_turns(&self) -> u64 {
        self.active_turns_won + self.active_turns_lost
    }
}

#[derive(Default)]
pub struct MonAnalysis {
    pub per_mon: HashMap<u32, MonStat>,
    /// (killer_id, victim_id) -> attributed KO count.
    pub ko_matrix: HashMap<(u32, u32), u32>,
    pub games: u32,
    pub decided: u32,
    pub draws: u32,
    pub errors: u32,
    /// Doubles only: KOs both opposing slots aimed at, so no single attacker earns matrix credit.
    pub ko_shared: u32,
    /// Doubles only: KOs no opposing move aimed at (status, recoil, ally damage).
    pub ko_incidental: u32,
}

/// Keys of `m` ranked by `key`, highest first (ties by id).
pub fn ranked<T>(m: &HashMap<u32, T>, key: impl Fn(&T) -> f64) -> Vec<u32> {
    let mut ids: Vec<u32> = m.keys().copied().collect();
    ids.sort_by(|&x, &y| key(&m[&y]).total_cmp(&key(&m[&x])).then(x.cmp(&y)));
    ids
}

/// Fold KO-attributed games into per-mon stats split by each mon's own team result, plus the
/// mon-vs-mon KO matrix. A panicked game counts as an error, not a result.
pub fn fold(matches: &[Match], records: &[Result<(Outcome, KoRecord), String>]) -> MonAnalysis {
    let mut a = MonAnalysis::default();
    for (m, r) in matches.iter().zip(records) {
        a.games += 1;
        let Ok((out, rec)) = r else {
            a.errors += 1;
            continue;
        };
        // Per-seat game result: +1 won, -1 lost, 0 draw.
        let res: [i8; 2] = match out.winner {
            Some(0) => [1, -1],
            Some(1) => [-1, 1],
            _ => [0, 0],
        };
        if out.winner.is_some() {
            a.decided += 1;
        } else {
            a.draws += 1;
        }
        a.ko_shared += rec.shared;
        a.ko_incidental += rec.incidental;
        for side in 0..2 {
            for (slot, &id) in m.ids[side].iter().enumerate() {
                let st = a.per_mon.entry(id).or_default();
                let at = rec.active_turns[side].get(slot).copied().unwrap_or(0) as u64;
                match res[side] {
                    1 => (st.games_won += 1, st.active_turns_won += at),
                    -1 => (st.games_lost += 1, st.active_turns_lost += at),
                    _ => (st.games_drawn += 1, ()),
                };
            }
        }
        for ko in &rec.kos {
            *a.ko_matrix.entry((ko.killer_id, ko.victim_id)).or_insert(0) += 1;
            let killer_res = res[ko.killer_seat as usize];
            let ks = a.per_mon.entry(ko.killer_id).or_default();
            match killer_res {
                1 => ks.kos_dealt_won += 1,
                -1 => ks.kos_dealt_lost += 1,
                _ => {}
            }
            let vs = a.per_mon.entry(ko.victim_id).or_default();
            match -killer_res {
                1 => vs.kos_taken_won += 1,
                -1 => vs.kos_taken_lost += 1,
                _ => {}
            }
        }
    }
    a
}
