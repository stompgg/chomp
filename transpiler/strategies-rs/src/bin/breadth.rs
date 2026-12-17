//! Breadth + close-call analysis (measure.md's decisions lens: dominance / dead-slot / close calls).
//!   cargo run --release -p chomp-strategies --bin breadth -- --games 4000

use chomp_strategies::cli::{arg_u, chomp_root};
use chomp_strategies::breadth::run_breadth_analysis;
use chomp_strategies::roster::load_roster;

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let games = arg_u(&args, "--games", 4000) as usize;
    let seed = arg_u(&args, "--seed", 0xbeefcafe) as u32;
    let seed_base = arg_u(&args, "--seed-base", 10_000) as u32;
    let default_threads = std::thread::available_parallelism().map(|n| n.get()).unwrap_or(4);
    let threads = arg_u(&args, "--threads", default_threads as u64) as usize;

    let chomp_root = chomp_root();
    let roster = load_roster(&chomp_root);
    eprintln!("breadth: {} mons · {} games · {} threads (greedy driver)", roster.mons.len(), games, threads);

    let started = std::time::Instant::now();
    let a = run_breadth_analysis(&roster, games, seed, seed_base, threads);
    let elapsed = started.elapsed().as_secs_f64();

    // Per-mon: dominance, close-call rate, then each move lane's use% and dead-slot margin.
    let mut ids: Vec<u32> = a.per_mon.keys().copied().collect();
    ids.sort_by(|&x, &y| a.per_mon[&y].dominance().partial_cmp(&a.per_mon[&x].dominance()).unwrap());

    println!("\nPer-mon breadth (dominance = top move's share of all decisions; margin = eval units a lane sits behind):");
    for id in &ids {
        let mb = &a.per_mon[id];
        println!(
            "\n{}  ·  dominance {:.0}%  ·  close-call {:.1}%  ·  {} decisions",
            roster.mon_name(*id),
            mb.dominance() * 100.0,
            mb.close_rate() * 100.0,
            mb.decisions
        );
        for l in 0..4 {
            if mb.lane_offered[l] == 0 {
                continue;
            }
            let mv = roster.move_name(*id, l as u8);
            let dead = mb.lane_use(l) < 0.02;
            println!(
                "    [{}] {:<20} use {:>4.0}%   dead-slot margin {:>6.0}{}",
                l,
                mv,
                mb.lane_use(l) * 100.0,
                mb.lane_margin(l),
                if dead { "   <- dead branch" } else { "" }
            );
        }
    }

    // Extremes, derived from this run rather than pinned to named moves (balance passes move them):
    // the most-used lanes, and the dead branches (<2% use) sitting furthest behind the best pick.
    let mut lanes: Vec<(String, f64, f64)> = Vec::new();
    for (&id, mb) in &a.per_mon {
        for l in 0..4 {
            if mb.lane_offered[l] > 0 {
                let name = format!("{} / {}", roster.mon_name(id), roster.move_name(id, l as u8));
                lanes.push((name, mb.lane_use(l), mb.lane_margin(l)));
            }
        }
    }
    lanes.sort_by(|x, y| y.1.partial_cmp(&x.1).unwrap().then_with(|| x.0.cmp(&y.0)));
    println!("\n[most dominant lanes]");
    for (name, use_, _) in lanes.iter().take(3) {
        println!("  {:<36} use {:>4.0}%", name, use_ * 100.0);
    }
    let mut dead: Vec<_> = lanes.iter().filter(|x| x.1 < 0.02).collect();
    dead.sort_by(|x, y| y.2.partial_cmp(&x.2).unwrap().then_with(|| x.0.cmp(&y.0)));
    println!("\n[widest dead branches]");
    if dead.is_empty() {
        println!("  none (no lane under 2% use)");
    }
    for (name, use_, margin) in dead.iter().take(3) {
        println!("  {:<36} use {:>4.1}%   margin {:>8.0}", name, use_ * 100.0, margin);
    }

    eprintln!("\n{} decisions from {} games in {:.2}s ({:.0} games/s)", a.total, games, elapsed, games as f64 / elapsed);
}
