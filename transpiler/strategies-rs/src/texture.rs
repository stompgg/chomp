//! Board textures: the coarse board abstraction the state-novelty measure scores
//! (`scripts/state_novelty.py`), read from the Engine, and the field's frozen rarity of the views
//! the Explorer steers by ([`rarity`]).
//!
//! A texture is the CPU seat's view of a singles board, on the two views the Explorer scores:
//! - status: the phase (turns 1-3 / 4-8 / 9-15 / 16+) and the afflicted mons (live, burn..zap;
//!   0 / 1 / 2+), own and opposing;
//! - effects: any battlefield effect up, each side's active net boosted, and each active's stamina
//!   band (<= 1 / 2-3 / 4+).
//!
//! The tables hold -ln p of each view's value under the reference field: every shipped CPU and
//! persona of singles on the round-robin drafts, one equal share per pilot, one per game
//! (`scripts/state_novelty.py s --field=... --tables`, which also prints the tempo and health views
//! the Explorer leaves to its value system).

use chomp_engine::Engine;
use chomp_rt::U256;

use crate::sim::Sim;
use crate::view::{is_statused, status_lanes, status_of, BattleView, Seat, Side, VCPU, VOPP};

/// The CPU seat's texture of a board ([own, opposing] pairs).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Texture {
    pub phase: u8,
    pub aff: [u8; 2],
    pub field: bool,
    pub boost: [bool; 2],
    pub stam: [u8; 2],
}

/// The phase of the decision at turn `t` (turn 0 is the lead pick).
fn phase(t: u64) -> u8 {
    match t {
        0..=3 => 0,
        4..=8 => 1,
        9..=15 => 2,
        _ => 3,
    }
}

fn stamina_band(s: i64) -> u8 {
    match s {
        i64::MIN..=1 => 0,
        2..=3 => 1,
        _ => 2,
    }
}

/// The CPU seat's texture of a singles board.
pub fn singles(sim: &mut Sim, seat: Seat, view: &BattleView) -> Texture {
    let bk = view.bk;
    let lanes = status_lanes(sim, bk);
    let side = |vp: u8, team: &Side, active: usize| {
        let afflicted = |i: usize| is_statused(status_of(lanes, seat.phys(vp), i));
        let aff = team.iter().enumerate().filter(|(i, m)| !m.ko && afflicted(*i)).count().min(2) as u8;
        let a = team.get(active).filter(|m| !m.ko);
        (aff, a.is_some_and(|m| m.stat_sat_score() > 0.05), stamina_band(a.map_or(5, |m| m.stamina())))
    };
    let own = side(VCPU, &view.p1, view.cpu_active);
    let opp = side(VOPP, &view.p0, view.opp_active);
    let (effs, _) = Engine::getEffects(&mut sim.world, bk, U256::from(2u64), U256::from(2u64));
    Texture {
        phase: phase(crate::view::turn_id(sim, bk)),
        aff: [own.0, opp.0],
        field: !effs.is_empty(),
        boost: [own.1, opp.1],
        stam: [own.2, opp.2],
    }
}

/// The texture's rarity under the field: -ln p of its status view plus -ln p of its effects view,
/// nats.
pub fn rarity(t: &Texture) -> f64 {
    let status = (t.phase as usize * 3 + t.aff[0] as usize) * 3 + t.aff[1] as usize;
    let effects = (((t.field as usize * 2 + t.boost[0] as usize) * 2 + t.boost[1] as usize) * 3 + t.stam[0] as usize) * 3 + t.stam[1] as usize;
    STATUS[status] as f64 + EFFECTS[effects] as f64
}

// The field's rarity per view (-ln p, nats), from `scripts/state_novelty.py s --field=... --tables`
// over every pilot's round-robin log.
const STATUS: [f32; 36] = [
    2.40, 4.48, 8.84, 4.65, 5.14, 9.18, 7.55, 8.98, 9.21, 2.22, 3.83, 6.14,
    3.64, 4.25, 6.82, 5.39, 6.22, 8.67, 2.14, 3.48, 5.17, 3.16, 3.85, 5.48,
    4.51, 5.00, 6.85, 1.77, 2.80, 4.21, 2.46, 2.98, 4.20, 3.47, 3.71, 4.93,
];
const EFFECTS: [f32; 72] = [
    5.38, 4.45, 3.85, 4.18, 3.16, 2.76, 3.60, 2.64, 1.97, 6.67, 5.25, 5.13,
    5.39, 4.02, 4.01, 4.41, 3.29, 3.48, 6.38, 5.32, 4.48, 5.04, 4.03, 3.43,
    4.99, 3.91, 3.61, 7.15, 5.90, 6.05, 5.70, 4.45, 4.59, 5.64, 4.41, 4.30,
    6.43, 5.27, 4.61, 5.10, 4.09, 3.51, 4.63, 3.53, 2.98, 7.51, 6.25, 5.88,
    6.16, 4.92, 4.79, 5.41, 4.39, 4.23, 7.51, 6.34, 5.39, 6.13, 5.01, 4.43,
    6.01, 4.90, 4.43, 8.24, 6.70, 7.13, 6.98, 5.81, 5.49, 6.86, 5.74, 5.67,
];

#[cfg(test)]
mod tests {
    use super::*;
    use crate::bot::BattleMode;
    use crate::config::Pilot;
    use crate::game::{play, OnExecute, Turn};
    use crate::view::capture_view;

    /// The opening board reads as the field's most common one: turns 1-3, nothing afflicted or up,
    /// actives rested; an affliction makes a board rarer.
    #[test]
    fn the_opening_board() {
        let book = crate::testutil::book();
        let ship = Pilot::named("search-shipped");
        let want = Texture { phase: 0, aff: [0, 0], field: false, boost: [false, false], stam: [2, 2] };
        let mut seen = 0;
        for m in crate::testutil::basket(BattleMode::Singles, 2, &[[ship; 2]], false) {
            play(&m, book, &mut OnExecute(|sim: &mut Sim, turn: &Turn| {
                if turn.t == 1 {
                    for cpu in 0..2u8 {
                        let seat = Seat { cpu };
                        let view = capture_view(sim, seat, sim.battle_key);
                        assert_eq!(singles(sim, seat, &view), want, "seed {}", m.seed);
                        seen += 1;
                    }
                }
            }));
        }
        assert_eq!(seen, 4);
        assert!(rarity(&Texture { aff: [1, 0], ..want }) > rarity(&want));
    }
}
