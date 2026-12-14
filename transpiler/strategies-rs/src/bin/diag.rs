//! Diagnostics for the singles Hell evaluator.
//!
//!   diag patterns --opps greedy,nopeek,hell-blind --games 300
//!       move-mix, draw and endgame patterns of Hell (peek) games
//!   diag fit --opps greedy,heuristic,nopeek,search-d1 --games 600
//!       logistic fit of game outcome on the evaluator lanes (all positions, both perspectives)
//!   diag regret --opps nopeek --games 60 --rollouts 24 --sample 3
//!       rollout oracle at sampled Hell decisions: where a better root action existed

use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::Mutex;

use chomp_engine::Enums::MoveClass;
use chomp_strategies::arena::build_specs_full;
use chomp_strategies::bot::BotConfig;
use chomp_strategies::bots;
use chomp_strategies::evaluator::{features_ext, Weights, DEFAULT_WEIGHTS, N_FEATURES};
use chomp_strategies::game::{play_game_hooked, rollout_from, GameSpec};
use chomp_strategies::roster::{self, load_roster, Roster};
use chomp_strategies::sim::Sim;
use chomp_strategies::study::{seat_pilot, HellCfg, Pilot};
use chomp_strategies::view::{
    active_mon_indices, calculate_valid_moves, capture_view, decode_meta, mon_current_stamina, move_slot, Mv, Seat,
    NO_OP_INDEX, SWITCH_MOVE_INDEX, VCPU,
};
use chomp_strategies::jsrng::JsRng;
use chomp_strategies::sim::Field;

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

const LANES: [&str; N_FEATURES] = [
    "hp", "ko", "matchup", "stamina", "statdelta", "skip", "status", "starved", "benchstam", "speed", "threat",
    "activehp", "race", "hpend", "koratio", "stamconc", "statsat", "stamsat",
];

/// Move category for the acting side's active mon.
fn category(sim: &mut Sim, seat: Seat, m: Mv, roster: &Roster, ids: &[u32]) -> (String, String) {
    if m.move_index == SWITCH_MOVE_INDEX {
        return ("switch".into(), "switch".into());
    }
    if m.move_index == NO_OP_INDEX {
        return ("rest".into(), "rest".into());
    }
    let bk = sim.battle_key;
    let (_, active) = active_mon_indices(sim, seat, bk);
    let name = roster.move_name(ids[active], m.move_index);
    let Some(slot) = move_slot(sim, seat, bk, VCPU, active, m.move_index as usize) else {
        return ("?".into(), name);
    };
    let vp = if seat.cpu == 0 { 0 } else { 1 };
    let meta = decode_meta(sim, bk, vp, active, slot);
    let cat = match meta.moveClass {
        MoveClass::Physical | MoveClass::Special => {
            if meta.basePower > 0 {
                "attack"
            } else {
                "custom0"
            }
        }
        _ => "status",
    };
    (cat.into(), name)
}

fn build(roster: &Roster, hell: &HellCfg, opps: &[Pilot], games: usize, seed: u32, seed_base: u32) -> Vec<(GameSpec, u8, usize)> {
    let pairs = [(bots::SEARCH, bots::SEARCH)];
    let (templates, _) = build_specs_full(roster, games, seed, seed_base, &pairs, false, Field::None);
    let mut out = Vec::new();
    for (i, t) in templates.iter().enumerate() {
        let oi = i % opps.len();
        let seat = ((i / opps.len()) % 2) as u8;
        let mut s = t.clone();
        seat_pilot(&mut s, seat, &Pilot::Hell(*hell));
        seat_pilot(&mut s, 1 - seat, &opps[oi]);
        s.peek_seat = if hell.peek { Some(seat) } else { None };
        out.push((s, seat, oi));
    }
    out
}

fn par<T: Send, R: Send>(items: Vec<T>, threads: usize, f: impl Fn(T) -> R + Sync) -> Vec<R> {
    let n = items.len();
    let q: Mutex<Vec<(usize, T)>> = Mutex::new(items.into_iter().enumerate().rev().collect());
    let res: Mutex<Vec<Option<R>>> = Mutex::new((0..n).map(|_| None).collect());
    std::thread::scope(|sc| {
        for _ in 0..threads {
            sc.spawn(|| loop {
                let Some((i, it)) = q.lock().unwrap().pop() else { break };
                let r = f(it);
                res.lock().unwrap()[i] = Some(r);
            });
        }
    });
    res.into_inner().unwrap().into_iter().map(|r| r.unwrap()).collect()
}

// ── patterns ────────────────────────────────────────────────────────────────

#[derive(Default, Clone)]
struct Pat {
    games: u32,
    wins: f64,
    draws: u32,
    turns: u64,
    hell_mix: HashMap<String, u32>,
    opp_mix: HashMap<String, u32>,
    hell_moves: HashMap<String, (u32, f64)>, // name -> (uses, wins in games using)
    rest_full: u32,
    rest_total: u32,
    draw_tail_rest: (u32, u32), // in draws' last 50 turns: hell rests, opp rests
    draw_tail_turns: u32,
    loss_with_more_live: u32,
    losses: u32,
    draw_ahead: u32,
    draw_behind: u32,
    loss_led: u32,
}

fn patterns(roster: &Roster, specs: Vec<(GameSpec, u8, usize)>, threads: usize, nopp: usize, labels: &[String]) {
    let book = roster::address_book();
    let res = par(specs, threads, |(spec, hseat, oi)| {
        let mut p = Pat::default();
        let hs = Seat { cpu: hseat };
        let os = Seat { cpu: 1 - hseat };
        let hids = if hseat == 0 { spec.p0_ids.clone() } else { spec.p1_ids.clone() };
        let oids = if hseat == 0 { spec.p1_ids.clone() } else { spec.p0_ids.clone() };
        let mut per_turn: Vec<(bool, bool)> = Vec::new();
        let mut used: Vec<String> = Vec::new();
        let mut live_at_end = (0i64, 0i64);
        let mut hp_at_end = 0.0f64;
        let mut max_lead = i64::MIN;
        let out = play_game_hooked(&spec, &book, false, |sim, _t, mv, _salts| {
            let hm = mv[hseat as usize];
            let om = mv[1 - hseat as usize];
            let mut hr = false;
            let mut or = false;
            if let Some(m) = hm {
                let (c, n) = category(sim, hs, m, roster, &hids);
                *p.hell_mix.entry(c.clone()).or_default() += 1;
                if c != "rest" && c != "switch" && !used.contains(&n) {
                    used.push(n);
                }
                if c == "rest" {
                    hr = true;
                    p.rest_total += 1;
                    let bk = sim.battle_key;
                    let (_, a) = active_mon_indices(sim, hs, bk);
                    if mon_current_stamina(sim, hs, bk, VCPU, a) >= 5 {
                        p.rest_full += 1;
                    }
                }
            }
            if let Some(m) = om {
                let (c, _) = category(sim, os, m, roster, &oids);
                or = c == "rest";
                *p.opp_mix.entry(c).or_default() += 1;
            }
            per_turn.push((hr, or));
            let v = capture_view(sim, hs, sim.battle_key);
            live_at_end = (
                v.p1.iter().filter(|m| !m.ko).count() as i64,
                v.p0.iter().filter(|m| !m.ko).count() as i64,
            );
            max_lead = max_lead.max(live_at_end.0 - live_at_end.1);
            let pct = |ms: &[chomp_strategies::view::MonSnap]| ms.iter().map(|m| m.hp.max(0) as f64 / m.max_hp.max(1) as f64).sum::<f64>();
            hp_at_end = pct(&v.p1) - pct(&v.p0);
        });
        p.games = 1;
        p.turns = out.turns as u64;
        let w = match out.winner_seat {
            Some(s) if s == hseat => 1.0,
            Some(_) => 0.0,
            None => 0.5,
        };
        p.wins = w;
        if out.winner_seat.is_none() {
            p.draws = 1;
            let ahead = live_at_end.0 > live_at_end.1 || (live_at_end.0 == live_at_end.1 && hp_at_end > 0.0);
            p.draw_ahead = ahead as u32;
            p.draw_behind = (!ahead) as u32;
            for &(h, o) in per_turn.iter().rev().take(50) {
                p.draw_tail_rest.0 += h as u32;
                p.draw_tail_rest.1 += o as u32;
                p.draw_tail_turns += 1;
            }
        }
        if w == 0.0 {
            p.losses = 1;
            if max_lead > 0 {
                p.loss_led = 1;
            }
        }
        for n in used {
            p.hell_moves.insert(n, (1, w));
        }
        (oi, p)
    });
    let mut agg: Vec<Pat> = vec![Pat::default(); nopp];
    for (oi, p) in res {
        let a = &mut agg[oi];
        a.games += p.games;
        a.wins += p.wins;
        a.draws += p.draws;
        a.turns += p.turns;
        for (k, v) in p.hell_mix {
            *a.hell_mix.entry(k).or_default() += v;
        }
        for (k, v) in p.opp_mix {
            *a.opp_mix.entry(k).or_default() += v;
        }
        for (k, (u, w)) in p.hell_moves {
            let e = a.hell_moves.entry(k).or_default();
            e.0 += u;
            e.1 += w;
        }
        a.rest_full += p.rest_full;
        a.rest_total += p.rest_total;
        a.draw_tail_rest.0 += p.draw_tail_rest.0;
        a.draw_tail_rest.1 += p.draw_tail_rest.1;
        a.draw_tail_turns += p.draw_tail_turns;
        a.losses += p.losses;
        a.loss_with_more_live += p.loss_with_more_live;
        a.draw_ahead += p.draw_ahead;
        a.draw_behind += p.draw_behind;
        a.loss_led += p.loss_led;
    }
    for (oi, a) in agg.iter().enumerate() {
        let g = a.games as f64;
        println!("\n== Hell vs {} : {} games, score {:.1}%, draws {} ({:.1}%), avg turns {:.1}", labels[oi], a.games,
            a.wins / g * 100.0, a.draws, a.draws as f64 / g * 100.0, a.turns as f64 / g);
        let fmt = |m: &HashMap<String, u32>| {
            let mut v: Vec<_> = m.iter().collect();
            v.sort();
            v.iter().map(|(k, c)| format!("{k} {:.1}", **c as f64 / g)).collect::<Vec<_>>().join("  ")
        };
        println!("  hell per game: {}", fmt(&a.hell_mix));
        println!("  opp  per game: {}", fmt(&a.opp_mix));
        println!("  hell rests at full stamina: {} of {}", a.rest_full, a.rest_total);
        if a.draws > 0 {
            println!("  draw tails (last 50 turns): hell rest {:.0}%  opp rest {:.0}%",
                a.draw_tail_rest.0 as f64 / a.draw_tail_turns as f64 * 100.0,
                a.draw_tail_rest.1 as f64 / a.draw_tail_turns as f64 * 100.0);
        }
        println!("  losses {} (after leading on live mons: {}); draws hell-ahead {} hell-behind {}", a.losses, a.loss_led, a.draw_ahead, a.draw_behind);
    }
    // Move usage pooled: per-move games-used and win rate in those games.
    let mut pooled: HashMap<String, (u32, f64)> = HashMap::new();
    for a in &agg {
        for (k, (u, w)) in &a.hell_moves {
            let e = pooled.entry(k.clone()).or_default();
            e.0 += u;
            e.1 += w;
        }
    }
    let mut v: Vec<_> = pooled.into_iter().collect();
    v.sort_by(|a, b| b.1 .0.cmp(&a.1 .0));
    println!("\nHell move usage (games used, score in those games):");
    for (k, (u, w)) in v.iter().take(80) {
        println!("  {:<22} {:>5}  {:>5.1}%", k, u, w / *u as f64 * 100.0);
    }
}

// ── fit ─────────────────────────────────────────────────────────────────────

struct Row {
    f: [f64; N_FEATURES],
    y: f64,
    game: usize,
    turn: u32,
    live: u32,
}

fn collect_rows(specs: Vec<(GameSpec, u8, usize)>, threads: usize) -> Vec<Row> {
    let book = roster::address_book();
    let all: Weights = [1.0; N_FEATURES];
    let items: Vec<(usize, (GameSpec, u8, usize))> = specs.into_iter().enumerate().collect();
    let res = par(items, threads, |(gi, (spec, _hseat, _))| {
        let mut rows: Vec<([f64; N_FEATURES], u8, u32, u32)> = Vec::new();
        let out = play_game_hooked(&spec, &book, false, |sim, t, mv, _| {
            if mv[0].is_none() || mv[1].is_none() {
                return;
            }
            for cpu in [0u8, 1u8] {
                let seat = Seat { cpu };
                let v = capture_view(sim, seat, sim.battle_key);
                let f = features_ext(sim, seat, &v, &all);
                let live = (v.p0.iter().chain(v.p1.iter()).filter(|m| !m.ko).count()) as u32;
                rows.push((f, cpu, t, live));
            }
        });
        rows.into_iter()
            .map(|(f, cpu, turn, live)| {
                let y = match out.winner_seat {
                    Some(s) if s == cpu => 1.0,
                    Some(_) => 0.0,
                    None => 0.5,
                };
                Row { f, y, game: gi, turn, live }
            })
            .collect::<Vec<_>>()
    });
    res.into_iter().flatten().collect()
}

/// L2-regularized logistic regression (no intercept — the data is perspective-symmetric) by
/// Newton's method on standardized lanes. Returns raw-scale coefficients.
fn logit_fit(rows: &[&Row], lanes: &[usize], l2: f64) -> Vec<f64> {
    let k = lanes.len();
    let n = rows.len() as f64;
    let sd: Vec<f64> = lanes
        .iter()
        .map(|&j| {
            let m = rows.iter().map(|r| r.f[j]).sum::<f64>() / n;
            (rows.iter().map(|r| (r.f[j] - m).powi(2)).sum::<f64>() / n).sqrt().max(1e-9)
        })
        .collect();
    let mut b = vec![0.0f64; k];
    for _ in 0..30 {
        let mut g = vec![0.0f64; k];
        let mut h = vec![vec![0.0f64; k]; k];
        for r in rows {
            let x: Vec<f64> = lanes.iter().zip(&sd).map(|(&j, s)| r.f[j] / s).collect();
            let z: f64 = x.iter().zip(&b).map(|(a, c)| a * c).sum();
            let p = 1.0 / (1.0 + (-z).exp());
            let wgt = p * (1.0 - p);
            for i in 0..k {
                g[i] += (p - r.y) * x[i];
                for j in 0..k {
                    h[i][j] += wgt * x[i] * x[j];
                }
            }
        }
        for i in 0..k {
            g[i] = g[i] / n + l2 * b[i];
            for j in 0..k {
                h[i][j] /= n;
            }
            h[i][i] += l2;
        }
        let step = solve(h, g);
        let mut mx = 0.0f64;
        for i in 0..k {
            b[i] -= step[i];
            mx = mx.max(step[i].abs());
        }
        if mx < 1e-9 {
            break;
        }
    }
    b.iter().zip(&sd).map(|(c, s)| c / s).collect()
}

fn solve(mut a: Vec<Vec<f64>>, mut b: Vec<f64>) -> Vec<f64> {
    let n = b.len();
    for c in 0..n {
        let p = (c..n).max_by(|&i, &j| a[i][c].abs().total_cmp(&a[j][c].abs())).unwrap();
        a.swap(c, p);
        b.swap(c, p);
        for r in c + 1..n {
            let f = a[r][c] / a[c][c];
            for k in c..n {
                a[r][k] -= f * a[c][k];
            }
            b[r] -= f * b[c];
        }
    }
    let mut x = vec![0.0; n];
    for c in (0..n).rev() {
        let s: f64 = (c + 1..n).map(|k| a[c][k] * x[k]).sum();
        x[c] = (b[c] - s) / a[c][c];
    }
    x
}

fn logloss(rows: &[&Row], lanes: &[usize], coef: &[f64]) -> f64 {
    let mut s = 0.0;
    for r in rows {
        let z: f64 = lanes.iter().zip(coef).map(|(&j, c)| r.f[j] * c).sum();
        let p = (1.0 / (1.0 + (-z).exp())).clamp(1e-9, 1.0 - 1e-9);
        s -= r.y * p.ln() + (1.0 - r.y) * (1.0 - p).ln();
    }
    s / rows.len() as f64
}

/// Pairwise ranking accuracy: within a game and turn bucket, how often does the score order
/// two positions the way their outcomes do (ties in outcome skipped). Proxy for eval ranking.
fn fit(rows: Vec<Row>, l2: f64) {
    let train: Vec<&Row> = rows.iter().filter(|r| r.game % 5 != 0).collect();
    let test: Vec<&Row> = rows.iter().filter(|r| r.game % 5 == 0).collect();
    println!("positions: train {} test {}", train.len(), test.len());
    for thr in [2.0f64, 5.0, 50.0] {
        let nr = rows.iter().filter(|r| r.f[4].abs() > thr).count();
        let mut gs: Vec<usize> = rows.iter().filter(|r| r.f[4].abs() > thr).map(|r| r.game).collect();
        gs.dedup();
        gs.sort();
        gs.dedup();
        let ng = rows.iter().map(|r| r.game).max().unwrap_or(0) + 1;
        println!("  |statdelta| > {thr}: {:.1}% of positions, {} of {} games", nr as f64 / rows.len() as f64 * 100.0, gs.len(), ng);
    }
    for j in 0..N_FEATURES {
        let v: Vec<f64> = rows.iter().map(|r| r.f[j]).collect();
        let n = v.len() as f64;
        let m = v.iter().sum::<f64>() / n;
        let sd = (v.iter().map(|x| (x - m).powi(2)).sum::<f64>() / n).sqrt();
        let nz = v.iter().filter(|x| **x != 0.0).count();
        let (mn, mx) = v.iter().fold((f64::MAX, f64::MIN), |a, &x| (a.0.min(x), a.1.max(x)));
        println!("  lane {:<10} sd {:>10.3} min {:>12.3} max {:>12.3} nonzero {:.1}%", LANES[j], sd, mn, mx, nz as f64 / n * 100.0);
    }
    let base: Vec<usize> = (0..6).collect();
    // Default weights with one fitted temperature.
    let dw: Vec<f64> = base.iter().map(|&j| DEFAULT_WEIGHTS[j]).collect();
    let t_rows: Vec<Row> = train.iter().map(|r| {
        let mut f = [0.0; N_FEATURES];
        f[0] = base.iter().zip(&dw).map(|(&j, w)| r.f[j] * w).sum();
        Row { f, y: r.y, game: r.game, turn: r.turn, live: r.live }
    }).collect();
    let t_refs: Vec<&Row> = t_rows.iter().collect();
    let temp = logit_fit(&t_refs, &[0], l2)[0];
    let scaled: Vec<f64> = dw.iter().map(|w| w * temp).collect();
    println!("default weights, fitted scale {:.5}: test logloss {:.4} (train {:.4})", temp,
        logloss(&test, &base, &scaled), logloss(&train, &base, &scaled));
    let show = |lanes: &[usize], coef: &[f64]| {
        // Normalize so hp = 1 for comparison with DEFAULT_WEIGHTS.
        let hp = coef[0];
        lanes.iter().zip(coef).map(|(&j, c)| format!("{}={:.2}", LANES[j], c / hp)).collect::<Vec<_>>().join(" ")
    };
    let base: Vec<usize> = vec![0, 1, 2, 17, 16];
    let c = logit_fit(&train, &base, l2);
    println!("fit base6: test {:.4}  [{}]", logloss(&test, &base, &c), show(&base, &c));
    let ll_base = logloss(&test, &base, &c);
    for extra in [5usize, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15] {
        let mut lanes = base.clone();
        lanes.push(extra);
        let c = logit_fit(&train, &lanes, l2);
        let ll = logloss(&test, &lanes, &c);
        println!("  +{:<10} test {:.4} (Δ {:+.4})  [{}]", LANES[extra], ll, ll - ll_base, show(&lanes, &c));
    }
    let all: Vec<usize> = vec![0, 1, 2, 17, 16, 6, 8, 9, 10, 12, 15];
    let c = logit_fit(&train, &all, l2);
    println!("fit all: test {:.4} (Δ {:+.4})\n  [{}]", logloss(&test, &all, &c), logloss(&test, &all, &c) - ll_base, show(&all, &c));
    // Phase split: early (both sides >=3 live) vs late.
    for (label, pred) in [("early (>=7 live)", 0u8), ("mid (5-6 live)", 1u8), ("late (<=4 live)", 2u8)] {
        let sel = |r: &&Row| -> bool {
            match pred { 0 => r.live >= 7, 1 => r.live >= 5 && r.live <= 6, _ => r.live <= 4 }
        };
        let tr: Vec<&Row> = train.iter().copied().filter(sel).collect();
        let te: Vec<&Row> = test.iter().copied().filter(sel).collect();
        if tr.len() < 200 { continue; }
        let c = logit_fit(&tr, &all, l2);
        println!("phase {label}: n {} test {:.4}\n  [{}]", tr.len(), logloss(&te, &all, &c), show(&all, &c));
    }
}

// ── regret ──────────────────────────────────────────────────────────────────

fn regret(roster: &Roster, specs: Vec<(GameSpec, u8, usize)>, threads: usize, rollouts: u32, sample: u32, labels: &[String], rollout_bot: &'static str) {
    let book = roster::address_book();
    let rb = rollout_bot;
    let res = par(specs, threads, |(spec, hseat, oi)| {
        let hs = Seat { cpu: hseat };
        let hids = if hseat == 0 { spec.p0_ids.clone() } else { spec.p1_ids.clone() };
        let mut recs: Vec<String> = Vec::new();
        let mut n_dec = 0u32;
        let out = play_game_hooked(&spec, &book, false, |sim, t, mv, _| {
            let (Some(hm), Some(om)) = (mv[hseat as usize], mv[1 - hseat as usize]) else { return };
            n_dec += 1;
            if (t + spec.seed) % sample != 0 {
                return;
            }
            let bk = sim.battle_key;
            let mut local = JsRng::new(0x5EED);
            let v = calculate_valid_moves(sim, hs, bk, &mut local);
            let cands: Vec<Mv> = v.moves.iter().chain(v.switches.iter()).chain(v.no_op.iter()).copied().collect();
            if cands.len() < 2 {
                return;
            }
            // Rollout pilots: the Hell side keeps the reveal (production), the opponent is blind.
            let cfg = |peek: bool| BotConfig {
                weights: DEFAULT_WEIGHTS,
                doubles_eval: Default::default(),
                search_depth: 0,
                search_peek: peek,
                search_mixed: false,
                search_opts: Default::default(),
            };
            let pilots = if hseat == 0 { [(rb, cfg(true)), (rb, cfg(false))] } else { [(rb, cfg(false)), (rb, cfg(true))] };
            let mut w = vec![0.0f64; cands.len()];
            for (ci, &c) in cands.iter().enumerate() {
                for r in 0..rollouts {
                    let salt = 0x1000_0000u128 + r as u128 * 7919;
                    let (p0, p1) = if hseat == 0 { (om, c) } else { (c, om) };
                    let child = sim.apply_hypothetical_from(bk, Some(chomp_strategies::sim::HypoMove { move_index: p0.move_index, salt, extra_data: p0.extra_data }),
                        Some(chomp_strategies::sim::HypoMove { move_index: p1.move_index, salt: salt ^ 0xabcdef, extra_data: p1.extra_data }));
                    let live = sim.battle_key;
                    sim.battle_key = child;
                    let res = rollout_from(sim, pilots, Some(hseat), 0x77 + r, 200);
                    sim.battle_key = live;
                    sim.dispose_fork(child);
                    w[ci] += match res { Some(s) if s == hseat => 1.0, Some(_) => 0.0, None => 0.5 };
                }
                w[ci] /= rollouts as f64;
            }
            let chosen = cands.iter().position(|c| *c == hm).unwrap_or(0);
            let (bi, bw) = w.iter().enumerate().fold((0, f64::MIN), |a, (i, &x)| if x > a.1 { (i, x) } else { a });
            let view = capture_view(sim, hs, bk);
            let cl = view.p1.iter().filter(|m| !m.ko).count();
            let ol = view.p0.iter().filter(|m| !m.ko).count();
            let (_, a) = active_mon_indices(sim, hs, bk);
            let st = mon_current_stamina(sim, hs, bk, VCPU, a);
            let (cc, cn) = category(sim, hs, hm, roster, &hids);
            let (bc, bn) = category(sim, hs, cands[bi], roster, &hids);
            let (_, on) = category(sim, Seat { cpu: 1 - hseat }, om, roster,
                &(if hseat == 0 { spec.p1_ids.clone() } else { spec.p0_ids.clone() }));
            recs.push(format!(
                "{:.3}\t{:.3}\t{:.3}\t{}\t{}\t{}\t{}\t{}\t{}\t{}\t{}\t{}\t{}",
                bw - w[chosen], w[chosen], bw, cc, cn, bc, bn, on, cl, ol, st, t, cands.len()
            ));
        });
        let res = match out.winner_seat { Some(s) if s == hseat => "W", Some(_) => "L", None => "D" };
        (oi, res.to_string(), recs, n_dec)
    });
    println!("regret\twchosen\twbest\tcat\tmove\tbestcat\tbestmove\toppmove\tlive\toplive\tstam\tturn\tncand\topp\tresult");
    for (oi, r, recs, _) in &res {
        for line in recs {
            println!("{line}\t{}\t{r}", labels[*oi]);
        }
    }
}

fn list(specs: &[(GameSpec, u8, usize)], threads: usize, labels: &[String]) {
    let book = roster::address_book();
    let items: Vec<(usize, GameSpec, u8, usize)> = specs.iter().enumerate().map(|(i, (s, h, o))| (i, s.clone(), *h, *o)).collect();
    let res = par(items, threads, |(i, spec, hseat, oi)| {
        let out = play_game_hooked(&spec, &book, false, |_, _, _, _| {});
        let r = match out.winner_seat { Some(s) if s == hseat => "W", Some(_) => "L", None => "D" };
        (i, oi, r, out.turns)
    });
    for (i, oi, r, t) in res {
        if r != "W" {
            println!("{i}\t{}\t{r}\t{t}", labels[oi]);
        }
    }
}

fn narrate(roster: &Roster, spec: &GameSpec, hseat: u8, from: u32, to: u32) {
    let book = roster::address_book();
    let ids = [spec.p0_ids.clone(), spec.p1_ids.clone()];
    let names = |v: &[u32]| v.iter().map(|&i| roster.mon_name(i)).collect::<Vec<_>>().join(",");
    println!("hell seat {hseat}  p0=[{}] ({})  p1=[{}] ({})", names(&ids[0]), spec.p0_strategy, names(&ids[1]), spec.p1_strategy);
    let out = play_game_hooked(spec, &book, false, |sim, t, mv, _| {
        if t < from || t > to {
            return;
        }
        let mut line = format!("t{t:>3}");
        for side in [0u8, 1u8] {
            let seat = Seat { cpu: side };
            let bk = sim.battle_key;
            let (_, a) = active_mon_indices(sim, seat, bk);
            let v = capture_view(sim, seat, bk);
            let st = mon_current_stamina(sim, seat, bk, VCPU, a);
            let lbl = match mv[side as usize] {
                None => "-".to_string(),
                Some(m) if m.move_index == SWITCH_MOVE_INDEX => format!("sw->{}", roster.mon_name(ids[side as usize][m.extra_data as usize])),
                Some(m) if m.move_index == NO_OP_INDEX => "rest".to_string(),
                Some(m) => roster.move_name(ids[side as usize][a], m.move_index),
            };
            let tag = if side == hseat { "H" } else { "O" };
            let bench: String = v.p1.iter().enumerate().filter(|(i, _)| *i != a).map(|(_, m)| if m.ko { "x".to_string() } else { format!("{}", m.hp * 100 / m.max_hp.max(1)) }).collect::<Vec<_>>().join("/");
            line += &format!(" | {tag} {:<10} {:>4}/{:<4} st{} [{bench}] {:<18}", roster.mon_name(ids[side as usize][a]), v.p1[a].hp, v.p1[a].max_hp, st, lbl);
        }
        println!("{line}");
    });
    println!("winner {:?} turns {}", out.winner_seat, out.turns);
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let mode = args.get(1).cloned().unwrap_or_else(|| "patterns".into());
    let games = arg_u(&args, "--games", 300) as usize;
    let seed = arg_u(&args, "--seed", 0xbeefcafe) as u32;
    let seed_base = arg_u(&args, "--seed-base", 10_000) as u32;
    let threads = arg_u(&args, "--threads", std::thread::available_parallelism().map(|n| n.get()).unwrap_or(4) as u64) as usize;
    let hell = HellCfg::parse(&arg(&args, "--hell").unwrap_or_default());
    let opp_names: Vec<String> = arg(&args, "--opps").unwrap_or_else(|| "greedy,nopeek,hell-blind".into())
        .split(',').map(String::from).collect();
    let opps: Vec<Pilot> = opp_names.iter().map(|o| Pilot::parse(o)).collect();
    let root = std::env::var("CHOMP_ROOT").map(PathBuf::from).unwrap_or_else(|_| {
        PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("..").join("..").join("..")
    });
    let roster = load_roster(&root);
    let specs = build(&roster, &hell, &opps, games, seed, seed_base);
    match mode.as_str() {
        "patterns" => patterns(&roster, specs, threads, opps.len(), &opp_names),
        "fit" => {
            let rows = collect_rows(specs, threads);
            fit(rows, arg(&args, "--l2").map(|v| v.parse().unwrap()).unwrap_or(1e-4));
        }
        "regret" => {
            let rb = bots::parse(&arg(&args, "--rollout-bot").unwrap_or_else(|| "search-d1".into())).expect("rollout bot");
            regret(&roster, specs, threads, arg_u(&args, "--rollouts", 16) as u32, arg_u(&args, "--sample", 3) as u32, &opp_names, rb)
        }
        "list" => list(&specs, threads, &opp_names),
        "probe" => {
            use chomp_engine::Enums::MonStateIndexName as I;
            use chomp_strategies::view::{mon_state, mon_value};
            let book = roster::address_book();
            let mut shown = 0;
            for (gi, (spec, _, _)) in specs.iter().enumerate().take(300) {
                play_game_hooked(spec, &book, false, |sim, t, mv, _| {
                    if shown > 12 || mv[0].is_none() || mv[1].is_none() { return; }
                    for cpu in [0u8, 1] {
                        let seat = Seat { cpu };
                        let bk = sim.battle_key;
                        let (_, a) = active_mon_indices(sim, seat, bk);
                        let st = mon_state(sim, seat, bk, VCPU, a, I::Stamina);
                        let sv = mon_value(sim, seat, bk, VCPU, a, I::Stamina);
                        let at = mon_state(sim, seat, bk, VCPU, a, I::Attack);
                        let sp = mon_state(sim, seat, bk, VCPU, a, I::Speed);
                        if st > 3 || sv > 10 {
                            let ids = if cpu == 0 { &spec.p0_ids } else { &spec.p1_ids };
                            let m = mv[cpu as usize].unwrap();
                            let mn = if m.move_index < 4 { roster.move_name(ids[a], m.move_index) } else { format!("{}", m.move_index) };
                            println!("g{gi} t{t} side{cpu} {} stamina value {sv} delta {st} atk delta {at} spd delta {sp} move {mn}", roster.mon_name(ids[a]));
                            shown += 1;
                        }
                    }
                });
            }
        }
        "narrate" => {
            let i = arg_u(&args, "--index", 0) as usize;
            let (s, h, _) = &specs[i];
            narrate(&roster, s, *h, arg_u(&args, "--from", 0) as u32, arg_u(&args, "--to", 400) as u32);
        }
        _ => panic!("mode: patterns | fit | regret | list | narrate"),
    }
}
