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

use chomp_strategies::bot::Action;
use chomp_strategies::cli::{arg, arg_u, has, pilot};
use chomp_strategies::draft::{named, STRAT_PAIRS};
use chomp_strategies::game::{Match, Observer, Outcome, Turn};
use chomp_strategies::probe_field;
use chomp_strategies::probe::{narrate_game, MoveLog};
use chomp_strategies::sim::Sim;
use chomp_strategies::study::Study;
use chomp_strategies::view::{active_mon_indices, Seat, NO_OP_INDEX, SWITCH_MOVE_INDEX};
use std::collections::BTreeMap;

/// One side's move mix over a game: switches, rests.
#[derive(Default, Clone, Copy)]
struct Mix {
    switches: u32,
    rests: u32,
}

/// Per-side totals split by whether that side won: [won, lost] × (games, switches, rests, turns).
#[derive(Default, Clone)]
struct SideAgg {
    games: [u32; 2],
    sums: [[f64; 3]; 2],
}

impl SideAgg {
    fn add(&mut self, won: bool, mix: &Mix, turns: u32) {
        let k = if won { 0 } else { 1 };
        self.games[k] += 1;
        for (acc, v) in self.sums[k].iter_mut().zip([mix.switches as f64, mix.rests as f64, turns as f64]) {
            *acc += v;
        }
    }
    /// Mean of field `f` (0 switches, 1 rests, 2 turns) over won (k=0) or lost (k=1) games.
    fn avg(&self, k: usize, f: usize) -> f64 {
        if self.games[k] == 0 { 0.0 } else { self.sums[k][f] / self.games[k] as f64 }
    }
}

fn classify(mv: Option<Action>, mix: &mut Mix) {
    if let Some(m) = mv.map(Action::single) {
        if m.move_index == SWITCH_MOVE_INDEX {
            mix.switches += 1;
        } else if m.move_index == NO_OP_INDEX {
            mix.rests += 1;
        }
    }
}

/// Each side's active team slot on the latest turn.
#[derive(Default)]
struct LastActives((usize, usize));

impl Observer for LastActives {
    fn before_execute(&mut self, sim: &mut Sim, _turn: &Turn) {
        self.0 = active_mon_indices(sim, Seat { cpu: 1 }, sim.battle_key);
    }
}
probe_field!(LastActives, 0: (usize, usize));

type Run = Result<(Outcome, (Vec<[Option<Action>; 2]>, (usize, usize))), String>;

/// The capped (turn-limit) games: their final actives and trailing run of turns where both sides
/// rested, aggregated by matchup.
fn stalls(st: &Study, specs: &[Match], runs: &[Run]) {
    let finished = runs.iter().filter(|o| o.is_ok()).count();
    // matchup (sorted names) -> (count, total mutual-rest tail turns)
    let mut by: BTreeMap<String, (u32, u64)> = BTreeMap::new();
    let mut capped = 0;
    for (spec, r) in specs.iter().zip(runs) {
        let Ok((out, (log, last))) = r else { continue };
        if out.winner.is_some() {
            continue;
        }
        capped += 1;
        let rest = |m: &Option<Action>| m.is_some_and(|m| m.single().move_index == NO_OP_INDEX);
        let tail = log.iter().rev().take_while(|t| t.iter().all(rest)).count() as u64;
        let (a, b) = (st.roster.mon_name(spec.ids[0][last.0]), st.roster.mon_name(spec.ids[1][last.1]));
        let e = by.entry(if a <= b { format!("{a} vs {b}") } else { format!("{b} vs {a}") }).or_default();
        e.0 += 1;
        e.1 += tail;
    }
    println!("\nSTALLS — {capped} of {finished} games hit the turn cap ({:.2}%)", 100.0 * capped as f64 / finished.max(1) as f64);
    let mut v: Vec<(String, (u32, u64))> = by.into_iter().collect();
    v.sort_by(|a, b| b.1 .0.cmp(&a.1 .0));
    println!("final_actives\tgames\tavg_mutual_rest_tail_turns");
    for (k, (n, tail)) in v {
        println!("{}\t{}\t{:.0}", k, n, tail as f64 / n as f64);
    }
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let st = Study::from_args(&args, 6000);
    let narrate_n = arg_u(&args, "--narrate", 0) as usize; // narrate the Nth hard-loses-to-greedy game
    // One explicit matchup (narrating its p1 losses), or the STRAT_PAIRS rotation (narrating pair 1:
    // heuristic, historically "hard", at p1 against greedy).
    let (pairs, narrate_pair) = match (arg(&args, "--p1"), arg(&args, "--p0")) {
        (Some(_), Some(_)) => (vec![[pilot(&args, "--p0", ""), pilot(&args, "--p1", "")]], 0),
        (None, None) => (named(STRAT_PAIRS), 1),
        _ => panic!("--p1 and --p0 go together"),
    };
    let single = pairs.len() == 1;
    let specs = st.basket(&pairs);
    let runs = st.run(&specs, |_| (MoveLog::default(), LastActives::default()));

    // Per-pair, per-side behavioral aggregate.
    let mut p0_agg = vec![SideAgg::default(); pairs.len()];
    let mut p1_agg = vec![SideAgg::default(); pairs.len()];
    let mut p1_loses: Vec<usize> = Vec::new(); // game indices in `narrate_pair` that p0 won

    for (i, out) in runs.iter().enumerate() {
        let Ok((o, (log, _))) = out else { continue };
        let pair = i % pairs.len();
        let (mut m0, mut m1) = (Mix::default(), Mix::default());
        for [a, b] in log {
            classify(*a, &mut m0);
            classify(*b, &mut m1);
        }
        let (p1_won, p0_won) = (o.winner == Some(1), o.winner == Some(0));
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
    for (pi, [p0s, p1s]) in pairs.iter().map(|p| p.map(|x| x.name)).enumerate() {
        let a1 = &p1_agg[pi];
        let a0 = &p0_agg[pi];
        println!(
            "{p1s:>9} {p0s:>9} │ sw {:>4.1}|{:<4.1} rest {:>3.1}|{:<3.1} │ sw {:>4.1}|{:<4.1} rest {:>3.1}|{:<3.1}  turns {:>4.1}",
            a1.avg(0, 0), a1.avg(1, 0),
            a1.avg(0, 1), a1.avg(1, 1),
            a0.avg(0, 0), a0.avg(1, 0),
            a0.avg(0, 1), a0.avg(1, 1),
            (a1.avg(0, 2) + a1.avg(1, 2)) / 2.0,
        );
    }

    // Narrate a game p1 loses.
    let [p0n, p1n] = pairs[narrate_pair].map(|x| x.name);
    let (who, tag) = if single { (format!("{p1n}(p1) loses to {p0n}(p0)"), "p1-loses") } else { ("hard(p1) loses to greedy(p0)".to_string(), "hard-loses") };
    if single {
        let a = &p1_agg[0];
        let decisive = a.games[0] + a.games[1];
        println!("\n{p1n}(p1) vs {p0n}(p0): win {:.1}% of {decisive} decisive games", a.games[0] as f64 * 100.0 / decisive.max(1) as f64);
    }
    println!("\n{} games where {who}.", p1_loses.len());
    if let Some(&gi) = p1_loses.get(narrate_n) {
        println!("\n═══ NARRATION: {tag} game #{narrate_n} (spec index {gi}) ═══");
        narrate_game(&specs[gi], &st.book, &st.roster);
    }
    if has(&args, "--stalls") {
        stalls(&st, &specs, &runs);
    }
}
