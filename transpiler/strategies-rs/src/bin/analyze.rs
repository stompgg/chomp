//! Per-mon attribution analysis over instrumented 4v4 games (measure.md's de-confounded
//! mon-vs-mon read: active-turns + KOs by opponent-active-slot proxy, split by win/loss).
//!
//!   cargo run --release -p chomp-strategies --bin analyze -- --games 10000 --seed 0xbeefcafe
//!
//! `--mon NAME` instead runs one mon's doubles diagnostic (default 400 games): move usage,
//! survival, whether its setup lands, and KOs per 100 active turns for its teammates and
//! opponents against a no-target control.
//!
//!   cargo run --release -p chomp-strategies --bin analyze -- --mon Iblivion --games 400
//!
//! Data (drool/*.csv, src/mons/*.json) is read relative to CHOMP_ROOT.

use chomp_strategies::cli::{arg, arg_u, chomp_root};
use chomp_strategies::analysis::{
    run_doubles_mon_analysis, run_mon_analysis, run_mon_analysis_rotated, run_mon_analysis_with,
    MonAnalysis,
};
use chomp_strategies::arena::build_doubles_specs;
use chomp_strategies::bots;
use chomp_strategies::doubles::play_doubles_game_instrumented;
use chomp_strategies::roster::{self, load_roster, Roster};

fn short(name: &str) -> String {
    name.chars().take(6).collect()
}

/// One mon's doubles diagnostic — what does it actually DO in its doubles games?
fn mon_diagnostic(roster: &Roster, target: &str, games: usize, seed: u32, seed_base: u32, rotate: bool, search_depth: u32) {
    let book = roster::address_book();
    let (specs, _) = build_doubles_specs(roster, games, seed, seed_base, rotate, search_depth);
    let tid = roster.mons.iter().find(|m| m.name == target).expect("unknown --mon").id;

    // Move-index usage over the tracked mon's active turns (125 = switch, 126 = no-op/rest).
    let mut usage = [0u64; 128];
    let (mut n, mut wins, mut losses) = (0u64, 0u64, 0u64);
    let (mut sum_active, mut sum_turns) = (0u64, 0u64);
    let mut ever_boosted = 0u64; // games where the mon's Attack delta ever went positive
    let mut sum_min_hp = 0.0f64;

    for spec in &specs {
        for side in 0u8..2 {
            let ids = if side == 0 { &spec.p0_ids } else { &spec.p1_ids };
            let Some(mon) = ids.iter().position(|&x| x == tid) else { continue };
            let tr = play_doubles_game_instrumented(spec, &book, Some((side, mon)));
            n += 1;
            match tr.winner_side {
                Some(w) if w == side => wins += 1,
                Some(_) => losses += 1,
                None => {}
            }
            sum_active += tr.tracked_active_turns as u64;
            sum_turns += tr.turns as u64;
            let mut boosted = false;
            let mut min_hp = 100.0f64;
            for r in &tr.rows {
                if r.active {
                    usage[r.move_index as usize] += 1;
                }
                if r.atk_delta > 0 {
                    boosted = true;
                }
                if r.hp_pct < min_hp {
                    min_hp = r.hp_pct;
                }
            }
            if boosted {
                ever_boosted += 1;
            }
            sum_min_hp += min_hp;
        }
    }

    let nf = n.max(1) as f64;
    println!("\n{target} (id {tid}) · {n} appearances over {games} doubles games · search d{search_depth}");
    println!("  win/loss           {wins}-{losses}  ({:.1}%)", wins as f64 / (wins + losses).max(1) as f64 * 100.0);
    println!("  active turns/game  {:.2}  (game length {:.2})", sum_active as f64 / nf, sum_turns as f64 / nf);
    println!("  min HP reached     {:.1}%  (mean over appearances)", sum_min_hp / nf);
    println!("  setup ever landed  {:.1}% of appearances (Attack delta > 0 at any point)", ever_boosted as f64 / nf * 100.0);

    // Teammate / opponent uplift: does the target's presence change what everyone ELSE does?
    // Every bucket excludes the target itself and normalises by active turns, so it isolates the
    // effect on other mons rather than re-counting the target's own output.
    let (mut mate_kos, mut mate_turns) = (0u64, 0u64);
    let (mut opp_kos, mut opp_turns) = (0u64, 0u64);
    let (mut ctl_kos, mut ctl_turns) = (0u64, 0u64);
    let (mut with_len, mut with_n, mut ctl_len, mut ctl_n) = (0u64, 0u64, 0u64, 0u64);
    for spec in &specs {
        let tr = play_doubles_game_instrumented(spec, &book, None);
        let sides = [(0u8, &tr.p0_ids, &tr.active_turns_p0), (1u8, &tr.p1_ids, &tr.active_turns_p1)];
        let target_side = sides.iter().find(|(_, ids, _)| ids.contains(&tid)).map(|(s, _, _)| *s);
        if target_side.is_some() {
            with_len += tr.turns as u64;
            with_n += 1;
        } else {
            ctl_len += tr.turns as u64;
            ctl_n += 1;
        }
        for (s, ids, turns) in sides.iter() {
            let kos = tr.kos.iter().filter(|k| k.killer_seat == *s && k.killer_id != tid).count() as u64;
            let act: u64 = ids
                .iter()
                .zip(turns.iter())
                .filter(|(id, _)| **id != tid)
                .map(|(_, t)| *t as u64)
                .sum();
            match target_side {
                Some(ts) if ts == *s => {
                    mate_kos += kos;
                    mate_turns += act;
                }
                Some(_) => {
                    opp_kos += kos;
                    opp_turns += act;
                }
                None => {
                    ctl_kos += kos;
                    ctl_turns += act;
                }
            }
        }
    }
    let per100 = |k: u64, t: u64| k as f64 / t.max(1) as f64 * 100.0;
    let base = per100(ctl_kos, ctl_turns);
    println!("\n  KOs per 100 active turns (excluding {target} itself):");
    println!(
        "    {target}'s teammates   {:>6.2}   ({:+.1}% vs control)",
        per100(mate_kos, mate_turns),
        (per100(mate_kos, mate_turns) / base - 1.0) * 100.0
    );
    println!(
        "    {target}'s opponents   {:>6.2}   ({:+.1}% vs control)",
        per100(opp_kos, opp_turns),
        (per100(opp_kos, opp_turns) / base - 1.0) * 100.0
    );
    println!("    control (no {target}) {:>6.2}", base);
    println!(
        "  game length          {:.2} turns with {target} vs {:.2} without",
        with_len as f64 / with_n.max(1) as f64,
        ctl_len as f64 / ctl_n.max(1) as f64
    );

    let total: u64 = usage.iter().sum();
    println!("\n  move usage over {total} acting turns:");
    for (mi, &c) in usage.iter().enumerate() {
        if c == 0 {
            continue;
        }
        let label = match mi {
            125 => "<switch>".to_string(),
            126 => "<rest/no-op>".to_string(),
            _ => roster.move_name(tid, mi as u8),
        };
        println!("    {:<20} {:>7}  {:>5.1}%", label, c, c as f64 / total.max(1) as f64 * 100.0);
    }
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let target = arg(&args, "--mon");
    let games = arg_u(&args, "--games", if target.is_some() { 400 } else { 10_000 }) as usize;
    let seed = arg_u(&args, "--seed", 0xbeefcafe) as u32;
    let seed_base = arg_u(&args, "--seed-base", 10_000) as u32;
    let field = arg(&args, "--field")
        .map(|v| chomp_strategies::sim::Field::parse(&v).expect("--field: none | flux | elemental | unstable"))
        .unwrap_or(chomp_strategies::sim::Field::None);
    let default_threads = std::thread::available_parallelism().map(|n| n.get()).unwrap_or(4);
    let threads = arg_u(&args, "--threads", default_threads as u64) as usize;

    let chomp_root = chomp_root();

    let roster = load_roster(&chomp_root);
    if let Some(target) = target {
        let mode = arg(&args, "--mode").unwrap_or_else(|| "doubles".to_string());
        assert_eq!(mode, "doubles", "--mon is a doubles diagnostic");
        let search_depth = arg_u(&args, "--search-depth", 0) as u32;
        let rotate = args.iter().any(|a| a == "--rotate");
        mon_diagnostic(&roster, &target, games, seed, seed_base, rotate, search_depth);
        return;
    }
    eprintln!("analyze: {} mons · {} games · {} threads · seed {:#x}", roster.mons.len(), games, threads, seed);

    // Optional pilot override: --p1 <strat> --p0 <strat> runs that single matched-draft matchup
    // (e.g. --p1 nopeek --p0 greedy for the no-peek-vs-peek split). Default = the full basket.
    let p1 = arg(&args, "--p1");
    let p0 = arg(&args, "--p0");

    // --rotate equips a uniform 4-subset of each mon's catalog per drafted slot (default: lanes 0-3).
    let rotate = args.iter().any(|a| a == "--rotate");
    let mode = arg(&args, "--mode").unwrap_or_else(|| "singles".to_string());
    // Doubles only: 0 = epsilon-greedy pilot (damaging moves only), >=1 = maximin search (also
    // enumerates setup moves), so this toggles whether setup mons can be piloted at all.
    let search_depth = arg_u(&args, "--search-depth", 0) as u32;
    if mode == "doubles" && search_depth >= 1 {
        eprintln!("  pilot: doubles maximin search d{search_depth} (setup moves enumerated)");
    }
    if rotate {
        eprintln!("  loadouts: rotated (uniform 4-subset per drafted slot)");
    }

    // --progress streams the ranked table to stderr as slices land, so a long run is watchable
    // without waiting for the final fold. stdout stays the single clean result table.
    let stream = args.iter().any(|a| a == "--progress");
    let reporter = |a: &MonAnalysis, done: usize, total: usize| {
        let mut ids: Vec<u32> = a.per_mon.keys().copied().collect();
        ids.sort_by(|&x, &y| a.per_mon[&y].win_rate().partial_cmp(&a.per_mon[&x].win_rate()).unwrap());
        let line = ids
            .iter()
            .map(|id| format!("{} {:.1}", roster.mon_name(*id), a.per_mon[id].win_rate() * 100.0))
            .collect::<Vec<_>>()
            .join(" · ");
        eprintln!("[{:>3}% {}/{}] {}", done * 100 / total.max(1), done, total, line);
    };
    let progress: Option<&dyn Fn(&MonAnalysis, usize, usize)> = if stream { Some(&reporter) } else { None };

    let started = std::time::Instant::now();
    let a = if mode == "doubles" {
        run_doubles_mon_analysis(&roster, games, seed, seed_base, threads, rotate, search_depth, progress)
    } else {
        match (&p1, &p0) {
            (Some(p1s), Some(p0s)) => {
                let pair = (
                    bots::parse(p1s).expect("bad --p1 strategy"),
                    bots::parse(p0s).expect("bad --p0 strategy"),
                );
                eprintln!("  pilots: p1={p1s} vs p0={p0s}");
                if rotate {
                    run_mon_analysis_rotated(&roster, games, seed, seed_base, threads, Some(&[pair]), progress, field)
                } else {
                    run_mon_analysis_with(&roster, games, seed, seed_base, threads, &[pair], progress)
                }
            }
            _ if rotate => run_mon_analysis_rotated(&roster, games, seed, seed_base, threads, None, progress, field),
            _ => run_mon_analysis(&roster, games, seed, seed_base, threads, progress),
        }
    };
    let elapsed = started.elapsed().as_secs_f64();

    // Per-mon table, sorted by win rate. KOd = KOs dealt, KOt = KOs taken; (W)/(L) split by game result.
    let mut ids: Vec<u32> = a.per_mon.keys().copied().collect();
    ids.sort_by(|&x, &y| a.per_mon[&y].win_rate().partial_cmp(&a.per_mon[&x].win_rate()).unwrap());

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
        print!("{:<9}", "");
        for id in &ids {
            print!("{:>7}", short(&roster.mon_name(*id)));
        }
        println!();
        for kid in &ids {
            print!("{:<9}", short(&roster.mon_name(*kid)));
            for vid in &ids {
                if kid == vid {
                    print!("{:>7}", "·");
                } else {
                    print!("{:>7}", a.ko_matrix.get(&(*kid, *vid)).copied().unwrap_or(0));
                }
            }
            println!();
        }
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
