//! Singles mon trace — what does one mon actually do in its games, and where do its wins come from?
//!
//! Forces `--mon` onto one side of every draft (as kitlab does) and, at every turn it is active,
//! replays the real turn on a fork (same moves and salts) to measure the outcome: HP the opposing
//! team lost, HP the mon lost, KOs either way, plus which of its effects / the battlefield effects
//! were active. Aggregates per action and per game (won / lost), and narrates `--narrate N` games.
//!
//!   CHOMP_ROOT=../.. ./target/release/montrace1 --mon Mulong --games 1000 --pilot search-shipped-v2

use chomp_engine::Engine;
use chomp_rt::{B256, U256};
use chomp_strategies::arena::{build_team_mon, Wrand};
use chomp_strategies::bots;
use chomp_strategies::evaluator::DEFAULT_WEIGHTS;
use chomp_strategies::game::{play_game_hooked, run_batch, BotName, GameSpec};
use chomp_strategies::roster::{self, addr_of, load_roster};
use chomp_strategies::sim::{Field, HypoMove, Sim};
use chomp_strategies::view::{active_mon_indices, ko_bitmap, mon_current_hp, team_size, Seat, VCPU, VOPP};
use std::collections::BTreeMap;
use std::path::PathBuf;

const OBS: Seat = Seat { cpu: 1 };

fn arg(args: &[String], flag: &str) -> Option<String> {
    args.iter().position(|a| a == flag).and_then(|i| args.get(i + 1)).cloned()
}

#[derive(Default, Clone)]
struct Act {
    n: u64,
    dealt: i64,
    taken: i64,
    kos: u64,
    died: u64,
}

#[derive(Default, Clone)]
struct GameRec {
    won: Option<bool>,
    acts: BTreeMap<String, Act>,
    tags: BTreeMap<String, Act>, // same outcome stats, keyed by active condition
    turns: u64,
    dealt: i64,
    taken: i64,
    kos: u64,
    lines: Vec<String>,
    // Storm ticks, isolated by replaying the turn with both sides resting: (opponent, me, them).
    storm: Vec<(String, i64, i64, bool, bool)>, // (opp, me, them, clean, kings_leisure)
}

fn team_hp(sim: &mut Sim, bk: B256, vp: u8) -> i64 {
    (0..team_size(sim, OBS, vp)).map(|i| mon_current_hp(sim, OBS, bk, vp, i).max(0)).sum()
}

fn has_effect(sim: &mut Sim, bk: B256, side: u64, mon: u64, name: &str) -> bool {
    let a = addr_of(name);
    Engine::getEffects(&mut sim.world, bk, U256::from(side), U256::from(mon)).0.iter().any(|e| e.effect == a)
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let games: usize = arg(&args, "--games").map(|v| v.parse().unwrap()).unwrap_or(1000);
    let narrate: usize = arg(&args, "--narrate").map(|v| v.parse().unwrap()).unwrap_or(0);
    // Narrate only games in which this action was used (e.g. "Summon Storm").
    let narrate_if = arg(&args, "--narrate-if");
    let threads: usize = arg(&args, "--threads").map(|v| v.parse().unwrap()).unwrap_or(2);
    let mon_name = arg(&args, "--mon").expect("--mon");
    let pilot_arg = arg(&args, "--pilot").unwrap_or_else(|| "search-shipped-v2".into());
    let pilot: BotName = bots::NAMES.iter().copied().find(|n| *n == pilot_arg).expect("--pilot");
    let chomp_root = std::env::var("CHOMP_ROOT").map(PathBuf::from).unwrap_or_else(|_| {
        PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("..").join("..").join("..")
    });
    let roster = load_roster(&chomp_root);
    let book = roster::address_book();
    let target = roster.mons.iter().find(|m| m.name == mon_name).expect("mon");
    let tid = target.id;

    // Drafts: the mon at a random position on alternating seats (kitlab's scheme).
    let mut rng = Wrand::new(0xbeefcafe);
    let others: Vec<u32> = roster.mons.iter().map(|m| m.id).filter(|&i| i != tid).collect();
    let mut specs = Vec::with_capacity(games);
    for g in 0..games {
        let mut pool = others.clone();
        let mut mine: Vec<u32> = (0..3).map(|_| pool.remove((rng.next() * pool.len() as f64) as usize)).collect();
        mine.insert(((rng.next() * 4.0) as usize).min(3), tid);
        let mut pool = others.clone();
        let theirs: Vec<u32> = (0..4).map(|_| pool.remove((rng.next() * pool.len() as f64) as usize)).collect();
        let (p0_ids, p1_ids) = if g % 2 == 0 { (mine, theirs) } else { (theirs, mine) };
        let team = |ids: &[u32]| ids.iter().map(|&i| build_team_mon(roster.mon_by_id(i).unwrap())).collect::<Vec<_>>();
        specs.push(GameSpec {
            seed: 10_000 + g as u32,
            max_turns: 300,
            mons_per_team: 4,
            p0_team: team(&p0_ids),
            p1_team: team(&p1_ids),
            p0_ids,
            p1_ids,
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
        });
    }

    let recs = run_batch(&specs, threads, |spec| {
        let side = if spec.p0_ids.contains(&tid) { 0usize } else { 1usize };
        let ids = if side == 0 { &spec.p0_ids } else { &spec.p1_ids };
        let opp_ids = if side == 0 { &spec.p1_ids } else { &spec.p0_ids };
        let pos = ids.iter().position(|&i| i == tid).unwrap();
        let (vp, ovp) = if side == 0 { (VOPP, VCPU) } else { (VCPU, VOPP) };
        let mut rec = GameRec::default();
        let out = play_game_hooked(spec, &book, false, |sim, t, moves, salts| {
            let bk = sim.battle_key;
            let (a0, a1) = active_mon_indices(sim, OBS, bk);
            let (me, them) = if side == 0 { (a0, a1) } else { (a1, a0) };
            if me != pos {
                return;
            }
            let Some(mv) = moves[side] else { return };
            rec.turns += 1;
            let label = match mv.move_index {
                0..=3 => roster.move_name(tid, mv.move_index),
                125 => "(switch)".into(),
                _ => "(rest)".into(),
            };
            let mut tags = Vec::new();
            for (name, side_ix, mon_ix) in [
                ("KingsLeisure", side as u64, pos as u64),
                ("GrandRespite", side as u64, pos as u64),
                ("Storm", 2u64, 0u64),
            ] {
                if has_effect(sim, bk, side_ix, mon_ix, name) {
                    tags.push(name);
                }
            }
            let (opp_hp0, my_hp0) = (team_hp(sim, bk, ovp), mon_current_hp(sim, OBS, bk, vp, pos).max(0));
            let (opp_ko0, my_ko0) = (ko_bitmap(sim, OBS, bk, ovp), ko_bitmap(sim, OBS, bk, vp));
            let h = |s: usize| moves[s].map(|m| HypoMove { move_index: m.move_index, salt: salts[s], extra_data: m.extra_data });
            let f = sim.apply_hypothetical(h(0), h(1));
            let dealt = opp_hp0 - team_hp(sim, f, ovp);
            let taken = my_hp0 - mon_current_hp(sim, OBS, f, vp, pos).max(0);
            let kos = (ko_bitmap(sim, OBS, f, ovp) & !opp_ko0).count_ones() as u64;
            let died = (ko_bitmap(sim, OBS, f, vp) & !my_ko0 & (1 << pos)) != 0;
            sim.dispose_fork(f);
            let mut storm_note = String::new();
            if tags.contains(&"Storm") {
                // Round-end damage with no moves: the Storm tick on each side (plus any status ticks).
                let rest = |s: usize| Some(HypoMove { move_index: 126, salt: salts[s], extra_data: 0 });
                let opp_act0 = mon_current_hp(sim, OBS, bk, ovp, them).max(0);
                let g = sim.apply_hypothetical(rest(0), rest(1));
                let me_tick = my_hp0 - mon_current_hp(sim, OBS, g, vp, pos).max(0);
                let opp_tick = opp_act0 - mon_current_hp(sim, OBS, g, ovp, them).max(0);
                sim.dispose_fork(g);
                // Clean = Mulong alive and no Grand Respite armed (resting would fire it at the opponent).
                let clean = my_hp0 > 0 && !tags.contains(&"GrandRespite");
                rec.storm.push((roster.mon_name(opp_ids[them]).to_string(), me_tick, opp_tick, clean, tags.contains(&"KingsLeisure")));
                storm_note = format!(" | storm tick: me {me_tick} them {opp_tick}");
            }
            let bump = |a: &mut Act| {
                a.n += 1;
                a.dealt += dealt;
                a.taken += taken;
                a.kos += kos;
                a.died += died as u64;
            };
            bump(rec.acts.entry(label.clone()).or_default());
            let tag = if tags.is_empty() { "(none)".to_string() } else { tags.join("+") };
            bump(rec.tags.entry(tag.clone()).or_default());
            rec.dealt += dealt;
            rec.taken += taken;
            rec.kos += kos;
            if narrate > 0 {
                let opp_name = roster.mon_name(opp_ids[them]);
                rec.lines.push(format!(
                    "  t{t:<3} {:<16} vs {:<10} [{tag}] dealt {dealt:>4} taken {taken:>4} hp {my_hp0:>4}{}{}{storm_note}",
                    label,
                    opp_name,
                    if kos > 0 { " KO!" } else { "" },
                    if died { " (KO'd)" } else { "" }
                ));
            }
        });
        rec.won = out.winner_seat.map(|w| w as usize == side);
        rec
    });

    let all: Vec<GameRec> = recs.into_iter().filter_map(|r| r.ok()).collect();
    let wins = all.iter().filter(|r| r.won == Some(true)).count();
    println!("# {} pilot={} games={} win={:.1}%", mon_name, pilot, all.len(), 100.0 * wins as f64 / all.len() as f64);
    for (label, filt) in [("ALL", None), ("WON", Some(true)), ("LOST", Some(false))] {
        let sel: Vec<&GameRec> = all.iter().filter(|r| filt.map_or(true, |f| r.won == Some(f))).collect();
        let n = sel.len().max(1) as f64;
        println!(
            "\n== {label} ({} games): per game {:.1} active turns, {:.0} dealt, {:.0} taken, {:.2} KOs",
            sel.len(),
            sel.iter().map(|r| r.turns).sum::<u64>() as f64 / n,
            sel.iter().map(|r| r.dealt).sum::<i64>() as f64 / n,
            sel.iter().map(|r| r.taken).sum::<i64>() as f64 / n,
            sel.iter().map(|r| r.kos).sum::<u64>() as f64 / n
        );
        for (title, pick) in [("action", 0), ("condition", 1)] {
            let mut agg: BTreeMap<String, Act> = BTreeMap::new();
            for r in &sel {
                for (k, a) in if pick == 0 { &r.acts } else { &r.tags } {
                    let e = agg.entry(k.clone()).or_default();
                    e.n += a.n;
                    e.dealt += a.dealt;
                    e.taken += a.taken;
                    e.kos += a.kos;
                    e.died += a.died;
                }
            }
            let tot: u64 = agg.values().map(|a| a.n).sum();
            let tot_dealt: i64 = agg.values().map(|a| a.dealt).sum();
            println!("  {:<28} {:>6} {:>7} {:>10} {:>10} {:>8} {:>8}", title, "share", "dealt%", "dealt/turn", "taken/turn", "KO/100", "died/100");
            for (k, a) in &agg {
                let nn = a.n.max(1) as f64;
                println!(
                    "  {:<28} {:>5.1}% {:>6.1}% {:>10.1} {:>10.1} {:>8.1} {:>8.1}",
                    k,
                    100.0 * a.n as f64 / tot.max(1) as f64,
                    100.0 * a.dealt as f64 / tot_dealt.max(1) as f64,
                    a.dealt as f64 / nn,
                    a.taken as f64 / nn,
                    100.0 * a.kos as f64 / nn,
                    100.0 * a.died as f64 / nn
                );
            }
        }
    }
    // Storm summary: who the storm actually hurts. Only clean ticks (see above), split by King's Leisure.
    for kl in [false, true] {
        let mut by: BTreeMap<String, (u64, i64, i64)> = BTreeMap::new();
        let mut dirty = 0;
        for r in &all {
            for (o, m, t, clean, k) in &r.storm {
                if *k != kl {
                    continue;
                }
                if !clean {
                    dirty += 1;
                    continue;
                }
                let e = by.entry(o.clone()).or_default();
                e.0 += 1;
                e.1 += m;
                e.2 += t;
            }
        }
        let (n, m, t) = by.values().fold((0, 0, 0), |a, v| (a.0 + v.0, a.1 + v.1, a.2 + v.2));
        println!(
            "\n== storm ticks, King's Leisure {}: {n} clean ticks ({dirty} excluded), Mulong {:.1}/tick, opponent {:.1}/tick",
            if kl { "ON" } else { "off" },
            m as f64 / n.max(1) as f64,
            t as f64 / n.max(1) as f64
        );
        for (o, (n, m, t)) in &by {
            println!("  vs {:<10} {:>5} ticks  Mulong {:>6.1}  opponent {:>6.1}", o, n, *m as f64 / *n as f64, *t as f64 / *n as f64);
        }
    }
    let cast = |r: &GameRec, a: &str| r.acts.get(a).map_or(false, |x| x.n > 0);
    if let Some(a) = &narrate_if {
        let (with, wwin) = all.iter().filter(|r| cast(r, a)).fold((0, 0), |c, r| (c.0 + 1, c.1 + (r.won == Some(true)) as u32));
        println!("\n== games where {a} was used: {with}, won {wwin} ({:.1}%)", 100.0 * wwin as f64 / with.max(1) as f64);
    }
    let picked: Vec<&GameRec> = all.iter().filter(|r| narrate_if.as_ref().map_or(true, |a| cast(r, a))).take(narrate).collect();
    for (i, r) in picked.into_iter().enumerate() {
        println!("\n-- game {i} ({}) --", match r.won { Some(true) => "won", Some(false) => "lost", None => "draw" });
        for l in &r.lines {
            println!("{l}");
        }
    }
}
