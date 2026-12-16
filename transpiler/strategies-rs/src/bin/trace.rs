//! Trace analysis — how do the pilots play, and where does p1 lose?
//!
//!   cargo run --release -p chomp-strategies --bin trace -- --games 6000 [--narrate N]
//!   cargo run --release -p chomp-strategies --bin trace -- --p1 search-d2 --p0 greedy --games 300
//!
//! Two views:
//!  1. A per-strategy behavioral profile (switches / rests / turns per game, split by win vs
//!     loss) for every STRAT_PAIRS matchup — tests the over-switching hypothesis directly.
//!  2. A turn-by-turn narration of the Nth game where hard (p1) LOSES to greedy (p0), with the
//!     `⟂ greedy→` counterfactual wherever p1 left the greedy baseline.
//!
//! `--p1 BOT --p0 BOT` replaces the STRAT_PAIRS rotation with that one matchup (on the same
//! drafts) and narrates the Nth game p1 loses — e.g. a search bot against a baseline.
//!
//! `--stalls` adds the games that hit the turn cap: the two actives at the end and how many final
//! turns BOTH sides rested, aggregated by matchup (e.g. `--p1 search-shipped --p0 search-shipped
//! --stalls` for the shipped pilot's standoffs).

use chomp_strategies::cli::{arg, arg_u, chomp_root};
use chomp_strategies::arena::{build_specs_with, STRAT_PAIRS};
use chomp_strategies::bots;
use chomp_strategies::game::{narrate_game, play_game_hooked, run_batch, run_games, GameOutcome, GameSpec};
use chomp_strategies::roster::{self, load_roster, Roster};
use chomp_strategies::view::{active_mon_indices, Seat, NO_OP_INDEX, SWITCH_MOVE_INDEX};
use std::collections::BTreeMap;

/// One side's move mix over a game.
#[derive(Default, Clone)]
struct Mix {
    switches: u32,
    rests: u32,
    attacks: u32,
}

/// Per-side aggregate, split by whether that side won.
#[derive(Default, Clone)]
struct SideAgg {
    won_games: u32,
    lost_games: u32,
    won_switches: f64,
    lost_switches: f64,
    won_rests: f64,
    lost_rests: f64,
    won_turns: f64,
    lost_turns: f64,
}
impl SideAgg {
    fn add(&mut self, won: bool, mix: &Mix, turns: u32) {
        if won {
            self.won_games += 1;
            self.won_switches += mix.switches as f64;
            self.won_rests += mix.rests as f64;
            self.won_turns += turns as f64;
        } else {
            self.lost_games += 1;
            self.lost_switches += mix.switches as f64;
            self.lost_rests += mix.rests as f64;
            self.lost_turns += turns as f64;
        }
    }
    fn won_avg(&self, v: f64) -> f64 { if self.won_games == 0 { 0.0 } else { v / self.won_games as f64 } }
    fn lost_avg(&self, v: f64) -> f64 { if self.lost_games == 0 { 0.0 } else { v / self.lost_games as f64 } }
}

fn classify(mv: Option<chomp_strategies::view::Mv>, mix: &mut Mix) {
    if let Some(m) = mv {
        if m.move_index == SWITCH_MOVE_INDEX {
            mix.switches += 1;
        } else if m.move_index == NO_OP_INDEX {
            mix.rests += 1;
        } else {
            mix.attacks += 1;
        }
    }
}

/// The capped (turn-limit) games among `outcomes`, replayed to read each one's final actives and
/// trailing run of turns where both sides rested, aggregated by matchup.
fn stalls(specs: &[GameSpec], outcomes: &[Result<GameOutcome, String>], roster: &Roster, threads: usize) {
    let book = roster::address_book();
    let finished = outcomes.iter().filter(|o| o.is_ok()).count();
    let capped: Vec<GameSpec> = specs
        .iter()
        .zip(outcomes)
        .filter(|(_, o)| matches!(o, Ok(g) if g.winner_seat.is_none()))
        .map(|(s, _)| s.clone())
        .collect();
    let ends = run_batch(&capped, threads, |spec| {
        let (mut tail, mut last) = (0u64, (0usize, 0usize));
        play_game_hooked(spec, &book, false, |sim, _t, moves, _salts| {
            last = active_mon_indices(sim, Seat { cpu: 1 }, sim.battle_key);
            let both_rest = moves.iter().all(|m| m.is_some_and(|m| m.move_index == NO_OP_INDEX));
            tail = if both_rest { tail + 1 } else { 0 };
        });
        (last, tail)
    });
    // matchup (sorted names) -> (count, total mutual-rest tail turns)
    let mut by: BTreeMap<String, (u32, u64)> = BTreeMap::new();
    for (spec, end) in capped.iter().zip(&ends) {
        let Ok((last, tail)) = end else { continue };
        let (a, b) = (roster.mon_name(spec.p0_ids[last.0]), roster.mon_name(spec.p1_ids[last.1]));
        let e = by.entry(if a <= b { format!("{a} vs {b}") } else { format!("{b} vs {a}") }).or_default();
        e.0 += 1;
        e.1 += tail;
    }
    println!(
        "\nSTALLS — {} of {finished} games hit the turn cap ({:.2}%)",
        capped.len(),
        100.0 * capped.len() as f64 / finished.max(1) as f64
    );
    let mut v: Vec<(String, (u32, u64))> = by.into_iter().collect();
    v.sort_by(|a, b| b.1 .0.cmp(&a.1 .0));
    println!("final_actives\tgames\tavg_mutual_rest_tail_turns");
    for (k, (n, tail)) in v {
        println!("{}\t{}\t{:.0}", k, n, tail as f64 / n as f64);
    }
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let games = arg_u(&args, "--games", 6000) as usize;
    let wseed = arg_u(&args, "--seed", 0xbeefcafe) as u32;
    let seed_base = arg_u(&args, "--seed-base", 10_000) as u32;
    let narrate_n = arg_u(&args, "--narrate", 0) as usize; // narrate the Nth hard-loses-to-greedy game
    let threads = arg_u(&args, "--threads", 8) as u64 as usize;
    let bot = |flag: &str| arg(&args, flag).map(|n| bots::parse(&n).unwrap_or_else(|| panic!("{flag}: unknown bot {n}")));
    // One explicit matchup (narrating its p1 losses), or the STRAT_PAIRS rotation (narrating pair 1:
    // heuristic, historically "hard", at p1 against greedy).
    let (pairs, narrate_pair): (Vec<(&'static str, &'static str)>, usize) = match (bot("--p1"), bot("--p0")) {
        (Some(p1), Some(p0)) => (vec![(p1, p0)], 0),
        (None, None) => (STRAT_PAIRS.to_vec(), 1),
        _ => panic!("--p1 and --p0 go together"),
    };
    let single = pairs.len() == 1;

    let chomp_root = chomp_root();

    let roster = load_roster(&chomp_root);
    let book = roster::address_book();
    let (specs, pair_of) = build_specs_with(&roster, games, wseed, seed_base, &pairs);
    let outcomes = run_games(&specs, &book, threads, true);

    // Per-pair, per-side behavioral aggregate.
    let mut p0_agg = vec![SideAgg::default(); pairs.len()];
    let mut p1_agg = vec![SideAgg::default(); pairs.len()];
    let mut p1_loses: Vec<usize> = Vec::new(); // game indices in `narrate_pair` that p0 won

    for (i, out) in outcomes.iter().enumerate() {
        let Ok(o) = out else { continue };
        let pair = pair_of[i];
        let (mut m0, mut m1) = (Mix::default(), Mix::default());
        for tt in &o.trace {
            classify(tt.p0, &mut m0);
            classify(tt.p1, &mut m1);
        }
        let (p1_won, p0_won) = (o.winner_seat == Some(1), o.winner_seat == Some(0));
        // Only tally decisive games (draws carry no win/loss signal).
        if p1_won || p0_won {
            p0_agg[pair].add(p0_won, &m0, o.turns);
            p1_agg[pair].add(p1_won, &m1, o.turns);
        }
        if pair == narrate_pair && p0_won {
            p1_loses.push(i);
        }
    }

    println!("\nBEHAVIORAL PROFILE — avg per game, won vs lost (switches / rests / turns)\n");
    println!("{:>9} {:>9} │ {:>26} │ {:>26}", "p1", "p0", "p1 side (won | lost)", "p0 side (won | lost)");
    for (pi, &(p1s, p0s)) in pairs.iter().enumerate() {
        let a1 = &p1_agg[pi];
        let a0 = &p0_agg[pi];
        println!(
            "{p1s:>9} {p0s:>9} │ sw {:>4.1}|{:<4.1} rest {:>3.1}|{:<3.1} │ sw {:>4.1}|{:<4.1} rest {:>3.1}|{:<3.1}  turns {:>4.1}",
            a1.won_avg(a1.won_switches), a1.lost_avg(a1.lost_switches),
            a1.won_avg(a1.won_rests), a1.lost_avg(a1.lost_rests),
            a0.won_avg(a0.won_switches), a0.lost_avg(a0.lost_switches),
            a0.won_avg(a0.won_rests), a0.lost_avg(a0.lost_rests),
            (a1.won_avg(a1.won_turns) + a1.lost_avg(a1.lost_turns)) / 2.0,
        );
    }

    // Narrate a game p1 loses.
    let (p1n, p0n) = pairs[narrate_pair];
    let (who, tag) = if single { (format!("{p1n}(p1) loses to {p0n}(p0)"), "p1-loses") } else { ("hard(p1) loses to greedy(p0)".to_string(), "hard-loses") };
    if single {
        let a = &p1_agg[0];
        let decisive = a.won_games + a.lost_games;
        println!("\n{p1n}(p1) vs {p0n}(p0): win {:.1}% of {decisive} decisive games", a.won_games as f64 * 100.0 / decisive.max(1) as f64);
    }
    println!("\n{} games where {who}.", p1_loses.len());
    if let Some(&gi) = p1_loses.get(narrate_n) {
        println!("\n═══ NARRATION: {tag} game #{narrate_n} (spec index {gi}) ═══");
        narrate_game(
            &specs[gi],
            &book,
            |id| roster.mon_name(id),
            |id, lane| roster.move_name(id, lane),
        );
    }
    if args.iter().any(|a| a == "--stalls") {
        stalls(&specs, &outcomes, &roster, threads);
    }
}
