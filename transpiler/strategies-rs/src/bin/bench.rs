//! Score a bot against the baseline ladder.
//!
//!   cargo run --release -p chomp-strategies --bin bench -- --bot greedy
//!   cargo run --release -p chomp-strategies --bin bench -- --bot mybot --mode doubles
//!
//! Every row draws independent drafts and alternates which seat the candidate
//! pilots, because the seats are not perfectly symmetric; and every row prints
//! its own draft count and 95% interval, because a deep bot's row is
//! necessarily thinner than a shallow one's.
//!
//! Data (drool/*.csv, src/mons/*.json) is read relative to CHOMP_ROOT.

use chomp_strategies::cli::arg;
use chomp_strategies::config::{self, names, Pilot};
use chomp_strategies::study::{bench, Study};

/// The published singles ladder, weakest first.
const SINGLES_LADDER: &[&str] = &["random", "greedy", "heuristic", "override", "nopeek", "search-d1"];

/// The published doubles ladder, weakest first.
const DOUBLES_LADDER: &[&str] = &["doubles-easy", "doubles-medium", "doubles-hard", "doubles-search-d1"];

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let st = Study::from_args(&args, 2000);
    let resolve = |spec: &str| {
        config::parse(spec).unwrap_or_else(|e| {
            eprintln!("{e}\nnamed configs: {}", names(st.mode).join(", "));
            std::process::exit(2)
        })
    };
    let Some(cand) = arg(&args, "--bot").map(|b| resolve(&b)) else {
        eprintln!("usage: bench --bot <config> [--mode singles|doubles] [--games N] [--info blind|rotate|cand] [--vs a,b]");
        eprintln!("singles configs: {}", names(chomp_strategies::bot::BattleMode::Singles).join(", "));
        eprintln!("doubles configs: {}", names(chomp_strategies::bot::BattleMode::Doubles).join(", "));
        eprintln!("(a config may carry edits, e.g. --bot \"search-shipped settle=1\"; see config.rs)");
        std::process::exit(2);
    };
    let bot = cand.name;
    // --vs a,b replaces the published ladder with specific opponents.
    let ladder = if st.doubles() { DOUBLES_LADDER } else { SINGLES_LADDER };
    let opponents: Vec<Pilot> = match arg(&args, "--vs") {
        Some(v) => v.split(',').map(resolve).collect(),
        None => ladder.iter().map(|n| Pilot::named(n)).collect(),
    };
    if st.doubles() {
        eprintln!("bench[doubles]: {bot} · {} games/opponent · seed {:#x}", st.games, st.seed);
    } else {
        eprintln!("bench[singles/{}]: {bot} · {} games/opponent · seed {:#x}", st.info.label(), st.games, st.seed);
    }

    let started = std::time::Instant::now();
    println!("\n{:>18}  {:>7}  {:>8}  {:>13}  {:>12}", "opponent", "drafts", "win%", "95% CI", "w-l-draw");
    let (mut beat, mut errors) = (Vec::new(), Vec::new());
    for opp in opponents {
        let r = bench(&st, cand, opp);
        println!(
            "{:>18}  {:>7}  {:>7.1}%  ±{:>11.1}%  {:>4}-{:>3}-{:<4}",
            r.opponent,
            r.drafts,
            r.win_rate() * 100.0,
            r.ci95() * 100.0,
            r.wins,
            r.losses,
            r.draws
        );
        if r.win_rate() - r.ci95() > 0.5 {
            beat.push(r.opponent);
        }
        errors.extend(r.errors.iter().map(|e| format!("  vs {}: {e}", r.opponent)));
    }
    // Errored games (counted with the draws), with what it takes to rerun each one.
    if !errors.is_empty() {
        println!("\n{} errored game(s) (scored as draws; rerun one from its seed, teams and pilots):", errors.len());
        for e in errors {
            println!("{e}");
        }
    }
    println!();
    if beat.is_empty() {
        println!("{bot} does not clear 50% against any ladder bot (beyond its interval).");
    } else {
        println!("{bot} beats: {}", beat.join(", "));
    }
    eprintln!("\n{:.2}s", started.elapsed().as_secs_f64());
}
