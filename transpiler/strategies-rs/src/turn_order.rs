//! Turn order, answered by the transpiled Engine's own scheduler functions, never re-derived.
//!
//! Singles calls `Engine::_computePriorityPlayerIndex` (or its hooked form) and 2-slot battles call
//! `_lockSlotPriorities` + `_applyOrderHooks` + `_pickNextSlot`, with the candidate moves staged in
//! the turn transients exactly as `_executeInternal` sees them (so move-reading priorities like Rock
//! Pull's resolve against the hypothetical turn). The hooked forms run every OnComputeOrder effect
//! and equal the plain ones when none changes the order. Every touched transient is restored, so
//! answers are side-effect free. Call between transactions (no write context set).

use chomp_engine::{Constants, Engine};
use chomp_rt::{B256, U256};

use crate::sim::{pack_turn, Sim};
use crate::view::{Mv, Seat, NO_OP_INDEX, VCPU};

/// Who acts first in a singles turn, in virtual seats. `Tie` = the Engine's `rng % 2` decides.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum First {
    Cpu,
    Opp,
    Tie,
}

/// Physical index of the singles priority player for moves `p0`/`p1` under turn rng `rng`.
pub fn priority_player(sim: &mut Sim, bk: B256, p0: Mv, p1: Mv, rng: U256) -> u8 {
    let sk = sim.storage_key(bk);
    let w = &mut sim.world;
    let saved = (w.Engine._turnP0Packed, w.Engine._turnP1Packed);
    let t0 = pack_turn(p0.move_index, 0, p0.extra_data);
    let t1 = pack_turn(p1.move_index, 0, p1.extra_data);
    w.Engine._turnP0Packed = t0;
    w.Engine._turnP1Packed = t1;
    let lane = U256::from(0xFF_FFFFu64);
    let (m0, m1) = ((t0 >> 104) & lane, (t1 >> 104) & lane);
    let hooked = w.Engine.battleConfig.read(&sk, |c| c.inlineRegenFlags & Constants::ORDER_HOOKS_FLAG != 0);
    let r = if hooked {
        Engine::_hookedPriorityPlayerIndex(w, sk, bk, bk, rng, m0, m1).0
    } else {
        Engine::_computePriorityPlayerIndex(w, sk, bk, bk, rng, m0, m1)
    };
    (w.Engine._turnP0Packed, w.Engine._turnP1Packed) = saved;
    r.to::<u8>()
}

/// Singles: who acts first if the CPU plays `cpu` and the opponent `opp`.
pub fn singles_first(sim: &mut Sim, seat: Seat, bk: B256, cpu: Mv, opp: Mv) -> First {
    let (p0, p1) = if seat.flipped() { (cpu, opp) } else { (opp, cpu) };
    let a = priority_player(sim, bk, p0, p1, U256::ZERO);
    // Only a tie follows the roll.
    if a == 0 && priority_player(sim, bk, p0, p1, U256::from(1u64)) == 1 {
        First::Tie
    } else if U256::from(a) == seat.phys(VCPU) {
        First::Cpu
    } else {
        First::Opp
    }
}

/// Singles order at equal priority (both sides resting): the "do I outspeed?" question.
pub fn first_at_equal_priority(sim: &mut Sim, seat: Seat, bk: B256) -> First {
    let rest = Mv { move_index: NO_OP_INDEX, extra_data: 0 };
    singles_first(sim, seat, bk, rest, rest)
}

/// The 2-slot scheduler for one turn: priorities locked from the staged moves, then one
/// greedy `_pickNextSlot` per call. Static: speeds are read at the first pick, as the Engine
/// does absent mid-turn speed changes.
pub struct SlotPicker {
    locked: U256,
    speeds: U256,
    acted: U256,
    rng: U256,
    pick: u64,
    turn_zero: bool,
}

/// Lock priorities for raw side words (see [`crate::sim::pack_side`]) under turn rng `rng`.
pub fn slot_picker(sim: &mut Sim, bk: B256, side0_packed: U256, side1_packed: U256, rng: U256) -> SlotPicker {
    let sk = sim.storage_key(bk);
    let w = &mut sim.world;
    let saved = (w.Engine._turnP0Packed, w.Engine._turnP1Packed);
    w.Engine._turnP0Packed = Engine::_packSideTurn(side0_packed);
    w.Engine._turnP1Packed = Engine::_packSideTurn(side1_packed);
    let locked = Engine::_lockSlotPriorities(w, bk, sk, bk);
    let (locked, _) = Engine::_applyOrderHooks(w, bk, sk, bk, locked);
    (w.Engine._turnP0Packed, w.Engine._turnP1Packed) = saved;
    let turn_zero = w.Engine.battleData.get(&bk).turnId == 0;
    SlotPicker { locked, speeds: U256::ZERO, acted: U256::ZERO, rng, pick: 0, turn_zero }
}

impl SlotPicker {
    /// Next absolute slot to act, or None when no candidate remains. `out` masks slots that
    /// left the running mid-turn (KO'd before acting), which the Engine skips the same way.
    pub fn next(&mut self, sim: &mut Sim, bk: B256, out: u8) -> Option<u8> {
        let sk = sim.storage_key(bk);
        let w = &mut sim.world;
        let saved = w.Engine._speedDirtySlots;
        w.Engine._speedDirtySlots = U256::ZERO;
            let (slot, speeds) = Engine::_pickNextSlot(
            w,
            sk,
            bk,
            self.locked,
            self.acted | U256::from(out),
            self.rng,
            U256::from(self.pick),
            self.turn_zero,
            self.speeds,
        );
        w.Engine._speedDirtySlots = saved;
        self.speeds = speeds;
        if slot == chomp_engine::Constants::NO_SLOT {
            return None;
        }
        self.acted |= U256::from(1u64) << slot.to::<usize>();
        self.pick += 1;
        Some(slot.to::<u8>())
    }
}

/// Full static 2-slot pick order (no mid-turn KOs or speed changes).
pub fn slot_order(sim: &mut Sim, bk: B256, side0_packed: U256, side1_packed: U256, rng: U256) -> Vec<u8> {
    let mut p = slot_picker(sim, bk, side0_packed, side1_packed, rng);
    std::iter::from_fn(|| p.next(sim, bk, 0)).collect()
}

/// Parity: the oracle's order must be the order the Engine executes when the turn is stepped.
///
/// Every mon sits at 1 HP and every attack lands, so an action that hits first knocks its target
/// out before it can act. Which actors acted (stamina spent, a rest's regen, a lane change) is then
/// a pure function of the execution order, read back from the stepped turn and compared with the
/// acted set the oracle's order implies. A reversed-order control counts the samples that would
/// catch a wrong order.
#[cfg(test)]
mod parity {
    use super::*;
    use crate::roster::{load_roster, pack_word, Roster};
    use crate::sim::{pack_side, HypoMove};
    use chomp_engine::Constants::{CLEARED_MON_STATE_SENTINEL, SWITCH_MOVE_INDEX};
    use chomp_engine::Enums::Type;
    use chomp_engine::Structs::{Mon, MonState};
    use chomp_rt as rt;

    const REST: u8 = NO_OP_INDEX;

    struct Rng(u64);
    impl Rng {
        fn next(&mut self) -> u64 {
            self.0 = self.0.wrapping_add(0x9e37_79b9_7f4a_7c15);
            let mut z = self.0;
            z = (z ^ (z >> 30)).wrapping_mul(0xbf58_476d_1ce4_e5b9);
            z = (z ^ (z >> 27)).wrapping_mul(0x94d0_49bb_1331_11eb);
            z ^ (z >> 31)
        }
        fn below(&mut self, n: u64) -> u64 {
            self.next() % n
        }
        fn chance(&mut self, pct: u64) -> bool {
            self.below(100) < pct
        }
    }

    /// What a mon's lane does when it lands, for the acted-set model.
    #[derive(Clone, Copy, PartialEq, Eq, Debug)]
    enum Kind {
        Hit,
        RockPull,
        Beacon,
    }

    #[derive(Clone, Copy, PartialEq, Eq, Debug)]
    enum Act {
        Attack(Kind),
        Rest,
        Switch(u8),
    }

    struct Pool {
        mons: Vec<(Mon, [Kind; 4], u32)>,
        embursa: usize,
        gorillax: usize,
    }

    /// Lane priorities 3,3,4,6: the top lane ties a switch's priority.
    fn hit(off: u32) -> U256 {
        pack_word(200, 0, off as u64, Type::Metal as u64, 1, 0, U256::ZERO)
    }

    fn pool(roster: &Roster) -> Pool {
        let word = |mon: &str, mv: &str| {
            roster.mons.iter().find(|m| m.name == mon).unwrap().catalog.iter().find(|c| c.name == mv).unwrap().word
        };
        let mut mons = Vec::new();
        let (mut embursa, mut gorillax) = (0, 0);
        for m in &roster.mons {
            let mut stats = m.stats.clone();
            stats.stamina = 8;
            let (moves, kinds) = match m.name.as_str() {
                "Embursa" => {
                    embursa = mons.len();
                    (vec![word("Embursa", "Set Ablaze"), word("Embursa", "Heat Beacon"), hit(0), hit(3)], [Kind::Hit, Kind::Beacon, Kind::Hit, Kind::Hit])
                }
                "Gorillax" => {
                    gorillax = mons.len();
                    (vec![word("Gorillax", "Rock Pull"), hit(0), hit(1), hit(3)], [Kind::RockPull, Kind::Hit, Kind::Hit, Kind::Hit])
                }
                _ => {
                    stats.type1 = Type::None;
                    stats.type2 = Type::None;
                    (vec![hit(0), hit(0), hit(1), hit(3)], [Kind::Hit; 4])
                }
            };
            mons.push((Mon { stats, ability: U256::ZERO, moves }, kinds, m.id));
        }
        Pool { mons, embursa, gorillax }
    }

    /// Two 4-mon teams (pool indices), salted with Embursa / Gorillax and mirrored for speed ties.
    fn draft(p: &Pool, r: &mut Rng) -> [Vec<usize>; 2] {
        let pick = |r: &mut Rng| {
            let mut t: Vec<usize> = Vec::new();
            for special in [p.embursa, p.gorillax] {
                if r.chance(45) {
                    t.push(special);
                }
            }
            while t.len() < 4 {
                let i = r.below(p.mons.len() as u64) as usize;
                if !t.contains(&i) {
                    t.push(i);
                }
            }
            t
        };
        let a = pick(r);
        let b = if r.chance(30) { a.clone() } else { pick(r) };
        [a, b]
    }

    fn sim_for(p: &Pool, teams: &[Vec<usize>; 2], doubles: bool, book: &std::collections::HashMap<String, chomp_rt::Address>) -> Sim {
        let team = |t: &Vec<usize>| t.iter().map(|&i| p.mons[i].0.clone()).collect::<Vec<_>>();
        let ids = |t: &Vec<usize>| t.iter().map(|&i| p.mons[i].2).collect::<Vec<_>>();
        let mode = if doubles { crate::bot::BattleMode::Doubles } else { crate::bot::BattleMode::Singles };
        Sim::new(mode, [team(&teams[0]), team(&teams[1])], [ids(&teams[0]), ids(&teams[1])], book, crate::sim::Field::None)
    }

    fn state(sim: &mut Sim, key: B256, side: usize, mon: usize) -> &mut MonState {
        let cfg = sim.world.Engine.battleConfig.get_mut(&key);
        if side == 0 { &mut cfg.p0States[mon] } else { &mut cfg.p1States[mon] }
    }

    fn slot_active(sim: &mut Sim, key: B256, abs: usize) -> usize {
        Engine::_slotActive(&mut *sim.world.Engine.battleData.get_mut(&key), U256::from(abs as u64)).to::<usize>()
    }

    /// Every mon to 1 HP and 1 below its stamina (so rest regen shows); random speed deltas,
    /// including the cleared sentinel and engineered exact ties. Returns whether a delta moved speed.
    fn perturb(sim: &mut Sim, key: B256, p: &Pool, teams: &[Vec<usize>; 2], actives: &[(usize, usize)], r: &mut Rng) -> bool {
        let mut boosted = false;
        for side in 0..2 {
            for (m, &pi) in teams[side].iter().enumerate() {
                let base = p.mons[pi].0.stats.speed as i32;
                let hp = p.mons[pi].0.stats.hp as i32;
                let d = match r.below(10) {
                    0..=4 => 0,
                    5 => CLEARED_MON_STATE_SENTINEL,
                    6 | 7 => 1 + r.below(80) as i32,
                    _ => -(r.below(base.max(2) as u64 - 1) as i32),
                };
                boosted |= d != 0 && d != CLEARED_MON_STATE_SENTINEL;
                let st = state(sim, key, side, m);
                st.hpDelta = 1 - hp;
                st.staminaDelta = -1;
                st.speedDelta = d;
            }
        }
        if r.chance(15) && actives.len() >= 2 {
            // Exact speed tie between two actives on opposite sides.
            let (s0, m0) = actives[0];
            let (s1, m1) = actives[actives.len() - 1];
            let speed = |sim: &mut Sim, s: usize, m: usize| {
                let d = state(sim, key, s, m).speedDelta;
                p.mons[teams[s][m]].0.stats.speed as i32 + if d == CLEARED_MON_STATE_SENTINEL { 0 } else { d }
            };
            let target = speed(sim, s0, m0);
            let base1 = p.mons[teams[s1][m1]].0.stats.speed as i32;
            state(sim, key, s1, m1).speedDelta = target - base1;
            boosted |= target != base1;
        }
        boosted
    }

    /// Installs a Time Flip (an OnComputeOrder effect) 40% of the time. Returns whether it did.
    fn time_flip(sim: &mut Sim, key: B256, r: &mut Rng) -> bool {
        if !r.chance(40) {
            return false;
        }
        let flip = crate::roster::addr_of("TimeFlip");
        let two = U256::from(2u64);
        Engine::_addEffectInternal(&mut sim.world, key, key, two, two, flip, B256::from(U256::from(5u64)));
        true
    }

    /// A random action for the mon at `mon` on `side`; `bench` = switch targets still free.
    fn choose(p: &Pool, teams: &[Vec<usize>; 2], side: usize, mon: usize, bench: &mut Vec<u8>, r: &mut Rng) -> (u8, Act) {
        let kinds = p.mons[teams[side][mon]].1;
        let roll = r.below(100);
        if roll < 15 {
            return (REST, Act::Rest);
        }
        if roll < 35 && !bench.is_empty() {
            let j = bench.remove(r.below(bench.len() as u64) as usize);
            return (SWITCH_MOVE_INDEX, Act::Switch(j));
        }
        // Lane 1 of Embursa is Heat Beacon (no stamina, no hit): keep it for setup turns.
        let lane = if kinds[0] != Kind::Hit && r.chance(60) {
            0
        } else {
            loop {
                let l = r.below(4) as usize;
                if kinds[l] != Kind::Beacon {
                    break l;
                }
            }
        };
        (lane as u8, Act::Attack(kinds[lane]))
    }

    /// Whether the slot holding `mon` acted, read from the stepped turn.
    fn acted(sim: &mut Sim, after: B256, side: usize, mon: usize, lane_now: usize, act: Act) -> bool {
        let st = state(sim, after, side, mon).clone();
        let d = st.staminaDelta + 1; // stamina change this turn
        match act {
            Act::Switch(_) => lane_now != mon,
            Act::Rest => d >= 1,
            Act::Attack(_) => d < 0 || (!st.isKnockedOut && d <= 0),
        }
    }

    fn turn_rng(s0: u128, s1: u128) -> U256 {
        rt::b256_to_u256(rt::keccak256_abi(&[
            rt::Token::Uint(U256::from(s0), 104),
            rt::Token::Uint(U256::from(s1), 104),
        ]))
    }

    #[derive(Default, Debug)]
    struct Tally {
        samples: u32,
        mismatches: u32,
        /// Samples where the reversed order would have mismatched (the test has teeth here).
        discriminating: u32,
        ties: u32,
        boosted: u32,
        switches: u32,
        dynamic: u32,
        flipped: u32,
    }

    fn singles_model(order: [usize; 2], acts: [Act; 2]) -> [bool; 2] {
        let mut out = [true; 2];
        // Any landed hit KOs someone at 1 HP, and singles skips the second move after any KO.
        if matches!(acts[order[0]], Act::Attack(Kind::Hit | Kind::RockPull)) {
            out[order[1]] = false;
        }
        out
    }

    #[test]
    fn singles_order_matches_engine() {
        let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("..").join("..").join("..");
        let roster = load_roster(&root);
        let book = crate::testutil::book();
        let p = pool(&roster);
        let mut r = Rng(0x5eed_0001);
        let mut t = Tally::default();
        for _game in 0..60 {
            let teams = draft(&p, &mut r);
            let mut sim = sim_for(&p, &teams, false, book);
            let leads = [r.below(4) as u16, r.below(4) as u16];
            sim.execute_turn(SWITCH_MOVE_INDEX, 1, leads[0], SWITCH_MOVE_INDEX, 2, leads[1]);
            let live = sim.battle_key;
            for _ in 0..25 {
                let mut f = sim.snapshot(live);
                let act_mon = [leads[0] as usize, leads[1] as usize];
                // Heat Beacon setup turn: the payoff lane then carries +1 priority.
                let mut beacon = false;
                for side in 0..2 {
                    if teams[side][act_mon[side]] == p.embursa && r.chance(50) {
                        let rest = Some(HypoMove { move_index: REST, salt: 7, extra_data: 0 });
                        let hb = Some(HypoMove { move_index: 1, salt: 9, extra_data: 0 });
                        let g = if side == 0 { sim.apply_hypothetical_from(f, hb, rest) } else { sim.apply_hypothetical_from(f, rest, hb) };
                        sim.dispose_fork(f);
                        f = g;
                        beacon = true;
                    }
                }
                let boosted = perturb(&mut sim, f, &p, &teams, &[(0, act_mon[0]), (1, act_mon[1])], &mut r);
                let flipped = time_flip(&mut sim, f, &mut r);
                let mut mv = [0u8; 2];
                let mut acts = [Act::Rest; 2];
                for side in 0..2 {
                    let mut bench: Vec<u8> = (0..4u8).filter(|&j| j as usize != act_mon[side]).collect();
                    let (m, a) = choose(&p, &teams, side, act_mon[side], &mut bench, &mut r);
                    mv[side] = m;
                    acts[side] = a;
                }
                let extra = |a: Act| if let Act::Switch(j) = a { j as u16 } else { 0 };
                let salts = [r.next() as u128 >> 30, r.next() as u128 >> 30];
                let m0 = Mv { move_index: mv[0], extra_data: extra(acts[0]) };
                let m1 = Mv { move_index: mv[1], extra_data: extra(acts[1]) };

                let first = priority_player(&mut sim, f, m0, m1, turn_rng(salts[0], salts[1])) as usize;
                let tie = singles_first(&mut sim, Seat { cpu: 1 }, f, m1, m0) == First::Tie;
                let predicted = singles_model([first, 1 - first], acts);
                let control = singles_model([1 - first, first], acts);

                let after = sim.apply_hypothetical_from(
                    f,
                    Some(HypoMove { move_index: m0.move_index, salt: salts[0], extra_data: m0.extra_data }),
                    Some(HypoMove { move_index: m1.move_index, salt: salts[1], extra_data: m1.extra_data }),
                );
                let ctx = Engine::getBattleContext(&mut sim.world, after);
                let now = [ctx.p0ActiveMonIndex as usize, ctx.p1ActiveMonIndex as usize];
                // Singles grants a rester its regen even when it was knocked out before acting, so a
                // rest side reads as the model says and only the other side carries the evidence.
                let observed: [bool; 2] = std::array::from_fn(|side| {
                    if acts[side] == Act::Rest {
                        predicted[side]
                    } else {
                        acted(&mut sim, after, side, act_mon[side], now[side], acts[side])
                    }
                });
                let control: [bool; 2] = std::array::from_fn(|side| if acts[side] == Act::Rest { predicted[side] } else { control[side] });
                t.samples += 1;
                if observed != predicted {
                    t.mismatches += 1;
                    eprintln!("MISMATCH acts={acts:?} first={first} predicted={predicted:?} observed={observed:?}");
                }
                if observed != control {
                    t.discriminating += 1;
                    t.ties += tie as u32;
                    t.boosted += boosted as u32;
                    t.switches += acts.iter().any(|a| matches!(a, Act::Switch(_))) as u32;
                    t.dynamic += (beacon || acts.contains(&Act::Attack(Kind::RockPull))) as u32;
                    t.flipped += flipped as u32;
                }
                sim.dispose_fork(after);
                sim.dispose_fork(f);
            }
        }
        eprintln!("singles parity: {t:?}");
        assert_eq!(t.mismatches, 0, "{t:?}");
        for (n, what) in [(t.ties, "speed ties"), (t.boosted, "boosted speed"), (t.switches, "switches"), (t.dynamic, "dynamic priority"), (t.flipped, "Time Flip")] {
            assert!(n >= 20, "too few discriminating {what} samples: {t:?}");
        }
    }

    #[test]
    fn doubles_order_matches_engine() {
        let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("..").join("..").join("..");
        let roster = load_roster(&root);
        let book = crate::testutil::book();
        let p = pool(&roster);
        let mut r = Rng(0x5eed_0002);
        let mut t = Tally::default();
        for _game in 0..60 {
            let teams = draft(&p, &mut r);
            let mut sim = sim_for(&p, &teams, true, book);
            let lead = |r: &mut Rng| {
                let a = r.below(4) as u16;
                let b = (a + 1 + r.below(3) as u16) % 4;
                (a, b)
            };
            let (l0, l1) = (lead(&mut r), lead(&mut r));
            sim.execute_slot_turn(pack_side(SWITCH_MOVE_INDEX, l0.0, SWITCH_MOVE_INDEX, l0.1, 3), pack_side(SWITCH_MOVE_INDEX, l1.0, SWITCH_MOVE_INDEX, l1.1, 4));
            let live = sim.battle_key;
            let mon_at: [usize; 4] = std::array::from_fn(|s| slot_active(&mut sim, live, s));
            for _ in 0..25 {
                let mut f = sim.snapshot(live);
                let enemy = |s: usize, r: &mut Rng| (if s < 2 { 2 } else { 0 }) + r.below(2) as usize;
                let target_bits = |t: usize| ((1u16 << t) << 12) as u16;
                let mut beacon = false;
                for s in 0..4 {
                    if teams[s >> 1][mon_at[s]] == p.embursa && r.chance(50) {
                        let mut lanes = [(REST, 0u16); 4];
                        lanes[s] = (1, target_bits(enemy(s, &mut r)));
                        let g = sim.apply_hypothetical_slot(
                            f,
                            pack_side(lanes[0].0, lanes[0].1, lanes[1].0, lanes[1].1, 5),
                            pack_side(lanes[2].0, lanes[2].1, lanes[3].0, lanes[3].1, 6),
                        );
                        sim.dispose_fork(f);
                        f = g;
                        beacon = true;
                    }
                }
                let actives: Vec<(usize, usize)> = (0..4).map(|s| (s >> 1, mon_at[s])).collect();
                let boosted = perturb(&mut sim, f, &p, &teams, &actives, &mut r);
                let flipped = time_flip(&mut sim, f, &mut r);
                let mut lanes = [(REST, 0u16); 4];
                let mut acts = [Act::Rest; 4];
                let mut targets = [0usize; 4];
                let mut bench: [Vec<u8>; 2] = std::array::from_fn(|side| {
                    (0..4u8).filter(|&j| j as usize != mon_at[side * 2] && j as usize != mon_at[side * 2 + 1]).collect()
                });
                for s in 0..4 {
                    let (m, a) = choose(&p, &teams, s >> 1, mon_at[s], &mut bench[s >> 1], &mut r);
                    targets[s] = enemy(s, &mut r);
                    lanes[s] = (m, if let Act::Switch(j) = a { j as u16 } else { target_bits(targets[s]) });
                    acts[s] = a;
                }
                let salts = [r.next() as u128 >> 30, r.next() as u128 >> 30];
                let side0 = pack_side(lanes[0].0, lanes[0].1, lanes[1].0, lanes[1].1, salts[0]);
                let side1 = pack_side(lanes[2].0, lanes[2].1, lanes[3].0, lanes[3].1, salts[1]);
                let rng = turn_rng(salts[0], salts[1]);

                // Walk the oracle's picks, knocking out what each landed action hits.
                let model = |sim: &mut Sim, reverse: bool| -> [bool; 4] {
                    let mut lane_mon = mon_at;
                    let mut ko = [[false; 4]; 2];
                    let mut done = [false; 4];
                    let mut out = 0u8;
                    let mut picker = slot_picker(sim, f, side0, side1, rng);
                    let order: Vec<u8> = if reverse {
                        let mut o = slot_order(sim, f, side0, side1, rng);
                        o.reverse();
                        o
                    } else {
                        Vec::new()
                    };
                    let mut k = 0;
                    loop {
                        let s = if reverse {
                            match order[k..].iter().find(|&&s| out & (1 << s) == 0) {
                                Some(&s) => s as usize,
                                None => break,
                            }
                        } else {
                            match picker.next(sim, f, out) {
                                Some(s) => s as usize,
                                None => break,
                            }
                        };
                        if reverse {
                            k = order.iter().position(|&x| x as usize == s).unwrap() + 1;
                        }
                        done[s] = true;
                        let (side, foe) = (s >> 1, 1 - (s >> 1));
                        let tgt = targets[s];
                        let tgt_alive = !ko[foe][lane_mon[tgt]];
                        match acts[s] {
                            Act::Switch(j) => lane_mon[s] = j as usize,
                            Act::Attack(Kind::Hit) if tgt_alive => ko[foe][lane_mon[tgt]] = true,
                            Act::Attack(Kind::RockPull) if tgt_alive => {
                                if matches!(acts[tgt], Act::Switch(_)) {
                                    ko[foe][lane_mon[tgt]] = true;
                                } else {
                                    ko[side][lane_mon[s]] = true;
                                }
                            }
                            _ => {}
                        }
                        for x in 0..4 {
                            if !done[x] && ko[x >> 1][lane_mon[x]] {
                                out |= 1 << x;
                            }
                        }
                    }
                    done
                };
                let predicted = model(&mut sim, false);
                let control = model(&mut sim, true);

                let after = sim.apply_hypothetical_slot(f, side0, side1);
                let observed: [bool; 4] =
                    std::array::from_fn(|s| {
                        let now = slot_active(&mut sim, after, s);
                        acted(&mut sim, after, s >> 1, mon_at[s], now, acts[s])
                    });
                t.samples += 1;
                if observed != predicted {
                    t.mismatches += 1;
                    eprintln!("MISMATCH acts={acts:?} targets={targets:?} predicted={predicted:?} observed={observed:?}");
                }
                if observed != control {
                    t.discriminating += 1;
                    let spd = |sim: &mut Sim, s: usize| {
                        let d = state(sim, f, s >> 1, mon_at[s]).speedDelta;
                        p.mons[teams[s >> 1][mon_at[s]]].0.stats.speed as i32 + if d == CLEARED_MON_STATE_SENTINEL { 0 } else { d }
                    };
                    let speeds: Vec<i32> = (0..4).map(|s| spd(&mut sim, s)).collect();
                    t.ties += (0..4).any(|a| (a + 1..4).any(|b| speeds[a] == speeds[b])) as u32;
                    t.boosted += boosted as u32;
                    t.switches += acts.iter().any(|a| matches!(a, Act::Switch(_))) as u32;
                    t.dynamic += (beacon || acts.contains(&Act::Attack(Kind::RockPull))) as u32;
                    t.flipped += flipped as u32;
                }
                sim.dispose_fork(after);
                sim.dispose_fork(f);
            }
        }
        eprintln!("doubles parity: {t:?}");
        assert_eq!(t.mismatches, 0, "{t:?}");
        for (n, what) in [(t.ties, "speed ties"), (t.boosted, "boosted speed"), (t.switches, "switches"), (t.dynamic, "dynamic priority"), (t.flipped, "Time Flip")] {
            assert!(n >= 20, "too few discriminating {what} samples: {t:?}");
        }
    }
}
