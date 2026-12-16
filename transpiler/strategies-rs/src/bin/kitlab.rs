//! Kit lab — paired loadout A/B for one mon. Forces `--mon` onto one side of every draft
//! (alternating seats, random team position), then replays the SAME seeds and teams with the
//! base kit (catalog lanes 0-3) and with each candidate swapped into each of the 4 lanes.
//! Reports the mon-side score (draw = 0.5), the paired delta vs base with its standard error,
//! and how often the mon picks each lane while active.
//!
//!   CHOMP_ROOT=<root with candidate rows in moves.csv> \
//!   cargo run --release -p chomp-strategies --bin kitlab -- \
//!     --mon Gorillax --cands "Haymaker,Vent Rage,Sunder" --games 2000 --pilot search-d1
//!
//! Candidates are resolved by move name from the mon's catalog (moves.csv rows past lane 3),
//! so their InputType/TargetSpec come from the CSV like any other move.
//!
//! Parametric what-ifs (no contract, no CSV row): `--inline` takes `;`-separated specs
//! `Label=Type/Class/Power/Stamina/Priority[/Effect@Accuracy]`, where any field may list
//! alternatives as `{a|b|c}` (the cartesian product is swept). These are plain inline moves, so the
//! engine runs them natively and the pilot sees them exactly. `--slots 0,3` limits the lanes tried.
//!
//!   kitlab --mon Iblivion --inline "Bolt=Lightning/Physical/{50|60|70}/2/0" --slots 1,3
//!
//! The power field may scale with a level the mon carries: `30+20*Baselight` (optionally
//! `30+20*Baselight<=90`) is recomputed from the mon's own effect data at the top of every turn,
//! before the pilots decide. APPROXIMATE: the pilot sees this turn's power exactly, but its
//! lookahead holds the power fixed — so level-scaled what-ifs read slightly pessimistic.
//!
//! Extra columns: `retention` = the lowest variant/base usage ratio among the lanes NOT replaced
//! (does the candidate crowd out a move it sits beside?); `hole_pts` = mean paired delta over
//! drafts with one of the base kit's 4 worst opponents minus the same over its 4 best (does it fill
//! a hole or pad a strength?); `movers` = the opposing mons whose drafts moved most.

use chomp_engine::Structs::Mon;
use chomp_rt::{Address, B256, U256};
use chomp_strategies::arena::{build_team_mon, Wrand};
use chomp_strategies::bots;
use chomp_strategies::evaluator::DEFAULT_WEIGHTS;
use chomp_strategies::game::{play_game_prehooked, BotName, GameSpec};
use chomp_strategies::mock2::write_word;
use chomp_strategies::roster::{self, inline_word, load_roster, Roster};
use chomp_strategies::sim::Field;
use chomp_strategies::view::{active_mon_indices, effect_level, Seat};
use std::collections::HashMap;
use std::path::PathBuf;

const TEAM_SIZE: usize = 4;
const MAX_TURNS: u32 = 300;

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

/// One draft: the mon's seat, its team position, and both teams' ids.
struct Draft {
    seed: u32,
    mon_seat: u8,
    mon_pos: usize,
    p0_ids: Vec<u32>,
    p1_ids: Vec<u32>,
}

fn drafts(roster: &Roster, mon_id: u32, games: usize, wseed: u32, seed_base: u32) -> Vec<Draft> {
    let mut rng = Wrand::new(wseed);
    let others: Vec<u32> = roster.mons.iter().map(|m| m.id).filter(|&id| id != mon_id).collect();
    let mut out = Vec::with_capacity(games);
    for i in 0..games {
        let mut pool = others.clone();
        let mut mine: Vec<u32> = (0..TEAM_SIZE - 1)
            .map(|_| pool.remove((rng.next() * pool.len() as f64) as usize))
            .collect();
        let pos = ((rng.next() * TEAM_SIZE as f64) as usize).min(TEAM_SIZE - 1);
        mine.insert(pos, mon_id);
        let mut pool = others.clone();
        let theirs: Vec<u32> =
            (0..TEAM_SIZE).map(|_| pool.remove((rng.next() * pool.len() as f64) as usize)).collect();
        let mon_seat = (i % 2) as u8;
        let (p0_ids, p1_ids) = if mon_seat == 0 { (mine, theirs) } else { (theirs, mine) };
        out.push(Draft { seed: seed_base.wrapping_add(i as u32), mon_seat, mon_pos: pos, p0_ids, p1_ids });
    }
    out
}

#[derive(Default, Clone)]
struct Tally {
    score: Vec<f64>, // per game, mon side: 1 win, 0.5 draw, 0 loss
    lane: [u64; 4],
    switch: u64,
    rest: u64,
    errors: u32,
}

impl Tally {
    fn decisions(&self) -> u64 {
        self.lane.iter().sum::<u64>() + self.switch + self.rest
    }
    fn mean(&self) -> f64 {
        let ok: Vec<f64> = self.score.iter().copied().filter(|x| !x.is_nan()).collect();
        ok.iter().sum::<f64>() / ok.len().max(1) as f64
    }
}

fn play_variant(
    roster: &Roster,
    drafts: &[Draft],
    mon_kit: &Mon,
    rule: Option<(&Rule, usize)>,
    pilot: BotName,
    book: &HashMap<String, Address>,
    threads: usize,
) -> Tally {
    let mon_of = |id: u32| roster.mon_by_id(id).expect("mon id");
    let build = |ids: &[u32], is_mon_side: bool, pos: usize| -> Vec<Mon> {
        ids.iter()
            .enumerate()
            .map(|(k, &id)| if is_mon_side && k == pos { mon_kit.clone() } else { build_team_mon(mon_of(id)) })
            .collect()
    };
    let specs: Vec<GameSpec> = drafts
        .iter()
        .map(|d| GameSpec {
            seed: d.seed,
            max_turns: MAX_TURNS,
            mons_per_team: TEAM_SIZE as u64,
            p0_team: build(&d.p0_ids, d.mon_seat == 0, d.mon_pos),
            p1_team: build(&d.p1_ids, d.mon_seat == 1, d.mon_pos),
            p0_ids: d.p0_ids.clone(),
            p1_ids: d.p1_ids.clone(),
            field: Field::None,
            p0_strategy: pilot,
            p1_strategy: pilot,
            peek_seat: None,
            p0_weights: DEFAULT_WEIGHTS,
            p1_weights: DEFAULT_WEIGHTS,
            p0_search_depth: 0,
            p1_search_depth: 0,
            p0_search_peek: false,
            p1_search_peek: false,
            p0_search_mixed: false,
            p1_search_mixed: false,
            p0_search_opts: Default::default(),
            p1_search_opts: Default::default(),
        })
        .collect();

    let run_one = |i: usize| -> Option<(f64, [u64; 4], u64, u64)> {
        let d = &drafts[i];
        let mut lane = [0u64; 4];
        let (mut sw, mut rest) = (0u64, 0u64);
        let obs = Seat { cpu: 1 };
        let r = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            let pre = |sim: &mut chomp_strategies::sim::Sim, _t: u32| {
                if let Some((r, lane)) = rule {
                    let bk = sim.battle_key;
                    let level = effect_level(sim, bk, d.mon_seat as u64, d.mon_pos, &r.effect).unwrap_or(0);
                    let w = with_power(mon_kit.moves[lane], (r.base + r.per * level).min(r.cap));
                    write_word(sim, bk, d.mon_seat as u64, d.mon_pos, lane, w);
                }
            };
            play_game_prehooked(&specs[i], book, false, pre, |sim, _t, moves, _salts| {
                let bk: B256 = sim.battle_key;
                let (a0, a1) = active_mon_indices(sim, obs, bk);
                let active = if d.mon_seat == 0 { a0 } else { a1 };
                if active != d.mon_pos {
                    return;
                }
                if let Some(mv) = moves[d.mon_seat as usize] {
                    match mv.move_index {
                        0..=3 => lane[mv.move_index as usize] += 1,
                        125 => sw += 1,
                        _ => rest += 1,
                    }
                }
            })
        }));
        let out = r.ok()?;
        let score = match out.winner_seat {
            Some(w) if w as u8 == d.mon_seat => 1.0,
            Some(_) => 0.0,
            None => 0.5,
        };
        Some((score, lane, sw, rest))
    };

    let n = drafts.len();
    let results: Vec<Option<(f64, [u64; 4], u64, u64)>> = {
        let slots = std::sync::Mutex::new(vec![None; n]);
        let next = std::sync::atomic::AtomicUsize::new(0);
        std::thread::scope(|s| {
            for _ in 0..threads.max(1) {
                s.spawn(|| loop {
                    let i = next.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
                    if i >= n {
                        break;
                    }
                    let r = run_one(i);
                    slots.lock().unwrap()[i] = Some(r);
                });
            }
        });
        slots.into_inner().unwrap().into_iter().map(|r| r.expect("filled")).collect()
    };

    let mut t = Tally::default();
    for r in results {
        match r {
            Some((score, lane, sw, rest)) => {
                t.score.push(score);
                for k in 0..4 {
                    t.lane[k] += lane[k];
                }
                t.switch += sw;
                t.rest += rest;
            }
            None => {
                t.errors += 1;
                t.score.push(f64::NAN);
            }
        }
    }
    t
}

/// Paired mean difference and its standard error over games both variants finished.
fn paired(a: &Tally, base: &Tally) -> (f64, f64, usize) {
    let diffs: Vec<f64> = a
        .score
        .iter()
        .zip(&base.score)
        .filter(|(x, y)| !x.is_nan() && !y.is_nan())
        .map(|(x, y)| x - y)
        .collect();
    let n = diffs.len().max(1) as f64;
    let m = diffs.iter().sum::<f64>() / n;
    let var = diffs.iter().map(|d| (d - m) * (d - m)).sum::<f64>() / (n - 1.0).max(1.0);
    (m, (var / n).sqrt(), diffs.len())
}

/// Level-scaled power: `base + per * level(effect)`, capped.
#[derive(Clone)]
struct Rule {
    base: u64,
    per: u64,
    cap: u64,
    effect: String,
}

/// One kit variant: the move word to put in a lane, and an optional per-turn power rule for it.
#[derive(Clone)]
struct Variant {
    label: String,
    word: U256,
    rule: Option<Rule>,
}

fn with_power(word: U256, power: u64) -> U256 {
    let mask: U256 = U256::from(0xFFu64) << 248;
    (word & !mask) | (U256::from(power.min(255)) << 248)
}

/// Expand `{a|b}` alternatives in a spec into every combination.
fn expand(spec: &str) -> Vec<String> {
    match (spec.find('{'), spec.find('}')) {
        (Some(i), Some(j)) if j > i => spec[i + 1..j]
            .split('|')
            .flat_map(|alt| expand(&format!("{}{}{}", &spec[..i], alt.trim(), &spec[j + 1..])))
            .collect(),
        _ => vec![spec.to_string()],
    }
}

/// `Label=Type/Class/Power/Stamina/Priority[/Effect@Acc]` -> a variant (power may be `B+P*Effect[<=C]`).
fn parse_inline(spec: &str) -> Variant {
    let (label, body) = spec.split_once('=').unwrap_or_else(|| panic!("--inline {spec:?}: want Label=Type/Class/..."));
    let f: Vec<&str> = body.split('/').map(str::trim).collect();
    assert!(f.len() == 5 || f.len() == 6, "--inline {spec:?}: want Type/Class/Power/Stamina/Priority[/Effect@Acc]");
    let num = |s: &str| s.trim().parse::<u64>().unwrap_or_else(|_| panic!("--inline {spec:?}: bad number {s:?}"));
    let (effect, acc) = match f.get(5) {
        Some(e) => {
            let (name, acc) = e.split_once('@').unwrap_or((e, "100"));
            (Some(name.to_string()), num(acc))
        }
        None => (None, 0),
    };
    let rule = f[2].contains('*').then(|| {
        let (expr, cap) = f[2].split_once("<=").map(|(e, c)| (e, num(c))).unwrap_or((f[2], 255));
        let (base, term) = expr.split_once('+').unwrap_or(("0", expr));
        let (per, eff) = term.split_once('*').expect("power rule: B+P*Effect");
        Rule { base: num(base), per: num(per), cap, effect: eff.trim().to_string() }
    });
    let nominal = rule.as_ref().map_or_else(|| num(f[2]), |r| r.base.min(r.cap));
    let word = inline_word(f[0], f[1], nominal, num(f[3]), num(f[4]), effect.as_deref(), acc);
    Variant { label: format!("{}[{}]", label.trim(), body.replace('/', " ")), word, rule }
}

/// Lowest variant/base usage ratio over the lanes other than `slot`.
fn retention(t: &Tally, base: &Tally, slot: usize) -> f64 {
    let u = |x: &Tally, k: usize| x.lane[k] as f64 / x.decisions().max(1) as f64;
    (0..4).filter(|&k| k != slot && base.lane[k] > 0).map(|k| u(t, k) / u(base, k)).fold(f64::INFINITY, f64::min)
}

/// (hole_pts, movers): per-opponent paired deltas over drafts whose opposing team holds that mon.
fn matchups(roster: &Roster, ds: &[Draft], t: &Tally, base: &Tally) -> (f64, String) {
    let mut rows: Vec<(String, f64, f64)> = Vec::new(); // (name, base score, delta)
    for m in &roster.mons {
        let (mut bs, mut d, mut n) = (0.0, 0.0, 0usize);
        for (i, dr) in ds.iter().enumerate() {
            let opp = if dr.mon_seat == 0 { &dr.p1_ids } else { &dr.p0_ids };
            let (x, y) = (t.score[i], base.score[i]);
            if opp.contains(&m.id) && !x.is_nan() && !y.is_nan() {
                bs += y;
                d += x - y;
                n += 1;
            }
        }
        if n > 0 {
            rows.push((m.name.clone(), bs / n as f64, d / n as f64));
        }
    }
    rows.sort_by(|a, b| a.1.partial_cmp(&b.1).unwrap());
    let k = 4.min(rows.len() / 2);
    let mean = |r: &[(String, f64, f64)]| r.iter().map(|x| x.2).sum::<f64>() / r.len().max(1) as f64;
    let hole = 100.0 * (mean(&rows[..k]) - mean(&rows[rows.len() - k..]));
    rows.sort_by(|a, b| b.2.abs().partial_cmp(&a.2.abs()).unwrap());
    let movers = rows.iter().take(4).map(|r| format!("{} {:+.1}", r.0, 100.0 * r.2)).collect::<Vec<_>>().join(", ");
    (hole, movers)
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let games = arg_u(&args, "--games", 2000) as usize;
    let wseed = arg_u(&args, "--seed", 0xbeefcafe) as u32;
    let seed_base = arg_u(&args, "--seed-base", 10_000) as u32;
    let threads = arg_u(
        &args,
        "--threads",
        std::thread::available_parallelism().map(|n| n.get() as u64).unwrap_or(4),
    ) as usize;
    let mon_name = arg(&args, "--mon").expect("--mon NAME");
    let cands: Vec<String> = arg(&args, "--cands")
        .map(|s| s.split(',').map(|x| x.trim().to_string()).filter(|x| !x.is_empty()).collect())
        .unwrap_or_default();
    let pilot_arg = arg(&args, "--pilot").unwrap_or_else(|| "search-d1".to_string());
    let pilot: BotName = bots::NAMES
        .iter()
        .copied()
        .find(|n| *n == pilot_arg)
        .unwrap_or_else(|| panic!("--pilot: unknown bot {pilot_arg}; known: {:?}", bots::NAMES));

    let chomp_root = std::env::var("CHOMP_ROOT").map(PathBuf::from).unwrap_or_else(|_| {
        PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("..").join("..").join("..")
    });
    let roster = load_roster(&chomp_root);
    let book = roster::address_book();
    let mon = roster.mons.iter().find(|m| m.name == mon_name).unwrap_or_else(|| panic!("no mon {mon_name}"));
    let base_names: Vec<String> = mon.catalog.iter().take(4).map(|c| c.name.clone()).collect();

    let ds = drafts(&roster, mon.id, games, wseed, seed_base);
    let base_kit = build_team_mon(mon);
    let base = play_variant(&roster, &ds, &base_kit, None, pilot, &book, threads);

    let usage = |t: &Tally, k: usize| 100.0 * t.lane[k] as f64 / t.decisions().max(1) as f64;
    println!(
        "# mon={} pilot={} games={} seed={:#x} base={:.1}% (errors {})",
        mon.name,
        pilot,
        games,
        wseed,
        100.0 * base.mean(),
        base.errors
    );
    println!(
        "# base usage: {} | switch {:.1}% rest {:.1}%",
        (0..4).map(|k| format!("{} {:.1}%", base_names[k], usage(&base, k))).collect::<Vec<_>>().join(", "),
        100.0 * base.switch as f64 / base.decisions().max(1) as f64,
        100.0 * base.rest as f64 / base.decisions().max(1) as f64,
    );
    println!("mon\tcandidate\tdropped\tscore%\tdelta_pts\tse_pts\tcand_usage%\tdropped_base_usage%\terrors\tvariant_lane_usage\tretention\thole_pts\tmovers");
    let mut variants: Vec<Variant> = cands
        .iter()
        .map(|cname| {
            let cm = mon
                .catalog
                .iter()
                .find(|c| &c.name == cname)
                .unwrap_or_else(|| panic!("{cname} not in {}'s catalog (add its moves.csv row)", mon.name));
            Variant { label: cname.clone(), word: cm.word, rule: None }
        })
        .collect();
    if let Some(specs) = arg(&args, "--inline") {
        for spec in specs.split(';').map(str::trim).filter(|x| !x.is_empty()) {
            variants.extend(expand(spec).iter().map(|x| parse_inline(x)));
        }
    }
    let slots: Vec<usize> = arg(&args, "--slots")
        .map(|s| s.split(',').map(|x| x.trim().parse().expect("--slots")).collect())
        .unwrap_or_else(|| (0..4).collect());
    for v in &variants {
        let cname = &v.label;
        for &slot in &slots {
            let mut kit = base_kit.clone();
            kit.moves[slot] = v.word;
            let t = play_variant(&roster, &ds, &kit, v.rule.as_ref().map(|r| (r, slot)), pilot, &book, threads);
            let (d, se, _n) = paired(&t, &base);
            let (hole, movers) = matchups(&roster, &ds, &t, &base);
            println!(
                "{}\t{}\t{}\t{:.1}\t{:+.2}\t{:.2}\t{:.1}\t{:.1}\t{}\t{}\t{:.2}\t{:+.1}\t{}",
                mon.name,
                cname,
                base_names[slot],
                100.0 * t.mean(),
                100.0 * d,
                100.0 * se,
                usage(&t, slot),
                usage(&base, slot),
                t.errors,
                // Every lane's usage in the variant kit (candidate in `slot`): shows whether the
                // candidate crowds out a move it doesn't replace.
                (0..4)
                    .map(|k| format!(
                        "{} {:.1}%",
                        if k == slot { cname.as_str() } else { base_names[k].as_str() },
                        usage(&t, k)
                    ))
                    .collect::<Vec<_>>()
                    .join(", "),
                retention(&t, &base, slot),
                hole,
                movers
            );
        }
    }
}
