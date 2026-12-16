//! Per-decision cost of the maximin searches on a fixed position stream: cheap bots play the
//! games and each search variant is asked for the CPU seat's decision without playing it, so two
//! builds see identical positions and their decision dumps diff line by line.
//!
//!   cargo run --release -p chomp-strategies --bin ordercost -- --mode singles --games 40 \
//!     --variants shipped,d3 --dump decisions.txt
//!
//! Variants — singles: shipped, d2, d3; doubles: d1, d2, sparse-shipped, sparse, sparse-lean.
//! Forks are the TS-port budget proxy (TS pays a roughly fixed cost per fork).

use chomp_strategies::cli::{arg, chomp_root};
use std::fmt::Write as _;
use std::time::Instant;

use chomp_strategies::arena::{build_specs_with, build_team_mon, draw_team, Wrand};
use chomp_strategies::doubles::{
    pick_side_moves, search_side_moves, search_side_moves_sparse, Difficulty, DoublesEvalW, SPARSE_DEFAULT,
    SPARSE_LEAN, SPARSE_SHIPPED,
};
use chomp_strategies::evaluator::{DEFAULT_WEIGHTS, HELL_WEIGHTS};
use chomp_strategies::game::play_game_hooked;
use chomp_strategies::jsrng::{derive, JsRng};
use chomp_strategies::roster::{self, load_roster};
use chomp_strategies::search::{self, SearchOpts, MUNCH_SINGLES, MUNCH_SINGLES_DEPTH};
use chomp_strategies::sim::{pack_side, Sim};
use chomp_strategies::view::{capture_view, Mv, Seat};

#[derive(Default)]
struct Tally {
    ms: Vec<f64>,
    forks: Vec<u64>,
}

impl Tally {
    fn push(&mut self, ms: f64, forks: u64) {
        self.ms.push(ms);
        self.forks.push(forks);
    }
    fn report(&mut self, name: &str) {
        self.ms.sort_by(|a, b| a.total_cmp(b));
        self.forks.sort();
        let n = self.ms.len().max(1);
        let q = |v: &[u64], p: f64| v[((p * v.len() as f64) as usize).min(v.len().saturating_sub(1))];
        let fsum: u64 = self.forks.iter().sum();
        eprintln!(
            "{name:<16} {n:>5} decisions · forks mean {:>8.1}  p50 {:>6}  p95 {:>7}  max {:>7} · ms mean {:>7.3}  max {:>8.2}",
            fsum as f64 / n as f64,
            q(&self.forks, 0.5),
            q(&self.forks, 0.95),
            q(&self.forks, 1.0),
            self.ms.iter().sum::<f64>() / n as f64,
            self.ms.last().copied().unwrap_or(0.0),
        );
    }
}

fn singles(args: &[String], games: usize, variants: &[&str], dump: &mut String) {
    let chomp_root = chomp_root();
    let roster = load_roster(&chomp_root);
    let book = roster::address_book();
    let pairs = [("heuristic", "heuristic"), ("heuristic", "greedy"), ("greedy", "heuristic")];
    let seed = arg(args, "--seed").and_then(|s| s.parse().ok()).unwrap_or(0x51u32);
    let (specs, _) = build_specs_with(&roster, games, seed, seed, &pairs);
    let mut tallies: Vec<Tally> = variants.iter().map(|_| Tally::default()).collect();
    let seat = Seat { cpu: 1 };
    for (g, spec) in specs.iter().enumerate() {
        let _ = play_game_hooked(spec, &book, false, |sim, t, moves, _| {
            let Some(_) = moves[1] else { return };
            let pm = moves[0].unwrap_or(Mv { move_index: 0, extra_data: 0 });
            for (vi, &v) in variants.iter().enumerate() {
                let bk = sim.battle_key;
                let view = capture_view(sim, seat, bk);
                let (w, depth, opts) = match v {
                    "shipped" => (HELL_WEIGHTS, MUNCH_SINGLES_DEPTH, MUNCH_SINGLES),
                    "d2" => (DEFAULT_WEIGHTS, 2, SearchOpts::default()),
                    "d3" => (DEFAULT_WEIGHTS, 3, SearchOpts { rank_capped: true, ..SearchOpts::default() }),
                    _ => panic!("unknown singles variant {v}"),
                };
                let mut rng = JsRng::new(1);
                let f0 = sim.forks_made();
                let t0 = Instant::now();
                let mv = search::decide_with(sim, seat, &view, pm, &w, depth, true, false, &mut rng, &opts);
                let ms = t0.elapsed().as_secs_f64() * 1e3;
                let forks = sim.forks_made() - f0;
                tallies[vi].push(ms, forks);
                let _ = writeln!(dump, "{v} {g} {t} {} {} {forks}", mv.move_index, mv.extra_data);
            }
        });
    }
    for (vi, &v) in variants.iter().enumerate() {
        tallies[vi].report(v);
    }
}

fn doubles(games: usize, variants: &[&str], dump: &mut String) {
    let chomp_root = chomp_root();
    let roster = load_roster(&chomp_root);
    let book = roster::address_book();
    let eval = DoublesEvalW::default();
    let mut tallies: Vec<Tally> = variants.iter().map(|_| Tally::default()).collect();
    for g in 0..games {
        let mut trng = Wrand::new(0xabcd_0000 + g as u32);
        let ids0 = draw_team(&roster, &mut trng);
        let ids1 = draw_team(&roster, &mut trng);
        let mon = |id: u32| roster.mons.iter().find(|m| m.id == id).expect("mon id");
        let mut sim = Sim::new_doubles(
            4,
            ids0.iter().map(|&id| build_team_mon(mon(id))).collect(),
            ids1.iter().map(|&id| build_team_mon(mon(id))).collect(),
            ids0.clone(),
            ids1.clone(),
            &book,
        );
        let mut rng0 = derive(0x5eed + g as u32, 0);
        let mut rng1 = derive(0x5eed + g as u32, 1);
        let mut bitmaps = vec![0u32; variants.len()];
        for t in 0..300 {
            if sim.winner_index() != 2 {
                break;
            }
            let bk = sim.battle_key;
            for (vi, &v) in variants.iter().enumerate() {
                let f0 = sim.forks_made();
                let fc = sim.fork_counter();
                let t0 = Instant::now();
                let bm = &mut bitmaps[vi];
                let (a, b) = match v {
                    "d1" => search_side_moves(&mut sim, bk, 1, 1, &eval, bm),
                    "d2" => search_side_moves(&mut sim, bk, 1, 2, &eval, bm),
                    "sparse-shipped" => search_side_moves_sparse(&mut sim, bk, 1, &eval, SPARSE_SHIPPED, bm),
                    "sparse" => search_side_moves_sparse(&mut sim, bk, 1, &eval, SPARSE_DEFAULT, bm),
                    "sparse-lean" => search_side_moves_sparse(&mut sim, bk, 1, &eval, SPARSE_LEAN, bm),
                    _ => panic!("unknown doubles variant {v}"),
                };
                let ms = t0.elapsed().as_secs_f64() * 1e3;
                let forks = sim.forks_made() - f0;
                sim.set_fork_counter(fc);
                tallies[vi].push(ms, forks);
                let _ = writeln!(
                    dump,
                    "{v} {g} {t} {} {} {} {} {forks}",
                    a.move_index, a.extra_data, b.move_index, b.extra_data
                );
            }
            let (a0, a1) = pick_side_moves(&mut sim, bk, 0, Difficulty::Medium, &mut rng0);
            let (b0, b1) = pick_side_moves(&mut sim, bk, 1, Difficulty::Medium, &mut rng1);
            sim.execute_slot_turn(
                pack_side(a0.move_index, a0.extra_data, a1.move_index, a1.extra_data, 0),
                pack_side(b0.move_index, b0.extra_data, b1.move_index, b1.extra_data, 0),
            );
        }
    }
    for (vi, &v) in variants.iter().enumerate() {
        tallies[vi].report(v);
    }
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let games = arg(&args, "--games").and_then(|s| s.parse().ok()).unwrap_or(30usize);
    let mode = arg(&args, "--mode").unwrap_or_else(|| "singles".to_string());
    let default_variants = if mode == "doubles" { "d1,sparse-shipped,sparse-lean" } else { "shipped" };
    let variants = arg(&args, "--variants").unwrap_or_else(|| default_variants.to_string());
    let variants: Vec<&str> = variants.split(',').collect();
    let mut dump = String::new();
    if mode == "doubles" {
        doubles(games, &variants, &mut dump);
    } else {
        singles(&args, games, &variants, &mut dump);
    }
    if let Some(path) = arg(&args, "--dump") {
        std::fs::write(path, dump).expect("write dump");
    }
}
