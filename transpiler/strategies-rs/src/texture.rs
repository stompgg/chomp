//! Board textures: the coarse board abstraction the state-novelty measure scores
//! (notes/PERSONAS.md, "State novelty"), read from the Engine, and the field's frozen rarity of each
//! of its views. A persona that steers toward boards the field rarely reaches scores candidate
//! boards with [`rarity`].
//!
//! A texture is one side's view of a board:
//! - phase: turns 1-3 / 4-8 / 9-15 / 16+;
//! - live mons, own and opposing;
//! - team HP share in thirds, own and opposing;
//! - hurt mons (live, under a third of their HP; 0 / 1 / 2+), own and opposing;
//! - afflicted mons (live, burn..zap; 0 / 1 / 2+), own and opposing;
//! - any battlefield effect up;
//! - each side's active(s) net boosted, and the active stamina band (<= 1 / 2-3 / 4+; doubles: the
//!   lower of the two actives).
//!
//! The tables hold -ln p of each view's value under the reference field: every shipped CPU and persona
//! of the mode on the round-robin drafts, one equal share per pilot, one per game
//! (`scripts/state_novelty.py --tables`).

use chomp_engine::Engine;
use chomp_rt::{B256, U256};

use crate::bot::BattleMode;
use crate::sim::Sim;
use crate::view::{is_statused, BattleView, MonSnap, Seat, Side, VCPU, VOPP};

/// One side's texture of a board ([own, opposing] pairs).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Texture {
    pub phase: u8,
    pub live: [u8; 2],
    pub hp: [u8; 2],
    pub hurt: [u8; 2],
    pub aff: [u8; 2],
    pub field: bool,
    pub boost: [bool; 2],
    pub stam: [u8; 2],
}

/// The phase of the decision at turn `t` (turn 0 is the lead pick).
pub fn phase(t: u64) -> u8 {
    match t {
        0..=3 => 0,
        4..=8 => 1,
        9..=15 => 2,
        _ => 3,
    }
}

fn third(x: f64) -> u8 {
    if x < 1.0 / 3.0 {
        0
    } else if x < 2.0 / 3.0 {
        1
    } else {
        2
    }
}

fn stamina_band(s: i64) -> u8 {
    match s {
        i64::MIN..=1 => 0,
        2..=3 => 1,
        _ => 2,
    }
}

/// HP share, live count and hurt count of a roster (`afflicted(i)`: mon i's status is an affliction).
fn roster(side: &[MonSnap], afflicted: &dyn Fn(usize) -> bool) -> (u8, u8, u8, u8) {
    let (mut hp, mut max, mut live, mut hurt, mut aff) = (0i64, 0i64, 0u8, 0u8, 0u8);
    for (i, m) in side.iter().enumerate() {
        hp += m.hp.clamp(0, m.max_hp.max(0));
        max += m.max_hp.max(0);
        if !m.ko {
            live += 1;
            hurt += (3 * m.hp < m.max_hp) as u8;
            aff += afflicted(i) as u8;
        }
    }
    (third(hp as f64 / max.max(1) as f64), live, hurt.min(2), aff.min(2))
}

fn field_up(sim: &mut Sim, bk: B256) -> bool {
    let (effs, _) = Engine::getEffects(&mut sim.world, bk, U256::from(2u64), U256::from(2u64));
    !effs.is_empty()
}

fn status_class(lanes: U256, phys: U256, mon: usize) -> u8 {
    let shift = Engine::_statusLaneShift(phys, U256::from(mon as u64));
    ((lanes >> shift.to::<usize>()) & U256::from(15u64)).to::<u8>()
}

fn status_lanes(sim: &mut Sim, bk: B256) -> U256 {
    let sk = sim.storage_key(bk);
    U256::from(sim.world.Engine.battleConfig.read(&sk, |c| c.monStatusLanes))
}

/// The CPU seat's texture of a singles board.
pub fn singles(sim: &mut Sim, seat: Seat, view: &BattleView) -> Texture {
    let bk = view.bk;
    let lanes = status_lanes(sim, bk);
    let side = |vp: u8, team: &Side, active: usize| {
        let (hp, live, hurt, aff) = roster(team, &|i| is_statused(status_class(lanes, seat.phys(vp), i)));
        let a = team.get(active).filter(|m| !m.ko);
        (hp, live, hurt, aff, a.is_some_and(|m| m.stat_sat_score() > 0.05), stamina_band(a.map_or(5, |m| m.stamina())))
    };
    let own = side(VCPU, &view.p1, view.cpu_active);
    let opp = side(VOPP, &view.p0, view.opp_active);
    Texture {
        phase: phase(crate::view::turn_id(sim, bk)),
        live: [own.1, opp.1],
        hp: [own.0, opp.0],
        hurt: [own.2, opp.2],
        aff: [own.3, opp.3],
        field: field_up(sim, bk),
        boost: [own.4, opp.4],
        stam: [own.5, opp.5],
    }
}

/// Side `side`'s texture of a doubles board (`mine` / `theirs` its and the other side's rosters,
/// `slots` the absolute-slot actives).
pub fn doubles(sim: &mut Sim, bk: B256, side: u8, mine: &Side, theirs: &Side, slots: &[u32; 4]) -> Texture {
    let lanes = status_lanes(sim, bk);
    let one = |s: u8, team: &Side| {
        let (hp, live, hurt, aff) = roster(team, &|i| is_statused(status_class(lanes, U256::from(s), i)));
        let actives: Vec<&MonSnap> = [s as usize * 2, s as usize * 2 + 1]
            .iter()
            .map(|&abs| slots[abs] as usize)
            .filter_map(|m| team.get(m).filter(|m| !m.ko))
            .collect();
        let boost = actives.iter().any(|m| m.stat_sat_score() > 0.05);
        let stam = stamina_band(actives.iter().map(|m| m.stamina()).min().unwrap_or(5));
        (hp, live, hurt, aff, boost, stam)
    };
    let own = one(side, mine);
    let opp = one(1 - side, theirs);
    Texture {
        phase: phase(crate::view::turn_id(sim, bk)),
        live: [own.1, opp.1],
        hp: [own.0, opp.0],
        hurt: [own.2, opp.2],
        aff: [own.3, opp.3],
        field: field_up(sim, bk),
        boost: [own.4, opp.4],
        stam: [own.5, opp.5],
    }
}

impl Texture {
    /// The texture with the textures a side cannot claim credit for held at their most common value
    /// (own afflictions, the opposing active's boosts, own low stamina): what is left is what its
    /// own play makes rare (opposing afflictions, fields, own boosts, opposing stamina drain).
    pub fn agency(mut self) -> Texture {
        self.aff[0] = 0;
        self.boost[1] = false;
        self.stam[0] = 2;
        self
    }
}

/// View indices into the rarity tables.
pub const V_TEMPO: usize = 0;
pub const V_HEALTH: usize = 1;
pub const V_STATUS: usize = 2;
pub const V_EFFECTS: usize = 3;
pub const N_VIEWS: usize = 4;

/// Σ over the views of `w[v]` · (−ln p_field of the texture's value in view v), nats.
pub fn rarity(t: &Texture, mode: BattleMode, w: &[f64; N_VIEWS]) -> f64 {
    let (tempo, health, status, effects) = match mode {
        BattleMode::Singles => (&TEMPO, &HEALTH, &STATUS, &EFFECTS),
        BattleMode::Doubles => (&D_TEMPO, &D_HEALTH, &D_STATUS, &D_EFFECTS),
    };
    let live = |x: u8| x.min(4) as usize;
    let idx = [
        (t.phase as usize * 5 + live(t.live[0])) * 5 + live(t.live[1]),
        ((t.hp[0] as usize * 3 + t.hp[1] as usize) * 3 + t.hurt[0] as usize) * 3 + t.hurt[1] as usize,
        (t.phase as usize * 3 + t.aff[0] as usize) * 3 + t.aff[1] as usize,
        (((t.field as usize * 2 + t.boost[0] as usize) * 2 + t.boost[1] as usize) * 3 + t.stam[0] as usize) * 3 + t.stam[1] as usize,
    ];
    let tables: [&[f32]; N_VIEWS] = [tempo, health, status, effects];
    let mut acc = 0.0;
    for v in 0..N_VIEWS {
        if w[v] != 0.0 {
            acc += w[v] * tables[v][idx[v]] as f64;
        }
    }
    acc
}


// The field's rarity per view (-ln p, nats), singles then doubles, from
// `scripts/state_novelty.py s|d --field=... --tables` over every pilot's round-robin log.
pub const TEMPO: [f32; 100] = [
    9.22, 9.22, 9.22, 9.22, 9.22, 9.22, 9.22, 9.22, 9.22, 9.22, 9.22, 9.22,
    9.22, 9.22, 9.22, 9.22, 9.22, 9.22, 9.22, 7.98, 9.22, 9.22, 9.22, 7.68,
    2.15, 9.22, 9.22, 9.22, 9.22, 9.22, 9.22, 9.22, 9.22, 9.22, 9.22, 9.22,
    9.22, 9.22, 8.96, 9.12, 9.22, 9.22, 8.93, 5.40, 4.75, 9.22, 9.22, 7.29,
    3.50, 2.00, 9.22, 9.22, 9.22, 9.22, 9.22, 9.22, 9.22, 8.95, 8.48, 8.37,
    9.22, 8.57, 6.57, 5.56, 6.14, 9.22, 6.63, 4.77, 3.65, 3.81, 9.22, 5.81,
    3.79, 2.63, 2.57, 9.22, 9.22, 9.22, 9.22, 9.22, 9.22, 4.90, 4.43, 4.50,
    5.06, 9.22, 4.01, 3.54, 3.70, 4.34, 9.22, 3.45, 2.96, 3.05, 3.66, 9.22,
    3.39, 2.86, 2.94, 3.33,
];
pub const HEALTH: [f32; 81] = [
    4.97, 4.72, 5.47, 4.49, 4.21, 4.94, 4.55, 4.38, 5.23, 5.16, 5.06, 6.04,
    4.67, 4.77, 5.72, 4.88, 5.09, 6.30, 6.36, 6.53, 9.18, 6.12, 6.70, 9.18,
    6.61, 7.15, 9.15, 4.10, 4.06, 5.00, 3.80, 3.80, 4.73, 4.60, 4.60, 5.61,
    3.48, 3.81, 5.00, 3.31, 3.69, 4.97, 4.27, 4.63, 5.78, 4.16, 4.95, 8.86,
    4.15, 5.10, 8.82, 5.17, 6.26, 8.72, 4.72, 4.84, 5.56, 5.11, 5.22, 6.34,
    8.97, 8.94, 9.18, 3.12, 3.45, 4.69, 3.88, 4.25, 5.56, 8.83, 8.70, 8.90,
    1.29, 3.03, 8.78, 3.35, 4.25, 8.97, 8.35, 9.01, 9.21,
];
pub const STATUS: [f32; 36] = [
    2.40, 4.48, 8.84, 4.65, 5.14, 9.18, 7.55, 8.98, 9.21, 2.22, 3.83, 6.14,
    3.64, 4.25, 6.82, 5.39, 6.22, 8.67, 2.14, 3.48, 5.17, 3.16, 3.85, 5.48,
    4.51, 5.00, 6.85, 1.77, 2.80, 4.21, 2.46, 2.98, 4.20, 3.47, 3.71, 4.93,
];
pub const EFFECTS: [f32; 72] = [
    5.38, 4.45, 3.85, 4.18, 3.16, 2.76, 3.60, 2.64, 1.97, 6.67, 5.25, 5.13,
    5.39, 4.02, 4.01, 4.41, 3.29, 3.48, 6.38, 5.32, 4.48, 5.04, 4.03, 3.43,
    4.99, 3.91, 3.61, 7.15, 5.90, 6.05, 5.70, 4.45, 4.59, 5.64, 4.41, 4.30,
    6.43, 5.27, 4.61, 5.10, 4.09, 3.51, 4.63, 3.53, 2.98, 7.51, 6.25, 5.88,
    6.16, 4.92, 4.79, 5.41, 4.39, 4.23, 7.51, 6.34, 5.39, 6.13, 5.01, 4.43,
    6.01, 4.90, 4.43, 8.24, 6.70, 7.13, 6.98, 5.81, 5.49, 6.86, 5.74, 5.67,
];
pub const D_TEMPO: [f32; 100] = [
    9.22, 9.22, 9.22, 9.22, 9.22, 9.22, 9.22, 9.22, 9.22, 9.22, 9.22, 9.22,
    9.22, 9.22, 9.22, 9.22, 9.22, 9.22, 5.93, 5.32, 9.22, 9.22, 9.11, 4.38,
    1.49, 9.22, 9.22, 9.22, 9.22, 9.22, 9.22, 8.78, 8.36, 6.10, 6.20, 9.22,
    6.33, 5.43, 4.34, 4.62, 9.22, 5.86, 4.14, 2.60, 2.62, 9.22, 5.92, 4.21,
    2.65, 2.87, 9.22, 9.22, 9.22, 9.22, 9.22, 9.22, 3.74, 3.61, 3.27, 4.48,
    9.22, 3.55, 3.43, 3.30, 4.47, 9.22, 3.33, 3.24, 3.37, 4.90, 9.22, 4.55,
    4.77, 5.37, 6.85, 9.22, 9.22, 9.22, 9.22, 9.22, 9.22, 3.63, 4.90, 5.30,
    7.14, 9.22, 5.02, 6.05, 7.14, 8.86, 9.22, 5.83, 7.30, 8.19, 8.78, 9.22,
    8.08, 8.70, 9.16, 9.22,
];
pub const D_HEALTH: [f32; 81] = [
    3.41, 3.39, 4.46, 3.57, 3.68, 4.84, 4.61, 4.88, 6.32, 3.83, 3.88, 5.14,
    3.96, 4.25, 5.49, 4.87, 5.49, 6.78, 5.79, 7.08, 9.22, 6.21, 7.03, 9.22,
    7.14, 8.81, 9.22, 3.85, 3.95, 4.91, 4.04, 4.19, 5.37, 5.05, 5.38, 6.53,
    3.10, 3.29, 4.41, 3.24, 3.60, 4.89, 4.61, 5.02, 6.46, 3.72, 4.79, 8.51,
    4.00, 4.80, 9.19, 5.10, 6.44, 9.18, 5.72, 5.90, 7.07, 6.30, 6.53, 7.53,
    9.22, 9.22, 9.22, 3.75, 3.99, 5.24, 4.70, 4.67, 6.11, 8.50, 9.03, 9.13,
    1.50, 3.42, 8.97, 3.29, 4.69, 8.70, 8.74, 8.85, 9.22,
];
pub const D_STATUS: [f32; 36] = [
    1.90, 3.44, 6.26, 3.42, 3.85, 6.18, 5.62, 5.66, 7.30, 1.83, 2.97, 4.88,
    2.89, 3.29, 4.79, 4.60, 4.50, 5.77, 1.79, 2.89, 4.86, 2.81, 3.38, 5.09,
    4.34, 4.86, 6.19, 3.64, 4.57, 6.93, 4.80, 5.21, 7.15, 6.74, 7.43, 8.62,
];
pub const D_EFFECTS: [f32; 72] = [
    3.84, 3.61, 4.97, 3.46, 2.83, 4.22, 4.85, 4.16, 2.28, 4.00, 3.52, 5.29,
    3.66, 3.17, 4.46, 5.15, 4.74, 6.53, 4.10, 3.86, 5.25, 3.65, 3.35, 5.09,
    5.35, 4.71, 6.04, 4.45, 3.79, 5.60, 3.91, 3.38, 5.40, 5.67, 5.12, 6.24,
    4.45, 4.15, 5.46, 4.09, 3.68, 4.96, 5.31, 4.93, 6.29, 4.53, 4.23, 5.62,
    4.14, 3.58, 4.83, 5.34, 5.02, 6.05, 4.62, 4.29, 5.64, 4.26, 4.09, 5.22,
    5.91, 5.17, 6.20, 4.77, 4.56, 6.31, 4.53, 3.96, 5.13, 6.21, 5.25, 5.55,
];

#[cfg(test)]
mod tests {
    use super::*;
    use crate::config::Pilot;
    use crate::game::{play, OnExecute, Turn};
    use crate::view::capture_view;

    /// The opening board reads as the field's most common one: turns 1-3, four live mons a side at
    /// full HP, nothing hurt, afflicted or up, actives rested.
    #[test]
    fn the_opening_board() {
        let roster = crate::roster::load_roster(&crate::cli::chomp_root());
        let book = crate::roster::address_book();
        let ship = Pilot::named("search-shipped");
        let mut seen = 0;
        for m in crate::draft::basket(&roster, BattleMode::Singles, 2, 0xbeefcafe, 10_000, &[[ship; 2]], false) {
            play(&m, &book, &mut OnExecute(|sim: &mut Sim, turn: &Turn| {
                if turn.t == 1 {
                    for cpu in 0..2u8 {
                        let seat = Seat { cpu };
                        let view = capture_view(sim, seat, sim.battle_key);
                        let t = singles(sim, seat, &view);
                        let want = Texture { phase: 0, live: [4, 4], hp: [2, 2], hurt: [0, 0], aff: [0, 0], field: false, boost: [false, false], stam: [2, 2] };
                        assert_eq!(t, want, "seed {}", m.seed);
                        seen += 1;
                    }
                }
            }));
        }
        assert_eq!(seen, 4);
    }

    /// Agency keeps what a side's own play makes rare and holds the rest at its common value.
    #[test]
    fn agency_masks_what_the_side_suffers() {
        let t = Texture { phase: 2, live: [3, 2], hp: [1, 0], hurt: [1, 2], aff: [2, 1], field: true, boost: [true, true], stam: [0, 0] };
        let a = t.agency();
        assert_eq!((a.aff, a.boost, a.stam), ([0, 1], [true, false], [2, 0]));
        assert_eq!((a.phase, a.live, a.hp, a.hurt, a.field), (t.phase, t.live, t.hp, t.hurt, t.field));
        let w = [0.0, 0.0, 1.0, 1.0];
        assert!(rarity(&t, BattleMode::Singles, &w) > rarity(&Texture { aff: [0, 0], ..t }, BattleMode::Singles, &w));
    }
}
