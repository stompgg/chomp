//! Paired A/B of a singles search config against the shipped Hell, across several opponents.
//!
//!   evalab --cand "ip" --opps greedy,heuristic,nopeek,hell-blind --games 400
//!   evalab --cand "f8=2" --base "" --opps h2h --games 2000
//!
//!   evalab --cand "" --base "" --team alchemist --opps greedy,hell-blind --games 500
//!
//! `h2h` as an opponent plays the candidate directly against the baseline, both blind.

use chomp_strategies::roster::load_roster;
use chomp_strategies::sim::Field;
use chomp_strategies::arena::fixed_team;
use chomp_strategies::study::{h2h_blind, paired_ab_team, HellCfg, Pilot};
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

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let games = arg_u(&args, "--games", 400) as usize;
    let seed = arg_u(&args, "--seed", 0xbeefcafe) as u32;
    let seed_base = arg_u(&args, "--seed-base", 10_000) as u32;
    let threads = arg_u(&args, "--threads", std::thread::available_parallelism().map(|n| n.get()).unwrap_or(4) as u64)
        as usize;
    let cand = HellCfg::parse(&arg(&args, "--cand").unwrap_or_default());
    let base = HellCfg::parse(&arg(&args, "--base").unwrap_or_default());
    let opps = arg(&args, "--opps").unwrap_or_else(|| "greedy,heuristic,nopeek,hell-blind".to_string());
    let root = std::env::var("CHOMP_ROOT").map(PathBuf::from).unwrap_or_else(|_| {
        PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("..").join("..").join("..")
    });
    let roster = load_roster(&root);
    // --team NAME|SPEC: the configs under test pilot this fixed team against drafted opponents.
    let team = arg(&args, "--team").map(|t| fixed_team(&roster, &t));
    eprintln!("cand {cand:?}\nbase {base:?}");
    println!(
        "{:>12} {:>6} {:>15} {:>15} {:>16} {:>9} {:>16} {:>6}",
        "opponent", "drafts", "cand", "base", "diff (paired)", "draws c/b", "diff draw=loss", "secs"
    );
    for o in opps.split(',') {
        let t = std::time::Instant::now();
        let r = if o == "h2h" {
            h2h_blind(&roster, &cand, &base, games, seed, seed_base, threads, Field::None)
        } else {
            paired_ab_team(&roster, &cand, &base, &Pilot::parse(o), games, seed, seed_base, threads, Field::None, team.as_ref())
        };
        println!(
            "{:>12} {:>6} {:>6.1}% ±{:>4.1}  {:>6.1}% ±{:>4.1}  {:>+6.1} ±{:>4.1}pt {:>4}/{:<4} {:>+6.1} ±{:>4.1}pt {:>6.0}",
            o,
            r.drafts,
            r.cand_rate() * 100.0,
            r.cand_ci() * 100.0,
            r.base_rate() * 100.0,
            r.base_ci() * 100.0,
            r.diff() * 100.0,
            r.diff_ci() * 100.0,
            r.cand_draws,
            r.base_draws,
            r.diff_dl() * 100.0,
            r.diff_dl_ci() * 100.0,
            t.elapsed().as_secs_f64()
        );
    }
}
