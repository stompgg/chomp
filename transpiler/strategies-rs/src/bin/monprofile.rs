//! Mon profile — the diagnosis pass before designing a move for a mon.
//!
//! Forces `--mon` onto one side of every draft (kitlab's scheme) and, at every turn it is active,
//! replays the real turn on a fork to measure the outcome. Reports, per game outcome where useful:
//!   * matchups: win rate when each opposing mon is drafted, and per-turn trade while facing it
//!   * killers: which opposing mon + move KO'd it
//!   * action mix conditioned on its HP band, stamina, and whether it outspeeds the opposing active
//!   * `--level-effect NAME`: action mix by that effect's stored level (e.g. Baselight), plus
//!     damage taken while already at `--level-cap` (gains that were wasted) and level at death.
//!
//!   CHOMP_ROOT=../.. ./target/release/monprofile --mon Iblivion --level-effect Baselight --level-cap 3

use chomp_engine::Engine;
use chomp_rt::{B256, U256};
use chomp_strategies::arena::{build_team_mon, Wrand};
use chomp_strategies::bots;
use chomp_strategies::evaluator::DEFAULT_WEIGHTS;
use chomp_strategies::game::{play_game_hooked, run_batch, BotName, GameSpec};
use chomp_strategies::roster::{self, addr_of, load_roster};
use chomp_strategies::sim::{Field, HypoMove, Sim};
use chomp_strategies::view::{
    active_mon_indices, ko_bitmap, mon_current_hp, mon_current_speed, mon_current_stamina, mon_max_hp, Seat, VCPU, VOPP,
};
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

impl Act {
    fn add(&mut self, o: &Act) {
        self.n += o.n;
        self.dealt += o.dealt;
        self.taken += o.taken;
        self.kos += o.kos;
        self.died += o.died;
    }
}

type Table = BTreeMap<(String, String), Act>; // (condition, action) -> outcome

#[derive(Default, Clone)]
struct GameRec {
    won: Option<bool>,
    opp_ids: Vec<u32>,
    facing: BTreeMap<String, Act>, // opposing active -> outcome while facing it
    killers: BTreeMap<String, u64>,
    cond: BTreeMap<&'static str, Table>,
    capped_hits: u64,  // turns it took damage while already at the level cap
    hits: u64,         // turns it took damage
    death_level: Option<u64>,
}

fn effect_level(sim: &mut Sim, bk: B256, side: u64, mon: u64, name: &str) -> Option<u64> {
    let a = addr_of(name);
    Engine::getEffects(&mut sim.world, bk, U256::from(side), U256::from(mon))
        .0
        .iter()
        .find(|e| e.effect == a)
        .map(|e| U256::from_be_bytes(e.data.0).to::<u64>())
}

fn print_act_header(title: &str) {
    println!("  {:<24} {:<20} {:>6} {:>10} {:>10} {:>7} {:>8}", title, "action", "share", "dealt/turn", "taken/turn", "KO/100", "died/100");
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let games: usize = arg(&args, "--games").map(|v| v.parse().unwrap()).unwrap_or(1000);
    let threads: usize = arg(&args, "--threads").map(|v| v.parse().unwrap()).unwrap_or(2);
    let mon_name = arg(&args, "--mon").expect("--mon");
    let level_effect = arg(&args, "--level-effect");
    // Mask applied to the effect's stored word (e.g. 255 for BurnStatus, whose low byte is the degree).
    let level_mask: u64 = arg(&args, "--level-mask").map(|v| v.parse().unwrap()).unwrap_or(u64::MAX);
    let level_cap: u64 = arg(&args, "--level-cap").map(|v| v.parse().unwrap()).unwrap_or(u64::MAX);
    let pilot_arg = arg(&args, "--pilot").unwrap_or_else(|| "search-shipped-v2".into());
    let pilot: BotName = bots::NAMES.iter().copied().find(|n| *n == pilot_arg).expect("--pilot");
    let chomp_root = std::env::var("CHOMP_ROOT").map(PathBuf::from).unwrap_or_else(|_| {
        PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("..").join("..").join("..")
    });
    let roster = load_roster(&chomp_root);
    let book = roster::address_book();
    let tid = roster.mons.iter().find(|m| m.name == mon_name).expect("mon").id;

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
        let opp_ids = if side == 0 { spec.p1_ids.clone() } else { spec.p0_ids.clone() };
        let pos = ids.iter().position(|&i| i == tid).unwrap();
        let (vp, ovp) = if side == 0 { (VOPP, VCPU) } else { (VCPU, VOPP) };
        let mut rec = GameRec { opp_ids: opp_ids.clone(), ..Default::default() };
        let out = play_game_hooked(spec, &book, false, |sim, _t, moves, salts| {
            let bk = sim.battle_key;
            let (a0, a1) = active_mon_indices(sim, OBS, bk);
            let (me, them) = if side == 0 { (a0, a1) } else { (a1, a0) };
            if me != pos {
                return;
            }
            let Some(mv) = moves[side] else { return };
            let label = match mv.move_index {
                0..=3 => roster.move_name(tid, mv.move_index),
                125 => "(switch)".into(),
                _ => "(rest)".into(),
            };
            let opp_id = opp_ids[them];
            let opp_name = roster.mon_name(opp_id);
            let my_hp0 = mon_current_hp(sim, OBS, bk, vp, pos).max(0);
            let max_hp = mon_max_hp(sim, OBS, bk, vp, pos).max(1);
            let stam = mon_current_stamina(sim, OBS, bk, vp, pos);
            let faster = mon_current_speed(sim, OBS, bk, vp, pos) > mon_current_speed(sim, OBS, bk, ovp, them);
            let level = level_effect.as_deref().and_then(|n| effect_level(sim, bk, side as u64, pos as u64, n)).map(|v| v & level_mask);
            let opp_hp0 = mon_current_hp(sim, OBS, bk, ovp, them).max(0);
            let opp_ko0 = ko_bitmap(sim, OBS, bk, ovp);
            let my_ko0 = ko_bitmap(sim, OBS, bk, vp);
            let h = |s: usize| moves[s].map(|m| HypoMove { move_index: m.move_index, salt: salts[s], extra_data: m.extra_data });
            let f = sim.apply_hypothetical(h(0), h(1));
            // Damage to the mon it was facing (a switch-in absorbs the hit as a different mon; that
            // is attributed to whichever opposing mon was active at decision time).
            let dealt = opp_hp0 - mon_current_hp(sim, OBS, f, ovp, them).max(0);
            let taken = my_hp0 - mon_current_hp(sim, OBS, f, vp, pos).max(0);
            let kos = (ko_bitmap(sim, OBS, f, ovp) & !opp_ko0).count_ones() as u64;
            let died = (ko_bitmap(sim, OBS, f, vp) & !my_ko0 & (1 << pos)) != 0;
            sim.dispose_fork(f);
            let a = Act { n: 1, dealt, taken, kos, died: died as u64 };
            rec.facing.entry(opp_name.clone()).or_default().add(&a);
            if died {
                let opp_side = 1 - side;
                let killer = match moves[opp_side].map(|m| m.move_index) {
                    Some(i @ 0..=3) => roster.move_name(opp_id, i),
                    Some(125) => "(switch)".into(),
                    Some(_) => "(rest)".into(),
                    None => "(none)".into(),
                };
                *rec.killers.entry(format!("{opp_name} / {killer}")).or_default() += 1;
                rec.death_level = level;
            }
            if taken > 0 {
                rec.hits += 1;
                if level.map_or(false, |l| l >= level_cap) {
                    rec.capped_hits += 1;
                }
            }
            let hp_band = match 100 * my_hp0 / max_hp {
                67.. => "hp 67-100%",
                34..=66 => "hp 34-66%",
                _ => "hp 0-33%",
            };
            let stam_band = format!("stamina {}", stam.clamp(0, 5));
            let speed_band = if faster { "outspeeds" } else { "outsped/tie" };
            let mut put = |k: &'static str, c: String| {
                rec.cond.entry(k).or_default().entry((c, label.clone())).or_default().add(&a);
            };
            put("hp", hp_band.into());
            put("stamina", stam_band);
            put("speed", speed_band.into());
            if let Some(l) = level {
                put("level", format!("level {l}"));
            }
        });
        rec.won = out.winner_seat.map(|w| w as usize == side);
        rec
    });

    let all: Vec<GameRec> = recs.into_iter().filter_map(|r| r.ok()).collect();
    let n = all.len().max(1) as f64;
    let wins = all.iter().filter(|r| r.won == Some(true)).count();
    let win = |rs: &[&GameRec]| 100.0 * rs.iter().filter(|r| r.won == Some(true)).count() as f64 / rs.len().max(1) as f64;
    println!("# {} pilot={} games={} win={:.1}%", mon_name, pilot, all.len(), 100.0 * wins as f64 / n);

    // Matchups: draft-level win rate when each opposing mon is drafted, plus the on-field trade.
    println!("\n== matchups (draft win% when the opposing team has X; on-field trade while facing X)");
    println!("  {:<12} {:>6} {:>6} {:>8} {:>10} {:>10} {:>7} {:>8}", "opponent", "games", "win%", "turns/g", "dealt/turn", "taken/turn", "KO/100", "died/100");
    let mut opps: Vec<(f64, String)> = Vec::new();
    for m in roster.mons.iter().filter(|m| m.id != tid) {
        let sel: Vec<&GameRec> = all.iter().filter(|r| r.opp_ids.contains(&m.id)).collect();
        let mut f = Act::default();
        for r in &sel {
            if let Some(a) = r.facing.get(&m.name) {
                f.add(a);
            }
        }
        let nn = f.n.max(1) as f64;
        opps.push((
            win(&sel),
            format!(
                "  {:<12} {:>6} {:>5.1}% {:>8.2} {:>10.1} {:>10.1} {:>7.1} {:>8.1}",
                m.name,
                sel.len(),
                win(&sel),
                f.n as f64 / sel.len().max(1) as f64,
                f.dealt as f64 / nn,
                f.taken as f64 / nn,
                100.0 * f.kos as f64 / nn,
                100.0 * f.died as f64 / nn
            ),
        ));
    }
    opps.sort_by(|a, b| a.0.partial_cmp(&b.0).unwrap());
    for (_, l) in opps {
        println!("{l}");
    }

    // Killers.
    let mut killers: BTreeMap<String, u64> = BTreeMap::new();
    for r in &all {
        for (k, v) in &r.killers {
            *killers.entry(k.clone()).or_default() += v;
        }
    }
    let deaths: u64 = killers.values().sum();
    let mut kv: Vec<_> = killers.into_iter().collect();
    kv.sort_by(|a, b| b.1.cmp(&a.1));
    println!("\n== killers ({} deaths in {} games)", deaths, all.len());
    for (k, v) in kv.iter().take(15) {
        println!("  {:<36} {:>5} {:>5.1}%", k, v, 100.0 * *v as f64 / deaths.max(1) as f64);
    }

    if level_effect.is_some() {
        let hits: u64 = all.iter().map(|r| r.hits).sum();
        let capped: u64 = all.iter().map(|r| r.capped_hits).sum();
        println!(
            "\n== level: {:.1}% of damage-taking turns were already at the cap ({capped}/{hits})",
            100.0 * capped as f64 / hits.max(1) as f64
        );
        let mut dl: BTreeMap<u64, u64> = BTreeMap::new();
        for r in &all {
            if let Some(l) = r.death_level {
                *dl.entry(l).or_default() += 1;
            }
        }
        println!("  level held when KO'd: {}", dl.iter().map(|(l, c)| format!("{l}: {c}")).collect::<Vec<_>>().join(", "));
    }

    // Conditioned action mix, split by outcome.
    for key in ["level", "hp", "stamina", "speed"] {
        if key == "level" && level_effect.is_none() {
            continue;
        }
        for (label, filt) in [("ALL", None), ("LOST", Some(false))] {
            let mut agg: Table = BTreeMap::new();
            for r in all.iter().filter(|r| filt.map_or(true, |f| r.won == Some(f))) {
                if let Some(t) = r.cond.get(key) {
                    for (k, a) in t {
                        agg.entry(k.clone()).or_default().add(a);
                    }
                }
            }
            println!("\n== by {key} ({label})");
            print_act_header(key);
            let mut cond_tot: BTreeMap<String, u64> = BTreeMap::new();
            for ((c, _), a) in &agg {
                *cond_tot.entry(c.clone()).or_default() += a.n;
            }
            let grand: u64 = cond_tot.values().sum();
            let mut last = String::new();
            for ((c, act), a) in &agg {
                if *c != last {
                    println!("  {:<24} {:<20} {:>5.1}% of turns", c, "", 100.0 * cond_tot[c] as f64 / grand.max(1) as f64);
                    last = c.clone();
                }
                let nn = a.n.max(1) as f64;
                println!(
                    "  {:<24} {:<20} {:>5.1}% {:>10.1} {:>10.1} {:>7.1} {:>8.1}",
                    "",
                    act,
                    100.0 * a.n as f64 / cond_tot[c].max(1) as f64,
                    a.dealt as f64 / nn,
                    a.taken as f64 / nn,
                    100.0 * a.kos as f64 / nn,
                    100.0 * a.died as f64 / nn
                );
            }
        }
    }
}
