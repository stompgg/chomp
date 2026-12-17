//! Mon profile — one mon's diagnosis, the pass before designing a move for it.
//!
//! Singles (default): forces `--mon` onto one side of every draft (alternating seats, random team
//! position) under `--pilot` self-play and, at every turn it is active, replays the real turn on a
//! fork to measure the outcome. Reports, per game outcome where useful:
//!   * matchups: win rate when each opposing mon is drafted, and per-turn trade while facing it
//!   * killers: which opposing mon + move KO'd it
//!   * action mix conditioned on its HP band, stamina, and whether it outspeeds the opposing active
//!   * turn order, when a Time Flip reversed any turn: action mix on normal vs reversed turns
//!   * Preordain: each cast is labelled with its call and whether the call was right
//!   * `--level-effect NAME`: action mix by that effect's stored level (e.g. Baselight), plus
//!     damage taken while already at `--level-cap` (gains that were wasted) and level at death.
//!     `--level-mask M` masks the stored word first (e.g. 255 for BurnStatus, whose low byte is
//!     the degree).
//!
//!   CHOMP_ROOT=../.. ./target/release/monprofile --mon Iblivion --level-effect Baselight --level-cap 3
//!
//! `--peek` plays the shipped information mode instead of blind self-play: seat 1 sees the reveal in
//! every game, so the mon (alternating seats) plays half its games with the reveal and half without.
//!
//! `--mode doubles` instead runs the doubles diagnostic over the doubles arena field (default 400
//! games): move usage, survival, whether its setup lands, and KOs per 100 active turns for its
//! teammates and opponents against a no-target control. Takes `--rotate` and `--search-depth`.
//!
//!   CHOMP_ROOT=../.. ./target/release/monprofile --mon Mulong --mode doubles --games 800

use chomp_strategies::arena::{build_doubles_specs, mon_draft_spec, mon_drafts};
use chomp_strategies::bots;
use chomp_strategies::cli::{arg, arg_u, chomp_root};
use chomp_strategies::doubles::play_doubles_game_instrumented;
use chomp_strategies::game::{play_game_hooked, run_batch, BotName};
use chomp_strategies::roster::{self, load_roster, Roster};
use chomp_strategies::sim::HypoMove;
use chomp_strategies::study::mean_se;
use chomp_strategies::view::{
    active_mon_indices, effect_level, is_preordain, ko_bitmap, mon_current_hp, mon_current_speed, mon_current_stamina,
    mon_max_hp, move_slot, preordain_class, time_flip_active, Seat, VCPU, VOPP,
};
use std::collections::BTreeMap;

const OBS: Seat = Seat { cpu: 1 };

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
    peeked: bool,
    opp_ids: Vec<u32>,
    facing: BTreeMap<String, Act>, // opposing active -> outcome while facing it
    killers: BTreeMap<String, u64>,
    cond: BTreeMap<&'static str, Table>,
    capped_hits: u64, // turns it took damage while already at the level cap
    hits: u64,        // turns it took damage
    death_level: Option<u64>,
}

/// The level-effect options: effect name, mask on its stored word, and cap.
struct Level {
    effect: Option<String>,
    mask: u64,
    cap: u64,
}

fn print_act_header(title: &str) {
    println!("  {:<24} {:<20} {:>6} {:>10} {:>10} {:>7} {:>8}", title, "action", "share", "dealt/turn", "taken/turn", "KO/100", "died/100");
}

#[allow(clippy::too_many_arguments)]
#[allow(clippy::too_many_arguments)]
fn singles_profile(
    roster: &Roster, mon_name: &str, pilot: BotName, level: &Level, games: usize, seed: u32, seed_base: u32, threads: usize,
    peek: bool,
) {
    let book = roster::address_book();
    let tid = roster.mons.iter().find(|m| m.name == mon_name).expect("unknown --mon").id;
    let specs: Vec<_> = mon_drafts(roster, tid, games, seed, seed_base)
        .iter()
        .map(|d| {
            let mut spec = mon_draft_spec(roster, d, pilot, None);
            spec.peek_seat = peek.then_some(1);
            spec
        })
        .collect();

    let recs = run_batch(&specs, threads, |spec| {
        let side = if spec.p0_ids.contains(&tid) { 0usize } else { 1usize };
        let ids = if side == 0 { &spec.p0_ids } else { &spec.p1_ids };
        let opp_ids = if side == 0 { spec.p1_ids.clone() } else { spec.p0_ids.clone() };
        let pos = ids.iter().position(|&i| i == tid).unwrap();
        let (vp, ovp) = if side == 0 { (VOPP, VCPU) } else { (VCPU, VOPP) };
        let peeked = spec.peek_seat == Some(side as u8);
        let mut rec = GameRec { opp_ids: opp_ids.clone(), peeked, ..Default::default() };
        let out = play_game_hooked(spec, &book, false, |sim, _t, moves, salts| {
            let bk = sim.battle_key;
            let (a0, a1) = active_mon_indices(sim, OBS, bk);
            let (me, them) = if side == 0 { (a0, a1) } else { (a1, a0) };
            if me != pos {
                return;
            }
            let Some(mv) = moves[side] else { return };
            let mut label = match mv.move_index {
                0..=3 => roster.move_name(tid, mv.move_index),
                125 => "(switch)".into(),
                _ => "(rest)".into(),
            };
            let seat = Seat { cpu: side as u8 };
            if mv.move_index < 4 && move_slot(sim, seat, bk, VCPU, pos, mv.move_index as usize).is_some_and(is_preordain) {
                let right = moves[1 - side].is_some_and(|o| preordain_class(o) == mv.extra_data);
                let call = ["Move", "Swap", "Rest"].get(mv.extra_data as usize).unwrap_or(&"?");
                label = format!("{label} {call} {}", if right { "right" } else { "wrong" });
            }
            let reversed = time_flip_active(sim, bk);
            let opp_id = opp_ids[them];
            let opp_name = roster.mon_name(opp_id);
            let my_hp0 = mon_current_hp(sim, OBS, bk, vp, pos).max(0);
            let max_hp = mon_max_hp(sim, OBS, bk, vp, pos).max(1);
            let stam = mon_current_stamina(sim, OBS, bk, vp, pos);
            let faster = mon_current_speed(sim, OBS, bk, vp, pos) > mon_current_speed(sim, OBS, bk, ovp, them);
            let lvl = level.effect.as_deref().and_then(|n| effect_level(sim, bk, side as u64, pos, n)).map(|v| v & level.mask);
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
                let killer = match moves[1 - side].map(|m| m.move_index) {
                    Some(i @ 0..=3) => roster.move_name(opp_id, i),
                    Some(125) => "(switch)".into(),
                    Some(_) => "(rest)".into(),
                    None => "(none)".into(),
                };
                *rec.killers.entry(format!("{opp_name} / {killer}")).or_default() += 1;
                rec.death_level = lvl;
            }
            if taken > 0 {
                rec.hits += 1;
                if lvl.is_some_and(|l| l >= level.cap) {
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
            put("order", if reversed { "reversed" } else { "normal" }.into());
            if let Some(l) = lvl {
                put("level", format!("level {l}"));
            }
        });
        rec.won = out.winner_seat.map(|w| w as usize == side);
        rec
    });

    let all: Vec<GameRec> = recs.into_iter().filter_map(|r| r.ok()).collect();
    let win = |rs: &[&GameRec]| 100.0 * rs.iter().filter(|r| r.won == Some(true)).count() as f64 / rs.len().max(1) as f64;
    // Draws score half.
    let score = |rs: &[&GameRec]| {
        let d: Vec<f64> = rs.iter().map(|r| r.won.map_or(0.5, |w| w as u8 as f64)).collect();
        let (m, se) = mean_se(&d);
        format!("{:.1}% ± {:.1}", 100.0 * m, 196.0 * se)
    };
    let every: Vec<&GameRec> = all.iter().collect();
    println!("# {} pilot={} games={} score={} (draws half)", mon_name, pilot, all.len(), score(&every));
    if peek {
        for (label, p) in [("with the reveal", true), ("without", false)] {
            let sel: Vec<&GameRec> = all.iter().filter(|r| r.peeked == p).collect();
            println!("  {label}: {} games, score {}", sel.len(), score(&sel));
        }
    }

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

    if level.effect.is_some() {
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
    let any_reversed = all.iter().any(|r| r.cond.get("order").is_some_and(|t| t.keys().any(|(c, _)| c == "reversed")));
    for key in ["level", "hp", "stamina", "speed", "order"] {
        if (key == "level" && level.effect.is_none()) || (key == "order" && !any_reversed) {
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

/// One mon's doubles diagnostic — what does it actually DO in its doubles games?
fn doubles_profile(roster: &Roster, target: &str, games: usize, seed: u32, seed_base: u32, rotate: bool, search_depth: u32) {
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
    let mon_name = arg(&args, "--mon").expect("--mon NAME");
    let mode = arg(&args, "--mode").unwrap_or_else(|| "singles".to_string());
    let doubles = match mode.as_str() {
        "singles" => false,
        "doubles" => true,
        m => panic!("--mode: singles | doubles (got {m})"),
    };
    let games = arg_u(&args, "--games", if doubles { 400 } else { 1000 }) as usize;
    let seed = arg_u(&args, "--seed", 0xbeefcafe) as u32;
    let seed_base = arg_u(&args, "--seed-base", 10_000) as u32;
    let default_threads = std::thread::available_parallelism().map(|n| n.get()).unwrap_or(4);
    let threads = arg_u(&args, "--threads", default_threads as u64) as usize;
    let roster = load_roster(&chomp_root());

    if doubles {
        let search_depth = arg_u(&args, "--search-depth", 0) as u32;
        let rotate = args.iter().any(|a| a == "--rotate");
        doubles_profile(&roster, &mon_name, games, seed, seed_base, rotate, search_depth);
        return;
    }
    let pilot_arg = arg(&args, "--pilot").unwrap_or_else(|| bots::SEARCH_SHIPPED.to_string());
    let pilot: BotName = bots::NAMES.iter().copied().find(|n| *n == pilot_arg).expect("--pilot: a registered singles bot");
    let level = Level {
        effect: arg(&args, "--level-effect"),
        mask: arg_u(&args, "--level-mask", u64::MAX),
        cap: arg_u(&args, "--level-cap", u64::MAX),
    };
    let peek = args.iter().any(|a| a == "--peek");
    singles_profile(&roster, &mon_name, pilot, &level, games, seed, seed_base, threads, peek);
}
