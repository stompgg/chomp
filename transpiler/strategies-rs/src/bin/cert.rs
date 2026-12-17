//! Certification suite (measure.md's bounding instrument) — known-answer checks scored after any
//! pilot / forward-model change; the globalKV class of bug fails it instantly instead of costing
//! half a pass. Exits nonzero on failure (CI-usable). The depth-3 munch referee is a separate
//! bounding instrument (a follow-up port).
//!   cargo run --release -p chomp-strategies --bin cert

use chomp_strategies::bot::BattleMode;
use chomp_strategies::draft::{build_team_mon, named, Draft, STRAT_PAIRS};
use chomp_strategies::game::{play, Match, Pilot};
use chomp_strategies::matrix::compute_static_matrix;
use chomp_strategies::study::Study;

fn main() {
    let st = Study::from_args(&[], 4000);
    let (roster, book) = (&st.roster, &st.book);
    let mut fails = 0;

    // Check 1 — globalKV-class regression: fixed-model pilots draw ~never and never error. The
    // globalKV forward-model bug manifested as stall-loop draws (50–167 per 2000 pre-fix). The
    // threshold was calibrated with the p1 seat seeing the reveal, so that is the mode played here
    // (blind STRAT_PAIRS games draw a little more often: ~1.1% on this batch).
    let mut specs = st.basket(&named(STRAT_PAIRS));
    specs.iter_mut().for_each(|s| s.peek_seat = Some(1));
    let out = st.outcomes(&specs);
    let draws = out.iter().filter(|o| matches!(o, Ok(g) if g.winner.is_none())).count();
    let errors = out.iter().filter(|o| o.is_err()).count();
    let draw_rate = draws as f64 / out.len().max(1) as f64;
    let ok1 = draw_rate < 0.01 && errors == 0;
    println!("[1] draw rate {:.3}% (<1%), errors {} (0): {}", draw_rate * 100.0, errors, if ok1 { "PASS" } else { "FAIL" });
    if !ok1 {
        fails += 1;
    }

    // Check 2 — OHKO conversion: where the static matrix says the attacker OHKOs and the defender
    // needs ≥3 to KO back (a clear KO-race advantage), the attacker must win the 1v1.
    let m = compute_static_matrix(roster);
    let (mut checked, mut won) = (0u32, 0u32);
    for i in 0..m.n() {
        for j in 0..m.n() {
            if i == j {
                continue;
            }
            if m.turns_to_ko[i][j] == 1 && m.turns_to_ko[j][i] >= 3 {
                let draft = Draft {
                    ids: [vec![m.ids[j]], vec![m.ids[i]]],
                    teams: [vec![build_team_mon(&roster.mons[j])], vec![build_team_mon(&roster.mons[i])]],
                };
                let mut spec = Match::new(12345, BattleMode::Singles, draft, [Pilot::named("greedy"); 2]);
                spec.max_turns = 50;
                let o = play(&spec, book, &mut ());
                checked += 1;
                if o.winner == Some(1) {
                    won += 1;
                } else {
                    println!(
                        "    lost: {} (OHKOs) vs {} (needs {}), winner {:?}",
                        roster.mons[i].name, roster.mons[j].name, m.turns_to_ko[j][i], o.winner
                    );
                }
            }
        }
    }
    let rate = if checked == 0 { 1.0 } else { won as f64 / checked as f64 };
    let ok2 = rate >= 0.9;
    println!("[2] OHKO conversion: {}/{} clear-advantage 1v1s won by attacker ({:.0}%, ≥90%): {}", won, checked, rate * 100.0, if ok2 { "PASS" } else { "FAIL" });
    if !ok2 {
        fails += 1;
    }

    if fails == 0 {
        println!("\nCERT PASS");
    } else {
        println!("\nCERT FAIL ({fails} check(s))");
        std::process::exit(3);
    }
}
