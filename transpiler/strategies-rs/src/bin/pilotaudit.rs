//! Pilot audit — finds actions a bot takes that do nothing.
//!
//! For every regular move (lanes 0-3) a pilot picks, the turn is replayed twice on forks with the
//! same opponent move and salts: once with the chosen move, once with the mover resting instead.
//! If the two resulting states match on everything except the mover's own stamina (HP, stamina,
//! stat deltas, status and effect counts of every mon on both sides, actives, KOs, global effects),
//! the move was WASTED: it achieved nothing resting would not have (and resting regens +1 more).
//!
//! Also tallies each mon's action mix and rests taken at full stamina.
//!
//!   CHOMP_ROOT=../.. ./target/release/pilotaudit --games 2000 --pilot search-shipped
//!
//! Approximation: state a move keeps only in globalKV (no effect entry) is not compared, so a
//! KV-only setup move can read as wasted on the turn it is used.

use chomp_engine::Engine;
use chomp_rt::{B256, U256};
use chomp_strategies::arena::build_specs_with;
use chomp_strategies::bots;
use chomp_strategies::game::{play_game_hooked, BotName};
use chomp_strategies::roster::{self, load_roster};
use chomp_strategies::audit::signature;
use chomp_strategies::sim::HypoMove;
use chomp_engine::Enums::MoveClass;
use chomp_strategies::view::{
    active_mon_indices, ko_bitmap, mon_current_stamina, mon_skip_turn, mon_state, move_slot, slot_move_class,
    team_size, Seat, VCPU, VOPP,
};
use std::collections::BTreeMap;
use std::path::PathBuf;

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

#[derive(Default, Clone)]
struct MoveTally {
    uses: u64,
    wasted: u64,
    // causes of `wasted`: turn skipped (sleep/zap/skip flag), mover KO'd this turn,
    // damaging move with no effect (miss/immunity/target gone), non-damaging no-op (pilot error)
    skipped: u64,
    died: u64,
    dmg_noop: u64,
    status_noop: u64,
    // status no-ops taken below max stamina (resting would have gained stamina): the costly ones
    status_noop_costly: u64,
}

#[derive(Default, Clone)]
struct MonTally {
    turns: u64,
    rests: u64,
    rests_full: u64,
    switches: u64,
    moves: BTreeMap<usize, MoveTally>,
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let games = arg_u(&args, "--games", 2000) as usize;
    let wseed = arg_u(&args, "--seed", 0xbeefcafe) as u32;
    let seed_base = arg_u(&args, "--seed-base", 10_000) as u32;
    let threads =
        arg_u(&args, "--threads", std::thread::available_parallelism().map(|n| n.get() as u64).unwrap_or(4))
            as usize;
    let pilot_arg = arg(&args, "--pilot").unwrap_or_else(|| "search-shipped".to_string());
    let pilot: BotName = bots::NAMES.iter().copied().find(|n| *n == pilot_arg).expect("--pilot");

    let chomp_root = std::env::var("CHOMP_ROOT").map(PathBuf::from).unwrap_or_else(|_| {
        PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("..").join("..").join("..")
    });
    let roster = load_roster(&chomp_root);
    let book = roster::address_book();
    let (specs, _) = build_specs_with(&roster, games, wseed, seed_base, &[(pilot, pilot)]);

    let run_one = |i: usize| -> BTreeMap<u32, MonTally> {
        let spec = &specs[i];
        let mut out: BTreeMap<u32, MonTally> = BTreeMap::new();
        let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            play_game_hooked(spec, &book, false, |sim, _t, moves, salts| {
                let bk: B256 = sim.battle_key;
                let (a0, a1) = active_mon_indices(sim, OBS, bk);
                for side in 0..2usize {
                    let Some(mv) = moves[side] else { continue };
                    let (active, ids, vp) = if side == 0 { (a0, &spec.p0_ids, VOPP) } else { (a1, &spec.p1_ids, VCPU) };
                    let Some(&id) = ids.get(active) else { continue };
                    let t = out.entry(id).or_default();
                    t.turns += 1;
                    match mv.move_index {
                        125 => t.switches += 1,
                        0..=3 => {
                            let hm = |s: usize, idx: u8, ex: u16| {
                                moves[s].map(|_| HypoMove { move_index: idx, salt: salts[s], extra_data: ex })
                            };
                            let other = 1 - side;
                            let om = moves[other].map(|m| (m.move_index, m.extra_data));
                            let mk = |mine: (u8, u16)| -> [Option<HypoMove>; 2] {
                                let mut a = [None, None];
                                a[side] = hm(side, mine.0, mine.1);
                                if let Some((oi, oe)) = om {
                                    a[other] = hm(other, oi, oe);
                                }
                                a
                            };
                            let [p0a, p1a] = mk((mv.move_index, mv.extra_data));
                            let fa = sim.apply_hypothetical(p0a, p1a);
                            let sa = signature(sim, fa, Some((vp, active)));
                            let sta_chosen = mon_current_stamina(sim, OBS, fa, vp, active);
                            sim.dispose_fork(fa);
                            let [p0b, p1b] = mk((126, 0));
                            let fb = sim.apply_hypothetical(p0b, p1b);
                            let sb = signature(sim, fb, Some((vp, active)));
                            let sta_rest = mon_current_stamina(sim, OBS, fb, vp, active);
                            sim.dispose_fork(fb);
                            let wasted = sa == sb;
                            let mut cause = 0u8;
                            if wasted {
                                let pre_status = u64::try_from(Engine::getMonStatusClass(
                                    &mut sim.world,
                                    bk,
                                    U256::from(side as u64),
                                    U256::from(active as u64),
                                ))
                                .unwrap_or(0);
                                let fa2 = sim.apply_hypothetical(p0a, p1a);
                                let died = ko_bitmap(sim, OBS, fa2, vp) & (1u32 << active) != 0;
                                sim.dispose_fork(fa2);
                                let dmg = move_slot(sim, OBS, bk, vp, active, mv.move_index as usize)
                                    .map(|w| matches!(slot_move_class(sim, bk, w), MoveClass::Physical | MoveClass::Special))
                                    .unwrap_or(false);
                                cause = if mon_skip_turn(sim, OBS, bk, vp, active) || pre_status == 3 || pre_status == 5 {
                                    1
                                } else if died {
                                    2
                                } else if dmg {
                                    3
                                } else {
                                    4
                                };
                            }
                            let e = t.moves.entry(mv.move_index as usize).or_default();
                            e.uses += 1;
                            if wasted {
                                e.wasted += 1;
                                match cause {
                                    1 => e.skipped += 1,
                                    2 => e.died += 1,
                                    3 => e.dmg_noop += 1,
                                    _ => {
                                        e.status_noop += 1;
                                        // Costly = resting would actually have ended the turn with more
                                        // stamina (regen caps at max, so a cheap no-op near max is free).
                                        if sta_rest > sta_chosen {
                                            e.status_noop_costly += 1;
                                        }
                                    }
                                }
                            }
                        }
                        _ => {
                            t.rests += 1;
                            let base = roster.mon_by_id(id).map(|m| m.stats.stamina as i64).unwrap_or(5);
                            if mon_current_stamina(sim, OBS, bk, vp, active) >= base {
                                t.rests_full += 1;
                            }
                        }
                    }
                }
            });
        }));
        out
    };

    let n = specs.len();
    let merged: BTreeMap<u32, MonTally> = {
        let acc = std::sync::Mutex::new(BTreeMap::<u32, MonTally>::new());
        let next = std::sync::atomic::AtomicUsize::new(0);
        std::thread::scope(|s| {
            for _ in 0..threads.max(1) {
                s.spawn(|| loop {
                    let i = next.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
                    if i >= n {
                        break;
                    }
                    let r = run_one(i);
                    let mut a = acc.lock().unwrap();
                    for (id, t) in r {
                        let m = a.entry(id).or_default();
                        m.turns += t.turns;
                        m.rests += t.rests;
                        m.rests_full += t.rests_full;
                        m.switches += t.switches;
                        for (lane, mt) in t.moves {
                            let e = m.moves.entry(lane).or_default();
                            e.uses += mt.uses;
                            e.wasted += mt.wasted;
                            e.skipped += mt.skipped;
                            e.died += mt.died;
                            e.dmg_noop += mt.dmg_noop;
                            e.status_noop += mt.status_noop;
                            e.status_noop_costly += mt.status_noop_costly;
                        }
                    }
                });
            }
        });
        acc.into_inner().unwrap()
    };

    println!("# pilot={} games={} seed={:#x}", pilot, games, wseed);
    println!("mon\tmove\tuse%\twasted%\tskipped%\tdied%\tdmg_noop%\tstatus_noop%\tcostly_noop%\t(all % of uses)");
    for (id, t) in &merged {
        let name = roster.mon_name(*id);
        let pct = |x: u64| 100.0 * x as f64 / t.turns.max(1) as f64;
        for (lane, mt) in &t.moves {
            let u = |x: u64| 100.0 * x as f64 / mt.uses.max(1) as f64;
            println!(
                "{}\t{}\t{:.1}\t{:.1}\t{:.1}\t{:.1}\t{:.1}\t{:.1}\t{:.1}",
                name,
                roster.move_name(*id, *lane as u8),
                pct(mt.uses),
                u(mt.wasted),
                u(mt.skipped),
                u(mt.died),
                u(mt.dmg_noop),
                u(mt.status_noop),
                u(mt.status_noop_costly)
            );
        }
        println!(
            "{}\t(rest)\t{:.1}\tfull-stamina rests {:.1}% of rests\t\n{}\t(switch)\t{:.1}\t\t",
            name,
            pct(t.rests),
            100.0 * t.rests_full as f64 / t.rests.max(1) as f64,
            name,
            pct(t.switches)
        );
    }
}
