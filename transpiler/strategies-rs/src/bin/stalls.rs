//! Stalls — games that hit the turn cap, and the standoff that caused them.
//!
//! For every game that reaches the cap, reports the two actives at the end and how many final
//! turns were BOTH sides resting. Aggregates the matchups that stall most.
//!
//!   CHOMP_ROOT=../.. ./target/release/stalls --games 3000 --pilot search-shipped

use chomp_rt::B256;
use chomp_strategies::arena::build_specs_with;
use chomp_strategies::bots;
use chomp_strategies::game::{play_game_hooked, BotName};
use chomp_strategies::roster::{self, load_roster};
use chomp_strategies::view::{active_mon_indices, Seat};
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

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let games = arg_u(&args, "--games", 3000) as usize;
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

    // matchup (sorted names) -> (count, total mutual-rest tail turns)
    let stalls: Mutex<BTreeMap<String, (u32, u64)>> = Mutex::new(BTreeMap::new());
    let finished = AtomicUsize::new(0);
    let capped = AtomicUsize::new(0);
    let next = AtomicUsize::new(0);
    std::thread::scope(|s| {
        for _ in 0..threads.max(1) {
            s.spawn(|| loop {
                let i = next.fetch_add(1, Ordering::Relaxed);
                if i >= specs.len() {
                    break;
                }
                let spec = &specs[i];
                let mut tail = 0u64; // consecutive turns where both sides rested
                let mut last_actives = (0usize, 0usize);
                let r = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                    play_game_hooked(spec, &book, false, |sim, _t, moves, _salts| {
                        let bk: B256 = sim.battle_key;
                        last_actives = active_mon_indices(sim, Seat { cpu: 1 }, bk);
                        let both_rest = moves.iter().all(|m| m.map(|m| m.move_index == 126).unwrap_or(false));
                        tail = if both_rest { tail + 1 } else { 0 };
                    })
                }));
                let Ok(out) = r else { continue };
                finished.fetch_add(1, Ordering::Relaxed);
                if out.winner_seat.is_none() {
                    capped.fetch_add(1, Ordering::Relaxed);
                    let a = roster.mon_name(spec.p0_ids[last_actives.0]);
                    let b = roster.mon_name(spec.p1_ids[last_actives.1]);
                    let key = if a <= b { format!("{a} vs {b}") } else { format!("{b} vs {a}") };
                    let mut st = stalls.lock().unwrap();
                    let e = st.entry(key).or_default();
                    e.0 += 1;
                    e.1 += tail;
                }
            });
        }
    });
    let f = finished.load(Ordering::Relaxed);
    let c = capped.load(Ordering::Relaxed);
    println!("# pilot={} games={} capped(draw)={} ({:.2}%)", pilot, f, c, 100.0 * c as f64 / f.max(1) as f64);
    let mut v: Vec<(String, (u32, u64))> = stalls.into_inner().unwrap().into_iter().collect();
    v.sort_by(|a, b| b.1 .0.cmp(&a.1 .0));
    println!("final_actives\tgames\tavg_mutual_rest_tail_turns");
    for (k, (n, tail)) in v {
        println!("{}\t{}\t{:.0}", k, n, tail as f64 / n as f64);
    }
}
