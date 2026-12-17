//! Per-mon attribution analysis over instrumented 4v4 games (measure.md's de-confounded
//! mon-vs-mon read: active-turns + KOs by opponent-active-slot proxy, split by win/loss).
//!
//!   cargo run --release -p chomp-strategies --bin analyze -- --games 10000 --seed 0xbeefcafe
//!
//! Data (drool/*.csv, src/mons/*.json) is read relative to CHOMP_ROOT.

use chomp_strategies::analysis::{fold, ranked, MonStat};
use chomp_strategies::cli::{arg, arg_u, has, pilot, print_grid};
use chomp_strategies::draft::{doubles_pilots, named, STRAT_PAIRS};
use chomp_strategies::probe::KoTally;
use chomp_strategies::study::Study;

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let st = Study::from_args(&args, 10_000);
    // Doubles only: 0 = epsilon-greedy pilot (damaging moves only), >=1 = maximin search (also
    // enumerates setup moves), so this toggles whether setup mons can be piloted at all.
    let search_depth = arg_u(&args, "--search-depth", 0) as u32;
    eprintln!("analyze: {} mons · {} games · {} threads · seed {:#x}", st.roster.mons.len(), st.games, st.threads, st.seed);
    if st.doubles() && search_depth >= 1 {
        eprintln!("  pilot: doubles maximin search d{search_depth} (setup moves enumerated)");
    }
    if st.rotate {
        eprintln!("  loadouts: rotated (uniform 4-subset per drafted slot)");
    }
    // --p1 <bot> --p0 <bot> runs that single matched-draft matchup (e.g. --p1 nopeek --p0 greedy
    // for the no-peek-vs-peek split). Default = the full basket.
    let pairs = match (arg(&args, "--p1"), arg(&args, "--p0")) {
        _ if st.doubles() => doubles_pilots(search_depth),
        (Some(p1), Some(p0)) => {
            eprintln!("  pilots: p1={p1} vs p0={p0}");
            vec![[pilot(&args, "--p0", ""), pilot(&args, "--p1", "")]]
        }
        _ => named(STRAT_PAIRS),
    };
    let specs = st.basket(&pairs);
    let started = std::time::Instant::now();

    // --progress streams the ranked table to stderr every 5% while stdout stays the single clean
    // result table. Slicing only moves scheduling boundaries; every game is independently seeded.
    let progress = has(&args, "--progress");
    let mut recs = Vec::with_capacity(specs.len());
    for chunk in specs.chunks(if progress { specs.len().div_ceil(20).max(1) } else { specs.len().max(1) }) {
        recs.extend(st.run(chunk, KoTally::new));
        if progress {
            let a = fold(&specs, &recs);
            let line = ranked(&a.per_mon, MonStat::win_rate)
                .iter()
                .map(|id| format!("{} {:.1}", st.roster.mon_name(*id), a.per_mon[id].win_rate() * 100.0))
                .collect::<Vec<_>>()
                .join(" · ");
            eprintln!("[{:>3}% {}/{}] {}", recs.len() * 100 / specs.len().max(1), recs.len(), specs.len(), line);
        }
    }
    let a = fold(&specs, &recs);
    let roster = &st.roster;
    let elapsed = started.elapsed().as_secs_f64();

    // Per-mon table, sorted by win rate. KOd = KOs dealt, KOt = KOs taken; (W)/(L) split by game result.
    let ids = ranked(&a.per_mon, MonStat::win_rate);

    let attributed = !a.ko_matrix.is_empty();
    if attributed {
        println!(
            "\n{:<12} {:>6} {:>7} | {:>8} {:>7} {:>7} | {:>8} {:>8}",
            "mon", "win%", "games", "act.t/g", "KOd/g", "KOt/g", "KOd/g·W", "KOd/g·L"
        );
    } else {
        println!("\n{:<12} {:>6} {:>7}", "mon", "win%", "games");
    }
    for id in &ids {
        let s = &a.per_mon[id];
        if !attributed {
            println!("{:<12} {:>5.1}% {:>7}", roster.mon_name(*id), s.win_rate() * 100.0, s.games());
            continue;
        }
        let g = s.games().max(1) as f64;
        let wg = s.games_won.max(1) as f64;
        let lg = s.games_lost.max(1) as f64;
        println!(
            "{:<12} {:>5.1}% {:>7} | {:>8.2} {:>7.2} {:>7.2} | {:>8.2} {:>8.2}",
            roster.mon_name(*id),
            s.win_rate() * 100.0,
            s.games(),
            s.active_turns() as f64 / g,
            s.kos_dealt() as f64 / g,
            s.kos_taken() as f64 / g,
            s.kos_dealt_won as f64 / wg,
            s.kos_dealt_lost as f64 / lg,
        );
    }

    // Mon-vs-mon KO matrix (row KOs col), raw attributed counts.
    if a.ko_matrix.is_empty() {
        println!("\nKO matrix: n/a (no attributed KOs)");
    } else {
        println!("\nKO matrix (row mon KOs column mon — attributed counts):");
        let labels: Vec<String> = ids.iter().map(|&id| roster.mon_name(id)).collect();
        print_grid(&labels, |k, v| a.ko_matrix.get(&(ids[k], ids[v])).copied().unwrap_or(0).to_string());
    }

    // Doubles credits a KO from the killer side's target nibble, so state the coverage rather than
    // letting the matrix read as the full KO count.
    if a.ko_shared > 0 || a.ko_incidental > 0 {
        let credited: u32 = a.ko_matrix.values().sum();
        let total = credited + a.ko_shared + a.ko_incidental;
        println!(
            "\nKO attribution: {credited} credited ({:.0}%) · {} co-kills (both slots aimed) · {} incidental (status/recoil)",
            100.0 * credited as f64 / total.max(1) as f64,
            a.ko_shared,
            a.ko_incidental
        );
    }

    eprintln!(
        "\n{} games in {:.2}s ({:.0} games/s) · decided {} · draws {} · errors {}",
        a.games, elapsed, a.games as f64 / elapsed, a.decided, a.draws, a.errors
    );
}
