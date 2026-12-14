//! Doubles paired A/B of an eval / opponent-model config against the shipped doubles Hell.
//!
//!   devalab --cand "nash=200" --opps doubles-search-d1,doubles-hard,doubles-shipped --games 300
//!
//! Tokens: bot=NAME wboost=X wbench=X nash=N mean=X gate=0|1 wstatus=X wskip=X.

use chomp_strategies::arena::{doubles_paired_ab, doubles_probe, DoublesSideCfg};
use chomp_strategies::bots;
use chomp_strategies::doubles::DoublesEvalW;
use chomp_strategies::roster::load_roster;
use std::path::PathBuf;

fn arg(args: &[String], flag: &str) -> Option<String> {
    args.iter().position(|a| a == flag).and_then(|i| args.get(i + 1)).cloned()
}
fn arg_u(args: &[String], flag: &str, def: u64) -> u64 {
    match arg(args, flag) {
        Some(v) if v.starts_with("0x") => u64::from_str_radix(&v[2..], 16).unwrap_or(def),
        Some(v) => v.parse().unwrap_or(def),
        None => def,
    }
}

fn parse(spec: &str) -> DoublesSideCfg {
    let mut c = DoublesSideCfg { bot: bots::DOUBLES_SPARSE_SHIPPED, eval: DoublesEvalW::default(), ..Default::default() };
    for tok in spec.split(|ch| ch == ';' || ch == ' ').map(str::trim).filter(|t| !t.is_empty()) {
        let (k, v) = tok.split_once('=').unwrap_or((tok, ""));
        match k {
            "bot" => c.bot = bots::parse(v).expect("bot="),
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

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let games = arg_u(&args, "--games", 300) as usize;
    let seed = arg_u(&args, "--seed", 0xbeefcafe) as u32;
    let seed_base = arg_u(&args, "--seed-base", 10_000) as u32;
    let threads = arg_u(&args, "--threads", std::thread::available_parallelism().map(|n| n.get()).unwrap_or(4) as u64)
        as usize;
    let cand = parse(&arg(&args, "--cand").unwrap_or_default());
    let base = parse(&arg(&args, "--base").unwrap_or_default());
    let opps = arg(&args, "--opps").unwrap_or_else(|| "doubles-search-d1,doubles-hard".to_string());
    let root = std::env::var("CHOMP_ROOT").map(PathBuf::from).unwrap_or_else(|_| {
        PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("..").join("..").join("..")
    });
    let roster = load_roster(&root);
    eprintln!("cand {} {:?}\nbase {} {:?}", cand.bot, cand.eval, base.bot, base.eval);
    println!("{:>18} {:>6} {:>15} {:>15} {:>16} {:>9} {:>16} {:>6}", "opponent", "drafts", "cand", "base", "diff (paired)", "draws c/b", "diff draw=loss", "secs");
    if args.iter().any(|a| a == "--probe") {
        for o in opps.split(',') {
            let rows = doubles_probe(&roster, cand, parse(&format!("bot={o}")), games, seed, seed_base, threads);
            let n = rows.len() as f64;
            let draws = rows.iter().filter(|r| r.0.is_none()).count();
            let wins = rows.iter().filter(|r| r.0 == Some(true)).count();
            let turns: f64 = rows.iter().map(|r| r.1 as f64).sum::<f64>() / n;
            let frac = |f: &dyn Fn(&(Option<bool>, u32, f64, i64)) -> bool| rows.iter().filter(|r| f(r)).count() as f64 / n * 100.0;
            println!(
                "{o:>22}: {} games  cand wins {:.1}%  draws {draws} ({:.1}%)  avg turns {turns:.1}  |boost|>2 {:.1}%  >5 {:.1}%  >50 {:.1}%  stamina>5 {:.1}%  >10 {:.1}%",
                rows.len(), wins as f64 / n * 100.0, draws as f64 / n * 100.0,
                frac(&|r| r.2 > 2.0), frac(&|r| r.2 > 5.0), frac(&|r| r.2 > 50.0), frac(&|r| r.3 > 5), frac(&|r| r.3 > 10)
            );
        }
        return;
    }
    for o in opps.split(',') {
        let t = std::time::Instant::now();
        let opp = parse(&format!("bot={o}"));
        let r = doubles_paired_ab(&roster, cand, base, opp, games, seed, seed_base, threads);
        println!(
            "{:>18} {:>6} {:>6.1}% ±{:>4.1}  {:>6.1}% ±{:>4.1}  {:>+6.1} ±{:>4.1}pt {:>4}/{:<4} {:>+6.1} ±{:>4.1}pt {:>6.0}",
            o, r.drafts, r.cand_rate() * 100.0, r.cand_ci() * 100.0, r.base_rate() * 100.0, r.base_ci() * 100.0,
            r.diff() * 100.0, r.diff_ci() * 100.0, r.cand_draws, r.base_draws, r.diff_dl() * 100.0, r.diff_dl_ci() * 100.0, t.elapsed().as_secs_f64()
        );
    }
}
