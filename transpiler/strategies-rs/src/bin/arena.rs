//! Pure-Rust arena runner — the baseline win-rate table: every STRAT_PAIRS matchup (singles) or
//! DIFF_PAIRS difficulty matchup (doubles) on shared random drafts.
//!
//!   cargo run --release -p chomp-strategies --bin arena -- --games 600 --seed 0xbeefcafe
//!   cargo run --release -p chomp-strategies --bin arena -- --mode doubles [--info rotate] [--field flux]
//!
//! Data (drool/*.csv, src/mons/*.json) is read relative to CHOMP_ROOT (default: the repo root
//! inferred from the crate location).

use chomp_strategies::cli::{arg, arg_u, chomp_root};
use chomp_strategies::arena::{run_arena, run_doubles_arena};
use chomp_strategies::bot::InfoMode;
use chomp_strategies::roster::load_roster;
use chomp_strategies::sim::Field;

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let games = arg_u(&args, "--games", 600) as usize;
    let seed = arg_u(&args, "--seed", 0xbeefcafe) as u32;
    let seed_base = arg_u(&args, "--seed-base", 10_000) as u32;
    let default_threads = std::thread::available_parallelism().map(|n| n.get()).unwrap_or(4);
    let threads = arg_u(&args, "--threads", default_threads as u64) as usize;

    let mode = arg(&args, "--mode").unwrap_or_else(|| "singles".to_string());
    // Config comparisons moved out: head-to-head and paired A/Bs are `evalab`, one bot against a
    // ladder or a named opponent is `bench`.
    for gone in ["--weights", "--search-depth", "--base-depth", "--peek", "--depth"] {
        if args.iter().any(|a| a == gone) {
            eprintln!("arena: {gone} was removed — use `evalab` (config A/B) or `bench --bot B --vs X`");
            std::process::exit(2);
        }
    }
    assert!(mode == "singles" || mode == "doubles", "--mode: singles | doubles (A/Bs moved to `evalab`)");

    // Battlefield field for every game in the run — the daily-challenge rulesets.
    let field = arg(&args, "--field")
        .map(|v| Field::parse(&v).expect("--field: none | flux | elemental | unstable"))
        .unwrap_or(Field::None);
    // Blind is the default: simultaneous moves, symmetric seats.
    let info = arg(&args, "--info")
        .map(|v| InfoMode::parse(&v).expect("--info: blind | rotate | cand"))
        .unwrap_or(InfoMode::Blind);

    let chomp_root = chomp_root();

    let roster = load_roster(&chomp_root);
    eprintln!("arena[{mode}/{}]: {} mons · {} games · {} threads · seed {:#x}", info.label(), roster.mons.len(), games, threads, seed);

    let started = std::time::Instant::now();
    println!("\n{:>9}  {:>9}  {:>6}  {:>8}  {:>12}", "p1", "p0", "games", "p1 win%", "w-l-draw");
    if mode == "doubles" {
        for s in &run_doubles_arena(&roster, games, seed, seed_base, threads) {
            println!(
                "{:>9}  {:>9}  {:>6}  {:>6.1}%  {:>4}-{:>3}-{:<4}",
                s.p1_diff.label(), s.p0_diff.label(), s.games, s.p1_rate() * 100.0, s.p1_wins, s.p0_wins, s.draws
            );
        }
    } else {
        for s in &run_arena(&roster, games, seed, seed_base, threads, info, field) {
            println!(
                "{:>9}  {:>9}  {:>6}  {:>6.1}%  {:>4}-{:>3}-{:<4}",
                s.p1_strat, s.p0_strat, s.games, s.p1_rate() * 100.0, s.p1_wins, s.p0_wins, s.draws
            );
        }
    }
    let elapsed = started.elapsed().as_secs_f64();
    eprintln!("\n{} games in {:.2}s ({:.0} games/s)", games, elapsed, games as f64 / elapsed);
}
