//! Head-to-head — bot A vs bot B, every random draft played twice with seats swapped (same teams,
//! same seed), blind. Reports A's score (draw = 0.5) with a standard error over draft pairs, so
//! seat and draft luck cancel within each pair.
//!
//!   CHOMP_ROOT=../.. ./target/release/h2h --a search-shipped-v2 --b search-shipped --games 3000

use chomp_strategies::arena::build_specs_with;
use chomp_strategies::bots;
use chomp_strategies::game::{play_game, BotName, GameSpec};
use chomp_strategies::roster::{self, load_roster};
use std::path::PathBuf;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::Mutex;

fn arg(args: &[String], flag: &str) -> Option<String> {
    args.iter().position(|a| a == flag).and_then(|i| args.get(i + 1)).cloned()
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let games: usize = arg(&args, "--games").map(|v| v.parse().unwrap()).unwrap_or(2000);
    let seed: u32 = arg(&args, "--seed").map(|v| u32::from_str_radix(v.trim_start_matches("0x"), 16).unwrap()).unwrap_or(0xbeefcafe);
    let threads: usize = arg(&args, "--threads")
        .map(|v| v.parse().unwrap())
        .unwrap_or_else(|| std::thread::available_parallelism().map(|n| n.get()).unwrap_or(4));
    let pick = |flag: &str| -> BotName {
        let v = arg(&args, flag).unwrap_or_else(|| panic!("{flag} BOT"));
        bots::NAMES.iter().copied().find(|n| *n == v).unwrap_or_else(|| panic!("unknown bot {v}"))
    };
    let (a, b) = (pick("--a"), pick("--b"));
    let chomp_root = std::env::var("CHOMP_ROOT").map(PathBuf::from).unwrap_or_else(|_| {
        PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("..").join("..").join("..")
    });
    let roster = load_roster(&chomp_root);
    let book = roster::address_book();
    // (p1, p0) pairs: A on p1 for the base draft; the twin swaps strategies on the same draft.
    let (base, _) = build_specs_with(&roster, games, seed, 10_000, &[(a, b)]);
    let twins: Vec<(GameSpec, GameSpec)> = base
        .into_iter()
        .map(|s| {
            let mut t = s.clone();
            t.p0_strategy = s.p1_strategy;
            t.p1_strategy = s.p0_strategy;
            (s, t)
        })
        .collect();

    let scores: Mutex<Vec<Option<f64>>> = Mutex::new(vec![None; twins.len()]);
    let draws = AtomicUsize::new(0);
    let next = AtomicUsize::new(0);
    std::thread::scope(|s| {
        for _ in 0..threads.max(1) {
            s.spawn(|| loop {
                let i = next.fetch_add(1, Ordering::Relaxed);
                if i >= twins.len() {
                    break;
                }
                let (g1, g2) = &twins[i];
                let r = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                    let o1 = play_game(g1, &book, false); // A is p1
                    let o2 = play_game(g2, &book, false); // A is p0
                    let sc = |w: Option<u8>, a_seat: u8| match w {
                        Some(x) if x == a_seat => 1.0,
                        Some(_) => 0.0,
                        None => 0.5,
                    };
                    let d = o1.winner_seat.is_none() as usize + o2.winner_seat.is_none() as usize;
                    ((sc(o1.winner_seat, 1) + sc(o2.winner_seat, 0)) / 2.0, d)
                }));
                if let Ok((v, d)) = r {
                    draws.fetch_add(d, Ordering::Relaxed);
                    scores.lock().unwrap()[i] = Some(v);
                }
            });
        }
    });
    let v: Vec<f64> = scores.into_inner().unwrap().into_iter().flatten().collect();
    let n = v.len() as f64;
    let m = v.iter().sum::<f64>() / n;
    let var = v.iter().map(|x| (x - m) * (x - m)).sum::<f64>() / (n - 1.0).max(1.0);
    println!(
        "{a} vs {b}: {:.2}% ± {:.2} (1 SE) over {} draft pairs ({} games), draws {}, errors {}",
        100.0 * m,
        100.0 * (var / n).sqrt(),
        v.len(),
        2 * v.len(),
        draws.load(Ordering::Relaxed),
        twins.len() - v.len()
    );
}
