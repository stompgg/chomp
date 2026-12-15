//! Idle check — is a pilot's idling at full stamina a mistake?
//!
//! An IDLE turn: the mover is at max stamina and either rests or uses a regular move that changes
//! nothing (same full-state signature as resting). At sampled idle turns, the turn is replayed with
//! the idle action and with each legal damaging move (same opponent move and salts), and each
//! branch is played to the end with the same pilots from several rollout seeds.
//!
//! Split-sample, so picking the best alternative does not inflate its score: rollout seeds A pick
//! the best damaging alternative per event, disjoint seeds B score idle vs that pick.
//!
//!   CHOMP_ROOT=../.. ./target/release/idlecheck --games 1500 --per-mon 120 --pilot search-d1

use chomp_engine::Enums::MoveClass;
use chomp_rt::B256;
use chomp_strategies::arena::build_specs_with;
use chomp_strategies::audit::signature;
use chomp_strategies::bot::BotConfig;
use chomp_strategies::bots;
use chomp_strategies::game::{play_game_hooked, rollout_from, BotName};
use chomp_strategies::roster::{self, load_roster};
use chomp_strategies::sim::{HypoMove, Sim};
use chomp_strategies::view::{
    active_mon_indices, mon_current_stamina, move_slot, slot_move_class, Seat, VCPU, VOPP,
};
use std::collections::BTreeMap;
use std::path::PathBuf;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::Mutex;

fn arg(args: &[String], flag: &str) -> Option<String> {
    args.iter().position(|a| a == flag).and_then(|i| args.get(i + 1)).cloned()
}
fn arg_u(args: &[String], flag: &str, def: u64) -> u64 {
    match arg(args, flag) {
        Some(v) if v.starts_with("0x") => u64::from_str_radix(&v[2..], 16).unwrap_or(def),
        Some(v) => v.parse().unwrap_or(def),
        None => def,
    }
}

const OBS: Seat = Seat { cpu: 1 };
const SEEDS_A: u32 = 4;
const SEEDS_B: u32 = 4;
const PER_GAME_CAP: usize = 2;

#[derive(Default, Clone)]
struct Ev {
    idle_b: f64,
    best_b: f64,
    rest_chosen: bool,
    /// Baselight level at the decision (0 for mons without it); breakdown key in `--move` mode.
    level: u8,
}

/// Mover-side win fraction over `seeds` rollouts after replaying this turn with `mine` for `side`.
fn branch_score(
    sim: &mut Sim,
    side: usize,
    mine: (u8, u16),
    other: Option<(u8, u16)>,
    salts: [u128; 2],
    pilot: BotName,
    seed0: u32,
    seeds: u32,
) -> f64 {
    let mut mv: [Option<HypoMove>; 2] = [None, None];
    mv[side] = Some(HypoMove { move_index: mine.0, salt: salts[side], extra_data: mine.1 });
    if let Some((oi, oe)) = other {
        mv[1 - side] = Some(HypoMove { move_index: oi, salt: salts[1 - side], extra_data: oe });
    }
    let fork = sim.apply_hypothetical(mv[0], mv[1]);
    let live = sim.battle_key;
    sim.battle_key = fork;
    let mut wins = 0.0;
    for k in 0..seeds {
        let w = rollout_from(
            sim,
            [(pilot, BotConfig::default()), (pilot, BotConfig::default())],
            None,
            seed0.wrapping_add(k),
            300,
        );
        wins += match w {
            Some(w) if w as usize == side => 1.0,
            Some(_) => 0.0,
            None => 0.5,
        };
    }
    sim.battle_key = live;
    sim.dispose_fork(fork);
    wins / seeds as f64
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let games = arg_u(&args, "--games", 1500) as usize;
    let per_mon = arg_u(&args, "--per-mon", 120) as usize;
    // Only sample (and report) this mon's idle turns.
    let only_mon = arg(&args, "--mon");
    // `--move NAME`: instead of idle turns, test every turn the mon CHOSE this move (any stamina,
    // effective or not): chosen move vs the best damaging alternative, same split-sample rollouts.
    let only_move = arg(&args, "--move");
    let wseed = arg_u(&args, "--seed", 0xbeefcafe) as u32;
    let seed_base = arg_u(&args, "--seed-base", 10_000) as u32;
    let threads =
        arg_u(&args, "--threads", std::thread::available_parallelism().map(|n| n.get() as u64).unwrap_or(4))
            as usize;
    let pilot_arg = arg(&args, "--pilot").unwrap_or_else(|| "search-d1".to_string());
    let pilot: BotName = bots::NAMES.iter().copied().find(|n| *n == pilot_arg).expect("--pilot");

    let chomp_root = std::env::var("CHOMP_ROOT").map(PathBuf::from).unwrap_or_else(|_| {
        PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("..").join("..").join("..")
    });
    let roster = load_roster(&chomp_root);
    let book = roster::address_book();
    let (specs, _) = build_specs_with(&roster, games, wseed, seed_base, &[(pilot, pilot)]);

    let events: Mutex<BTreeMap<u32, Vec<Ev>>> = Mutex::new(BTreeMap::new());
    let idle_turns: Mutex<BTreeMap<u32, (u64, u64)>> = Mutex::new(BTreeMap::new()); // (idle, full-stamina turns)
    let next = AtomicUsize::new(0);

    std::thread::scope(|s| {
        for _ in 0..threads.max(1) {
            s.spawn(|| loop {
                let i = next.fetch_add(1, Ordering::Relaxed);
                if i >= specs.len() {
                    break;
                }
                let spec = &specs[i];
                let mut taken = 0usize;
                let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                    play_game_hooked(spec, &book, false, |sim, t, moves, salts| {
                        let bk: B256 = sim.battle_key;
                        let (a0, a1) = active_mon_indices(sim, OBS, bk);
                        for side in 0..2usize {
                            let Some(mv) = moves[side] else { continue };
                            let (active, ids, vp) =
                                if side == 0 { (a0, &spec.p0_ids, VOPP) } else { (a1, &spec.p1_ids, VCPU) };
                            let Some(&id) = ids.get(active) else { continue };
                            if only_mon.as_ref().is_some_and(|m| *m != roster.mon_name(id)) {
                                continue;
                            }
                            let base = roster.mon_by_id(id).map(|m| m.stats.stamina as i64).unwrap_or(5);
                            let move_mode = only_move.is_some();
                            if move_mode {
                                let chose = mv.move_index < 4
                                    && only_move.as_deref() == Some(roster.move_name(id, mv.move_index).as_str());
                                if !chose {
                                    continue;
                                }
                            } else if mon_current_stamina(sim, OBS, bk, vp, active) < base {
                                continue;
                            }
                            let other = moves[1 - side].map(|m| (m.move_index, m.extra_data));
                            // Is the chosen action idle?
                            let idle = move_mode || match mv.move_index {
                                126 => true,
                                0..=3 => {
                                    let mk = |mine: (u8, u16)| {
                                        let mut a: [Option<HypoMove>; 2] = [None, None];
                                        a[side] = Some(HypoMove { move_index: mine.0, salt: salts[side], extra_data: mine.1 });
                                        if let Some((oi, oe)) = other {
                                            a[1 - side] = Some(HypoMove { move_index: oi, salt: salts[1 - side], extra_data: oe });
                                        }
                                        a
                                    };
                                    let [x0, x1] = mk((mv.move_index, mv.extra_data));
                                    let fa = sim.apply_hypothetical(x0, x1);
                                    let sa = signature(sim, fa, Some((vp, active)));
                                    sim.dispose_fork(fa);
                                    let [y0, y1] = mk((126, 0));
                                    let fb = sim.apply_hypothetical(y0, y1);
                                    let sb = signature(sim, fb, Some((vp, active)));
                                    sim.dispose_fork(fb);
                                    sa == sb
                                }
                                _ => false,
                            };
                            {
                                let mut it = idle_turns.lock().unwrap();
                                let e = it.entry(id).or_default();
                                e.1 += 1;
                                if idle {
                                    e.0 += 1;
                                }
                            }
                            if !idle || taken >= PER_GAME_CAP {
                                continue;
                            }
                            if events.lock().unwrap().get(&id).map(|v| v.len()).unwrap_or(0) >= per_mon {
                                continue;
                            }
                            // Legal damaging alternatives.
                            let phys = chomp_rt::U256::from(side as u64);
                            let mut alts: Vec<u8> = Vec::new();
                            for lane in 0..4u8 {
                                let Some(w) = move_slot(sim, OBS, bk, vp, active, lane as usize) else { continue };
                                if !matches!(slot_move_class(sim, bk, w), MoveClass::Physical | MoveClass::Special) {
                                    continue;
                                }
                                if sim.validate_move(bk, phys, lane, 0) {
                                    alts.push(lane);
                                }
                            }
                            if alts.is_empty() {
                                continue;
                            }
                            taken += 1;
                            let seed_a = spec.seed.wrapping_mul(7919).wrapping_add(t * 31);
                            let seed_b = seed_a.wrapping_add(1_000_003);
                            let mine = (mv.move_index, mv.extra_data);
                            let mut best = (alts[0], -1.0f64);
                            for &lane in &alts {
                                let sc = branch_score(sim, side, (lane, 0), other, salts, pilot, seed_a, SEEDS_A);
                                if sc > best.1 {
                                    best = (lane, sc);
                                }
                            }
                            let idle_b = branch_score(sim, side, mine, other, salts, pilot, seed_b, SEEDS_B);
                            let best_b = branch_score(sim, side, (best.0, 0), other, salts, pilot, seed_b, SEEDS_B);
                            let level = {
                                let a = chomp_strategies::roster::addr_of("Baselight");
                                let (effs, _) = chomp_engine::Engine::getEffects(
                                    &mut sim.world, bk, chomp_rt::U256::from(side as u64), chomp_rt::U256::from(active as u64),
                                );
                                effs.iter()
                                    .find(|e| e.effect == a)
                                    .map(|e| u8::try_from(chomp_rt::U256::from_be_bytes::<32>(e.data.0) & chomp_rt::U256::from(0xFFu64)).unwrap_or(0))
                                    .unwrap_or(0)
                            };
                            events.lock().unwrap().entry(id).or_default().push(Ev {
                                idle_b,
                                best_b,
                                rest_chosen: mv.move_index == 126,
                                level,
                            });
                        }
                    })
                }));
            });
        }
    });

    let events = events.into_inner().unwrap();
    if only_move.is_some() {
        println!("# --move {:?}: chosen-move win% vs best-attack win% by Baselight level", only_move);
        for (id, ev) in &events {
            for lvl in 0..=3u8 {
                let sel: Vec<&Ev> = ev.iter().filter(|e| e.level == lvl).collect();
                if sel.is_empty() {
                    continue;
                }
                let n = sel.len() as f64;
                let d: Vec<f64> = sel.iter().map(|e| e.best_b - e.idle_b).collect();
                let md = d.iter().sum::<f64>() / n;
                let var = d.iter().map(|x| (x - md) * (x - md)).sum::<f64>() / (n - 1.0).max(1.0);
                println!(
                    "{}\tlevel {}\tn {}\tchosen {:.1}%\tbest attack {:.1}%\tdelta {:+.1} ± {:.1}",
                    roster.mon_name(*id),
                    lvl,
                    sel.len(),
                    100.0 * sel.iter().map(|e| e.idle_b).sum::<f64>() / n,
                    100.0 * sel.iter().map(|e| e.best_b).sum::<f64>() / n,
                    100.0 * md,
                    100.0 * (var / n).sqrt()
                );
            }
        }
    }
    let idle_turns = idle_turns.into_inner().unwrap();
    println!("# pilot={} games={} per-mon cap={} rollouts A/B={}/{}", pilot, games, per_mon, SEEDS_A, SEEDS_B);
    println!("mon\tidle%_of_full_stamina_turns\tevents\trest_share\tidle_win%\tbest_attack_win%\tdelta_pts\tse_pts");
    for (id, (idle, full)) in &idle_turns {
        let ev = events.get(id).cloned().unwrap_or_default();
        let n = ev.len().max(1) as f64;
        let mi = ev.iter().map(|e| e.idle_b).sum::<f64>() / n;
        let mb = ev.iter().map(|e| e.best_b).sum::<f64>() / n;
        let d: Vec<f64> = ev.iter().map(|e| e.best_b - e.idle_b).collect();
        let md = d.iter().sum::<f64>() / n;
        let var = d.iter().map(|x| (x - md) * (x - md)).sum::<f64>() / (n - 1.0).max(1.0);
        println!(
            "{}\t{:.1}\t{}\t{:.2}\t{:.1}\t{:.1}\t{:+.1}\t{:.1}",
            roster.mon_name(*id),
            100.0 * *idle as f64 / (*full).max(1) as f64,
            ev.len(),
            ev.iter().filter(|e| e.rest_chosen).count() as f64 / n,
            100.0 * mi,
            100.0 * mb,
            100.0 * md,
            100.0 * (var / n).sqrt()
        );
    }
}
