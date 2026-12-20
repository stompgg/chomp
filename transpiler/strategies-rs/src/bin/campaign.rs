//! Campaign difficulty: whole roguelike runs (campaign.rs) of a player pilot against CPU teams:
//! P(clear battle k), the median battle reached, and the win rate per battle.
//!
//!   campaign --tiers hard,hard/hard/hard/persona/persona --runs 1000
//!
//! Defaults are the decided run (`Rules::default`, schedule `c3`, sensible pick, Hell player).
//! `--tiers` takes one tier per battle as `hard/hard/persona/persona/hard`, or CPU sets
//! (`brawler+explorer+countdown-doubles`) drawn per offer among those of the battle's mode.
//! `--schedules c3,none,name=text` (`campaign::Schedule`), `--picks sensible,random`,
//! `--opp-sizes 2,3,3,4,4`, `--revive-hp 1` (0: none), `--boon bless|stamina|crit|none`,
//! `--by-opp` (win rate against each opposing CPU), `--player hell`, `--seed S`, `--threads T`.
//! Data is read relative to CHOMP_ROOT.

use std::collections::BTreeMap;
use std::time::Instant;

use chomp_strategies::campaign::{play_run, Boon, OppPick, Rules, RunCfg, Schedule, Tier, STAGES};
use chomp_strategies::cli::{arg, arg_u, chomp_root, has, list, threads};
use chomp_strategies::game::run_batch;
use chomp_strategies::roster::{address_book, load_roster};

fn se(p: f64, n: f64) -> f64 {
    (p * (1.0 - p) / n).sqrt()
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let roster = load_roster(&chomp_root());
    let book = address_book();
    let seed = arg_u(&args, "--seed", 0xc0ffee) as u32;
    let threads = threads(&args);
    let t0 = Instant::now();
    let tiers = list(&args, "--tiers", "hard", |s| {
        let t: Vec<Tier> = s.split('/').map(Tier::parse).collect::<Option<_>>()?;
        let per: [Tier; 5] = match t.len() {
            1 => [t[0]; 5],
            5 => t.try_into().ok()?,
            _ => return None,
        };
        Some((s.to_string(), per))
    });
    let player = Tier::parse(&arg(&args, "--player").unwrap_or("hell".into())).expect("--player: a tier");
    let def = Rules::default();
    let rules = Rules {
        opp_sizes: arg(&args, "--opp-sizes").map_or(def.opp_sizes, |_| list(&args, "--opp-sizes", "", |v| v.parse().ok().filter(|n| (1..=4).contains(n))).try_into().expect("--opp-sizes: five sizes")),
        revive_hp: arg_u(&args, "--revive-hp", def.revive_hp as u64) as i64,
        boon: arg(&args, "--boon").map_or(def.boon, |b| Boon::parse(&b).expect("--boon: bless | stamina | crit | none")),
    };
    let n = arg_u(&args, "--runs", 1000) as usize;
    let schedules = list(&args, "--schedules", "c3", |s| {
        let (name, text) = match s.split_once('=') {
            Some((n, t)) => (n, t),
            None => (s, Schedule::preset(s)?),
        };
        Schedule::parse(name, text).map_err(|e| eprintln!("{e}")).ok()
    });
    let picks = list(&args, "--picks", "sensible", OppPick::parse);

    let mut items = Vec::new();
    for ti in 0..tiers.len() {
        for si in 0..schedules.len() {
            for pi in 0..picks.len() {
                items.extend((0..n).map(|i| (ti, si, pi, i)));
            }
        }
    }
    let results = run_batch(&items, threads, |&(ti, si, pi, i)| {
        let cfg = RunCfg { roster: &roster, book: &book, player, tiers: tiers[ti].1, rules, schedule: &schedules[si], pick: picks[pi] };
        play_run(&cfg, seed, i)
    });

    println!("player={} runs={n} {rules:?}", player.name());
    println!("tiers\tschedule\tpick\tn\tclear1\tclear2\tclear3\tclear4\tse4\tclear5\tse5\tmedian_reached\twin|reached b1..b5\terr");
    for (ti, t) in tiers.iter().enumerate() {
        for (si, s) in schedules.iter().enumerate() {
            for (pi, p) in picks.iter().enumerate() {
                let logs: Vec<_> = items.iter().zip(&results).filter(|(it, _)| (it.0, it.1, it.2) == (ti, si, pi)).map(|(_, r)| r).collect();
                let ok: Vec<_> = logs.iter().filter_map(|r| r.as_ref().ok()).collect();
                let nf = ok.len() as f64;
                let clear: Vec<f64> = (1..=STAGES.len()).map(|k| ok.iter().filter(|l| l.cleared() >= k).count() as f64 / nf).collect();
                let mut reached: Vec<usize> = ok.iter().map(|l| l.battles.len()).collect();
                reached.sort();
                let median = reached.get(reached.len() / 2).copied().unwrap_or(0);
                let cond: Vec<String> = (0..STAGES.len())
                    .map(|k| {
                        let at: Vec<bool> = ok.iter().filter_map(|l| l.battles.get(k).map(|b| b.won)).collect();
                        if at.is_empty() { "-".into() } else { format!("{:.0}%/{}", 100.0 * at.iter().filter(|w| **w).count() as f64 / at.len() as f64, at.len()) }
                    })
                    .collect();
                println!(
                    "{}\t{}\t{}\t{}\t{:.1}\t{:.1}\t{:.1}\t{:.1}\t{:.1}\t{:.1}\t{:.1}\t{median}\t{}\t{}",
                    t.0,
                    s.name,
                    p.name(),
                    ok.len(),
                    100.0 * clear[0],
                    100.0 * clear[1],
                    100.0 * clear[2],
                    100.0 * clear[3],
                    100.0 * se(clear[3], nf),
                    100.0 * clear[4],
                    100.0 * se(clear[4], nf),
                    cond.join(" "),
                    logs.len() - ok.len()
                );
            }
        }
    }
    if has(&args, "--by-opp") {
        println!("\nwin rate against each opposing CPU, per battle (wins/faced), all schedules and picks");
        println!("tiers\tcpu\tn\twin%\tse\tb1\tb2\tb3\tb4\tb5");
        for (ti, t) in tiers.iter().enumerate() {
            let mut by: BTreeMap<&str, [(u32, u32); 5]> = Default::default();
            for (it, r) in items.iter().zip(&results) {
                let (true, Ok(log)) = (it.0 == ti, r) else { continue };
                for (k, b) in log.battles.iter().enumerate() {
                    let e = &mut by.entry(b.opp).or_default()[k];
                    e.0 += b.won as u32;
                    e.1 += 1;
                }
            }
            for (cpu, per) in by {
                let (w, n) = per.iter().fold((0, 0), |a, e| (a.0 + e.0, a.1 + e.1));
                let p = w as f64 / n as f64;
                let cells: Vec<String> = per.iter().map(|e| if e.1 == 0 { "-".into() } else { format!("{:.0}%/{}", 100.0 * e.0 as f64 / e.1 as f64, e.1) }).collect();
                println!("{}\t{cpu}\t{n}\t{:.1}\t{:.1}\t{}", t.0, 100.0 * p, 100.0 * se(p, n as f64), cells.join("\t"));
            }
        }
    }
    let errs: Vec<_> = results.iter().filter_map(|r| r.as_ref().err()).collect();
    if !errs.is_empty() {
        eprintln!("{} runs errored (excluded)", errs.len());
        for e in errs.iter().take(5) {
            eprintln!("  {e}");
        }
    }
    eprintln!("wall {:.1}s on {threads} threads", t0.elapsed().as_secs_f64());
}
