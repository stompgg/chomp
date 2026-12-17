//! Paired A/B of a search config against the shipped Hell, across several opponents.
//!
//!   evalab --cand "settle=1" --opps greedy,heuristic,nopeek,hell-blind --games 400
//!   evalab --cand "f8=2" --base "" --opps h2h --games 2000
//!   evalab --mode doubles --cand "nash=200" --opps doubles-search-d1,doubles-hard --games 300
//!
//! Every draft is played with candidate and baseline each piloting both seats against the same
//! opponent, so the per-draft difference gives a paired interval. `h2h` as an opponent plays the
//! candidate directly against the baseline (singles: both blind).
//!
//! Singles configs are the shipped singles Hell edited by `HellCfg::parse` tokens (`d=N beam=N
//! int=N deep=N guide=N settle=N salts=N rank= dv= rt= rf= stall=N stallany peek blind legacy fN=X
//! w=...`); `--field` sets the battlefield. Doubles configs are the shipped doubles bot edited by
//! `bot=NAME d=N wboost=X wbench=X wstam=X wstatus=X wskip=X nash=N mean=X gate=0|1 sat`
//! (`d=N` pilots the full-width doubles search at depth N).

use chomp_strategies::arena::{doubles_h2h, doubles_paired_ab};
use chomp_strategies::doubles::DoublesSideCfg;
use chomp_strategies::bots;
use chomp_strategies::cli::{arg, arg_u, chomp_root};
use chomp_strategies::doubles::DoublesEvalW;
use chomp_strategies::roster::{load_roster, Roster};
use chomp_strategies::sim::Field;
use chomp_strategies::study::{h2h_blind, paired_ab, HellCfg, Paired, Pilot};

/// A doubles side config: the shipped doubles bot edited by space/semicolon-separated tokens.
fn parse_doubles(spec: &str) -> DoublesSideCfg {
    let mut c = DoublesSideCfg { bot: bots::DOUBLES_SPARSE_SHIPPED, eval: DoublesEvalW::default(), ..Default::default() };
    for tok in spec.split(|ch| ch == ';' || ch == ' ').map(str::trim).filter(|t| !t.is_empty()) {
        let (k, v) = tok.split_once('=').unwrap_or((tok, ""));
        match k {
            "bot" => c.bot = bots::parse(v).expect("bot="),
            "d" => {
                c.bot = bots::DOUBLES_SEARCH;
                c.depth = v.parse().expect("d=");
            }
            "wboost" => c.eval.w_boost = v.parse().unwrap(),
            "wbench" => c.eval.w_bench_stam = v.parse().unwrap(),
            "wstam" => c.eval.w_stamina = v.parse().unwrap(),
            "wstatus" => c.eval.w_status = v.parse().unwrap(),
            "wskip" => c.eval.w_skip = v.parse().unwrap(),
            "nash" => c.eval.interior_nash = v.parse().unwrap(),
            "mean" => c.eval.opp_mean_w = v.parse().unwrap(),
            "gate" => c.eval.gate_ko = v != "0",
            "sat" => c.eval.boost_sat = true,
            _ => panic!("unknown token {tok:?}"),
        }
    }
    c
}

fn row(width: usize, o: &str, r: &Paired, secs: f64) {
    println!(
        "{:>width$} {:>6} {:>6.1}% ±{:>4.1}  {:>6.1}% ±{:>4.1}  {:>+6.1} ±{:>4.1}pt {:>4}/{:<4} {:>+6.1} ±{:>4.1}pt {:>6.0}",
        o,
        r.drafts,
        r.cand_rate() * 100.0,
        r.cand_ci() * 100.0,
        r.base_rate() * 100.0,
        r.base_ci() * 100.0,
        r.diff() * 100.0,
        r.diff_ci() * 100.0,
        r.cand_draws,
        r.base_draws,
        r.diff_dl() * 100.0,
        r.diff_dl_ci() * 100.0,
        secs
    );
}

fn header(width: usize) {
    println!(
        "{:>width$} {:>6} {:>15} {:>15} {:>16} {:>9} {:>16} {:>6}",
        "opponent", "drafts", "cand", "base", "diff (paired)", "draws c/b", "diff draw=loss", "secs"
    );
}

#[allow(clippy::too_many_arguments)]
fn singles(args: &[String], roster: &Roster, opps: &str, games: usize, seed: u32, seed_base: u32, threads: usize) {
    let cand = HellCfg::parse(&arg(args, "--cand").unwrap_or_default());
    let base = HellCfg::parse(&arg(args, "--base").unwrap_or_default());
    let field = arg(args, "--field")
        .map(|v| Field::parse(&v).expect("--field: none | flux | elemental | unstable"))
        .unwrap_or(Field::None);
    eprintln!("cand {cand:?}\nbase {base:?}");
    header(12);
    for o in opps.split(',') {
        let t = std::time::Instant::now();
        let r = if o == "h2h" {
            h2h_blind(roster, &cand, &base, games, seed, seed_base, threads, field)
        } else {
            paired_ab(roster, &cand, &base, &Pilot::parse(o), games, seed, seed_base, threads, field)
        };
        row(12, o, &r, t.elapsed().as_secs_f64());
    }
}

#[allow(clippy::too_many_arguments)]
fn doubles(args: &[String], roster: &Roster, opps: &str, games: usize, seed: u32, seed_base: u32, threads: usize) {
    let cand = parse_doubles(&arg(args, "--cand").unwrap_or_default());
    let base = parse_doubles(&arg(args, "--base").unwrap_or_default());
    eprintln!("cand {} {:?}\nbase {} {:?}", cand.bot, cand.eval, base.bot, base.eval);
    header(18);
    for o in opps.split(',') {
        let t = std::time::Instant::now();
        let r = if o == "h2h" {
            doubles_h2h(roster, cand, base, games, seed, seed_base, threads)
        } else {
            doubles_paired_ab(roster, cand, base, parse_doubles(&format!("bot={o}")), games, seed, seed_base, threads)
        };
        row(18, o, &r, t.elapsed().as_secs_f64());
    }
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let mode = arg(&args, "--mode").unwrap_or_else(|| "singles".to_string());
    let dbl = match mode.as_str() {
        "singles" => false,
        "doubles" => true,
        m => panic!("--mode: singles | doubles (got {m})"),
    };
    let games = arg_u(&args, "--games", if dbl { 300 } else { 400 }) as usize;
    let seed = arg_u(&args, "--seed", 0xbeefcafe) as u32;
    let seed_base = arg_u(&args, "--seed-base", 10_000) as u32;
    let threads = arg_u(&args, "--threads", std::thread::available_parallelism().map(|n| n.get()).unwrap_or(4) as u64)
        as usize;
    let default_opps = if dbl { "doubles-search-d1,doubles-hard" } else { "greedy,heuristic,nopeek,hell-blind" };
    let opps = arg(&args, "--opps").unwrap_or_else(|| default_opps.to_string());
    let roster = load_roster(&chomp_root());
    if dbl {
        doubles(&args, &roster, &opps, games, seed, seed_base, threads);
    } else {
        singles(&args, &roster, &opps, games, seed, seed_base, threads);
    }
}
