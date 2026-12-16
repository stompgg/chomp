//! Replay mainnet battle logs against the current Rust CPU policies.
//!
//!   cargo run --release -p chomp-strategies --bin replay -- --log <file> [--battle N]
//!
//! `--log` is required: no battle-log corpus is checked in. The file is the text battle-log
//! export that `replay::parse_logs` reads (`Battle 0x…` headers, `Team A:`/`Team B:` mon lines,
//! `T<n> A … B …` turn lines with full salts).

use chomp_strategies::cli::{arg, chomp_root};
use chomp_strategies::replay::{parse_logs, replay_doubles, replay_singles};
use chomp_strategies::roster::{self, load_roster};
use std::path::PathBuf;

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let chomp_root = chomp_root();
    let Some(log_path) = arg(&args, "--log").map(PathBuf::from) else {
        eprintln!("usage: replay --log <battle-log.txt> [--battle N]");
        eprintln!("  --log is required: no battle-log corpus is checked in (see the header of src/bin/replay.rs)");
        std::process::exit(2);
    };
    let only: Option<usize> = arg(&args, "--battle").and_then(|v| v.parse().ok());

    let text = std::fs::read_to_string(&log_path)
        .unwrap_or_else(|e| panic!("cannot read {}: {e}", log_path.display()));
    let battles = parse_logs(&text);
    println!("{} battles parsed from {}", battles.len(), log_path.display());

    let roster = load_roster(&chomp_root);
    let book = roster::address_book();

    for (i, b) in battles.iter().enumerate() {
        if only.is_some_and(|n| n != i) {
            continue;
        }
        println!(
            "\n═══ battle {i}: {} ({}, {} — logged winner side {}) ═══",
            b.key,
            if b.doubles { "doubles" } else { "singles" },
            b.difficulty,
            b.winner_side,
        );
        let report = if b.doubles {
            replay_doubles(b, &roster, &book)
        } else {
            replay_singles(b, &roster, &book)
        };
        println!(
            "   fidelity: {}",
            if report.fidelity_ok { "OK — exact replay" } else { "DESYNC(S) — see !! lines" }
        );
    }
}
