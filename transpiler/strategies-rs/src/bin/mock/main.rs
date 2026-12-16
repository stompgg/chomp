//! Mock A/B — counterfactual win-rate change from a move tweak on matched drafts.
//!
//!   T1 parameter overlay on an existing inline move:
//!     cargo run --release -p chomp-strategies --bin mock -- --mon Xmon --lane 1 --power 80 --games 10000
//!   T2 loop-driven mock moves (conditional power from live state; `mock2::batch1`):
//!     cargo run --release -p chomp-strategies --bin mock -- --t2 [--only NAME] [--ceiling] --games 10000
//!   Kit lab: paired loadout A/B for one mon — catalog candidates or parametric inline what-ifs
//!   swapped into each lane on forced-mon drafts (see `kit.rs`):
//!     cargo run --release -p chomp-strategies --bin mock -- --kit --mon Gorillax --cands "Haymaker,Sunder"
//!     cargo run --release -p chomp-strategies --bin mock -- --kit --mon Iblivion --inline "Bolt=Lightning/Physical/{50|60}/2/0" --slots 1,3
//!   Move map (each catalog lane's inline/deployed status and packed fields), to pick T1-testable tweaks:
//!     cargo run --release -p chomp-strategies --bin mock -- --list

mod kit;

use chomp_engine::moves::MoveSlotLib;
use chomp_rt::U256;
use chomp_strategies::bots;
use chomp_strategies::cli::{arg, arg_u, chomp_root};
use chomp_strategies::mock::{lane_is_inline, run_mock_ab, MoveOverride};
use chomp_strategies::mock2;
use chomp_strategies::roster::{load_roster, Roster};

fn field(word: U256, mask: u64, shift: u32) -> u64 {
    u64::try_from((word >> shift) & U256::from(mask)).unwrap_or(0)
}

fn class_name(c: u64) -> &'static str {
    match c {
        0 => "Physical",
        1 => "Special",
        2 => "Self",
        _ => "Other",
    }
}

/// Per mon, each catalog lane's name, inline/deployed status, and (for inline moves) the packed
/// base power / stamina / class.
fn list_moves(roster: &Roster) {
    for m in &roster.mons {
        println!("\n{} (id {}):", m.name, m.id);
        for (l, cm) in m.catalog.iter().enumerate() {
            let inline = MoveSlotLib::isInline(cm.word);
            let tag = if l >= 4 { "  (rotating, not in default loadout)" } else { "" };
            if inline {
                let bp = field(cm.word, 0xFF, 248);
                let cls = field(cm.word, 0x3, 246);
                let pri = field(cm.word, 0x3, 244);
                let stam = field(cm.word, 0xF, 236);
                let ea = field(cm.word, 0xFF, 228);
                println!(
                    "  [{l}] {:<22} INLINE   pow={bp:<3} stam={stam} class={:<8} pri={pri} effAcc={ea}{tag}",
                    cm.name,
                    class_name(cls)
                );
            } else {
                println!("  [{l}] {:<22} deployed (contract move — T1 overlay inert; needs T2){tag}", cm.name);
            }
        }
    }
}

/// T1: overlay power / stamina / accuracy / priority on one inline lane and A/B it.
fn t1(args: &[String], roster: &Roster, games: usize, seed: u32, seed_base: u32, threads: usize) {
    let mon = arg(args, "--mon").expect("--mon <name> required");
    let lane = arg_u(args, "--lane", 0) as usize;
    let ov = MoveOverride {
        base_power: arg(args, "--power").map(|v| v.parse().unwrap()),
        stamina: arg(args, "--stamina").map(|v| v.parse().unwrap()),
        effect_accuracy: arg(args, "--acc").map(|v| v.parse().unwrap()),
        priority: arg(args, "--priority").map(|v| v.parse().unwrap()),
    };

    let target = roster.mons.iter().find(|m| m.name == mon).expect("mon name in roster").id;
    let move_name = roster.move_name(target, lane as u8);

    eprintln!("mock: {} lane {} ({}) · {} games/side · seed {:#x}", mon, lane, move_name, games, seed);
    if !lane_is_inline(roster, target, lane) {
        eprintln!("  WARNING: {move_name} is a deployed (address-word) move — the overlay is inert; needs a T2 mock.");
    }

    let started = std::time::Instant::now();
    let (base, overlaid) = run_mock_ab(roster, games, seed, seed_base, threads, target, lane, ov);
    let elapsed = started.elapsed().as_secs_f64();

    println!("\n{} — {} overlay {:?}", mon, move_name, ov);
    println!("  baseline : win {:>5.1}%   KOd/g {:>4.2}   act.t/g {:>5.2}", base.win_rate() * 100.0, base.kos_dealt() as f64 / base.games().max(1) as f64, base.active_turns() as f64 / base.games().max(1) as f64);
    println!("  overlaid : win {:>5.1}%   KOd/g {:>4.2}   act.t/g {:>5.2}", overlaid.win_rate() * 100.0, overlaid.kos_dealt() as f64 / overlaid.games().max(1) as f64, overlaid.active_turns() as f64 / overlaid.games().max(1) as f64);
    println!("  Δ win    : {:+.1} pts", (overlaid.win_rate() - base.win_rate()) * 100.0);

    eprintln!("\n2×{} games in {:.2}s", games, elapsed);
}

/// T2: A/B each loop-driven mock move in `mock2::batch1` against the move it replaces.
fn t2(args: &[String], roster: &Roster, games: usize, seed: u32, seed_base: u32, threads: usize) {
    let mocks: Vec<_> = mock2::batch1();
    let only = arg(args, "--only");
    // --ceiling runs the A/B under the no-peek pilots (which play the reads/setups the greedy basket
    // ignores), surfacing a conditional/yomi move's upside rather than just its floor.
    let ceiling = args.iter().any(|a| a == "--ceiling");
    eprintln!("mock2: {} moves · {} games/side · {}", mocks.len(), games, if ceiling { "no-peek ceiling" } else { "greedy-basket floor" });
    println!("\n{:<16} {:<10} {:>7} {:>8} {:>8} | {:>8} {:>8}", "move", "mon", "lane", "win%", "Δ win", "KOd/g", "ΔKOd/g");

    let started = std::time::Instant::now();
    for m in &mocks {
        if let Some(ref name) = only {
            if m.name != name {
                continue;
            }
        }
        let replaced = roster.move_name(roster.mons.iter().find(|x| x.name == m.mon).unwrap().id, m.lane as u8);
        let (base, mocked) = if ceiling {
            mock2::run_mock_ab_with(roster, m, games, seed, seed_base, threads, &[(bots::NOPEEK, bots::NOPEEK)])
        } else {
            mock2::run_mock_ab(roster, m, games, seed, seed_base, threads)
        };
        let bg = base.games().max(1) as f64;
        let mg = mocked.games().max(1) as f64;
        let bkod = base.kos_dealt() as f64 / bg;
        let mkod = mocked.kos_dealt() as f64 / mg;
        println!(
            "{:<16} {:<10} {:>7} {:>7.1}% {:>+7.1} | {:>8.2} {:>+7.2}   (replaces {})",
            m.name,
            m.mon,
            m.lane,
            mocked.win_rate() * 100.0,
            (mocked.win_rate() - base.win_rate()) * 100.0,
            mkod,
            mkod - bkod,
            replaced,
        );
    }
    eprintln!("\ndone in {:.1}s", started.elapsed().as_secs_f64());
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let kit_mode = args.iter().any(|a| a == "--kit");
    let games = arg_u(&args, "--games", if kit_mode { 2000 } else { 10_000 }) as usize;
    let seed = arg_u(&args, "--seed", 0xbeefcafe) as u32;
    let seed_base = arg_u(&args, "--seed-base", 10_000) as u32;
    let default_threads = std::thread::available_parallelism().map(|n| n.get()).unwrap_or(4);
    let threads = arg_u(&args, "--threads", default_threads as u64) as usize;

    let chomp_root = chomp_root();
    let roster = load_roster(&chomp_root);

    if args.iter().any(|a| a == "--list") {
        list_moves(&roster);
    } else if kit_mode {
        kit::run(&args, &roster, games, seed, seed_base, threads);
    } else if args.iter().any(|a| a == "--t2") {
        t2(&args, &roster, games, seed, seed_base, threads);
    } else {
        t1(&args, &roster, games, seed, seed_base, threads);
    }
}
