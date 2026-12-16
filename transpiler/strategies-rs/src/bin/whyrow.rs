//! Why-row — explain a shipped-CPU decision that turned out to be a costly no-op.
//!
//! Plays shipped-config games (blind). The first `--events` times `--mon` picks `--move` and the
//! move changes nothing (full-state fork compare vs resting) while below max stamina, the decision
//! is re-run with the search's root trace on, printing the position and every root row's value
//! (phase 0 = beam guidance, 1 = deepened).
//!
//!   CHOMP_ROOT=../.. ./target/release/whyrow --mon Aurox --move "Gilded Recovery" --events 3
//!
//! `--when ACTION` (a move name, `rest` or `switch`) instead traces the decisions where `--mon`
//! chose ACTION while `--move` was legal, and `--leaf` then compares `--move` against that pick.
//!
//!   CHOMP_ROOT=../.. ./target/release/whyrow --mon Embursa --move Q5 --when rest --events 3 --leaf

use chomp_rt::{B256, U256};
use chomp_strategies::arena::build_specs_with;
use chomp_strategies::audit::signature;
use chomp_strategies::bots::{SEARCH_SHIPPED, SEARCH_SHIPPED_V2};
use chomp_strategies::evaluator::HELL_WEIGHTS;
use chomp_strategies::game::play_game_hooked;
use chomp_strategies::jsrng::JsRng;
use chomp_strategies::roster::{self, load_roster};
use chomp_strategies::search::{self, trace, MUNCH_SINGLES, MUNCH_SINGLES_DEPTH};
use chomp_strategies::sim::HypoMove;
use chomp_strategies::view::{
    active_mon_indices, capture_view, mon_current_hp, mon_current_stamina, mon_max_hp, Mv, Seat, VCPU, VOPP,
};
use std::path::PathBuf;

fn arg(args: &[String], flag: &str) -> Option<String> {
    args.iter().position(|a| a == flag).and_then(|i| args.get(i + 1)).cloned()
}

const OBS: Seat = Seat { cpu: 1 };

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let mon_name = arg(&args, "--mon").expect("--mon");
    let move_name = arg(&args, "--move").expect("--move");
    let want: usize = arg(&args, "--events").map(|v| v.parse().unwrap()).unwrap_or(3);
    let games: usize = arg(&args, "--games").map(|v| v.parse().unwrap()).unwrap_or(3000);
    let chomp_root = std::env::var("CHOMP_ROOT").map(PathBuf::from).unwrap_or_else(|_| {
        PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("..").join("..").join("..")
    });
    let roster = load_roster(&chomp_root);
    let book = roster::address_book();
    let target = roster.mons.iter().find(|m| m.name == mon_name).expect("mon");
    let lane = target.catalog.iter().take(4).position(|c| c.name == move_name).expect("move not in loadout") as u8;
    let when = arg(&args, "--when");
    let v2 = args.iter().any(|a| a == "--v2");
    let pilot = if v2 { SEARCH_SHIPPED_V2 } else { SEARCH_SHIPPED };
    let (specs, _) = build_specs_with(&roster, games, 0xbeefcafe, 10_000, &[(pilot, pilot)]);

    let mut found = 0usize;
    let summary = args.iter().any(|a| a == "--summary");
    // [statused teammate existed, iso tie with rest, iso chosen > rest, iso chosen < rest, costly]
    let mut tally = [0usize; 5];
    // deep, isolated: [capped: chosen>rest, capped: tie, capped: chosen<rest, full-width: chosen>rest, tie, chosen<rest]
    let mut deep = [0usize; 6];
    for spec in &specs {
        if found >= want {
            break;
        }
        let _ = play_game_hooked(spec, &book, false, |sim, t, moves, salts| {
            if found >= want {
                return;
            }
            let bk: B256 = sim.battle_key;
            let (a0, a1) = active_mon_indices(sim, OBS, bk);
            for side in 0..2usize {
                let Some(mv) = moves[side] else { continue };
                let (active, ids, vp) = if side == 0 { (a0, &spec.p0_ids, VOPP) } else { (a1, &spec.p1_ids, VCPU) };
                if ids.get(active) != Some(&target.id) {
                    continue;
                }
                let other = moves[1 - side];
                let mk = |mine: Mv| {
                    let mut a: [Option<HypoMove>; 2] = [None, None];
                    a[side] = Some(HypoMove { move_index: mine.move_index, salt: salts[side], extra_data: mine.extra_data });
                    if let Some(o) = other {
                        a[1 - side] = Some(HypoMove { move_index: o.move_index, salt: salts[1 - side], extra_data: o.extra_data });
                    }
                    a
                };
                if let Some(w) = &when {
                    let label = match mv.move_index {
                        0..=3 => roster.move_name(target.id, mv.move_index),
                        125 => "switch".to_string(),
                        _ => "rest".to_string(),
                    };
                    if &label != w || !sim.validate_move(bk, U256::from(side as u64), lane, 0) {
                        continue;
                    }
                } else {
                    if mv.move_index != lane {
                        continue;
                    }
                    if mon_current_stamina(sim, OBS, bk, vp, active) >= target.stats.stamina as i64 {
                        continue;
                    }
                    let [x0, x1] = mk(mv);
                    let fa = sim.apply_hypothetical(x0, x1);
                    let sa = signature(sim, fa, Some((vp, active)));
                    sim.dispose_fork(fa);
                    let [y0, y1] = mk(Mv { move_index: 126, extra_data: 0 });
                    let fb = sim.apply_hypothetical(y0, y1);
                    let sb = signature(sim, fb, Some((vp, active)));
                    sim.dispose_fork(fb);
                    if sa != sb {
                        continue;
                    }
                }
                found += 1;
                if args.iter().any(|a| a == "--saltcheck") {
                    let tgt_status = u64::try_from(chomp_engine::Engine::getMonStatusClass(
                        &mut sim.world, bk, U256::from(side as u64), U256::from(mv.extra_data as u64),
                    ))
                    .unwrap_or(0);
                    println!("seed {} turn {} target mon{} status-at-decision {}", spec.seed, t, mv.extra_data, tgt_status);
                    // Same turn, physical forks: real salts vs constant salts, chosen vs rest.
                    for (label, sl) in [("real salts", salts), ("const salts", [0x5a17u128, 0x5a17u128])] {
                        let mut a: [Option<HypoMove>; 2] = [None, None];
                        let mut b: [Option<HypoMove>; 2] = [None, None];
                        a[side] = Some(HypoMove { move_index: mv.move_index, salt: sl[side], extra_data: mv.extra_data });
                        b[side] = Some(HypoMove { move_index: 126, salt: sl[side], extra_data: 0 });
                        if let Some(o) = other {
                            let h = Some(HypoMove { move_index: o.move_index, salt: sl[1 - side], extra_data: o.extra_data });
                            a[1 - side] = h;
                            b[1 - side] = h;
                        }
                        let fa = sim.apply_hypothetical(a[0], a[1]);
                        let fb = sim.apply_hypothetical(b[0], b[1]);
                        let why = chomp_strategies::audit::explain_diff(sim, fa, fb);
                        sim.dispose_fork(fa);
                        sim.dispose_fork(fb);
                        println!("seed {} turn {} side {} mv {:?} opp {:?} [{label}]: {}", spec.seed, t, side, mv, other,
                            if why.is_empty() { "NO DIFF (fizzle)".to_string() } else { why.join("; ").chars().take(160).collect() });
                    }
                    continue;
                }
                if args.iter().any(|a| a == "--domcheck") {
                    // Which opponent replies make this move differ from resting (root, search salt)?
                    let seat = Seat { cpu: side as u8 };
                    let rows = search::dominance_breakers(sim, seat, bk, mv);
                    let tgt_status = u64::try_from(chomp_engine::Engine::getMonStatusClass(
                        &mut sim.world, bk, U256::from(side as u64), U256::from(mv.extra_data as u64),
                    ))
                    .unwrap_or(0);
                    let real = other.map(|o| format!("{}:{}", o.move_index, o.extra_data)).unwrap_or("-".into());
                    println!(
                        "seed {} turn {} target mon{} status {} real-reply {}: {}",
                        spec.seed, t, mv.extra_data, tgt_status, real, rows
                    );
                    continue;
                }
                if summary {
                    let seat = Seat { cpu: side as u8 };
                    let view = capture_view(sim, seat, bk);
                    let iso = search::isolated_guidance(sim, seat, &view, &HELL_WEIGHTS, MUNCH_SINGLES_DEPTH, &MUNCH_SINGLES);
                    let vc = iso.iter().find(|(a, _)| *a == Some(mv)).map(|x| x.1);
                    let vr = iso.iter().find(|(a, _)| a.map(|m| m.move_index) == Some(126)).map(|x| x.1);
                    if let (Some(vc), Some(vr)) = (vc, vr) {
                        if (vc - vr).abs() < 1e-9 { tally[1] += 1 } else if vc > vr { tally[2] += 1 } else { tally[3] += 1 }
                    }
                    let statused_bench = ids.iter().enumerate().any(|(i, _)| {
                        i != active
                            && chomp_strategies::view::mon_current_hp(sim, OBS, bk, vp, i) > 0
                            && u64::try_from(chomp_engine::Engine::getMonStatusClass(
                                &mut sim.world, bk, U256::from(side as u64), U256::from(i as u64),
                            ))
                            .unwrap_or(0)
                                != 0
                    });
                    if statused_bench { tally[0] += 1; }
                    for (fw, off) in [(false, 0usize), (true, 3usize)] {
                        let rows = search::isolated_deep(sim, seat, &view, &HELL_WEIGHTS, MUNCH_SINGLES_DEPTH, &MUNCH_SINGLES, fw);
                        let vc = rows.iter().find(|(a, _)| *a == Some(mv)).map(|x| x.1);
                        let vr = rows.iter().find(|(a, _)| a.map(|m| m.move_index) == Some(126)).map(|x| x.1);
                        if let (Some(vc), Some(vr)) = (vc, vr) {
                            deep[off + if vc > vr + 1e-9 { 0 } else if (vc - vr).abs() <= 1e-9 { 1 } else { 2 }] += 1;
                        }
                    }
                    let mut st = [0i64; 2];
                    for (k, mine) in [mv, Mv { move_index: 126, extra_data: 0 }].into_iter().enumerate() {
                        let [x0, x1] = mk(mine);
                        let f = sim.apply_hypothetical(x0, x1);
                        st[k] = mon_current_stamina(sim, OBS, f, vp, active);
                        sim.dispose_fork(f);
                    }
                    if st[1] > st[0] { tally[4] += 1; }
                    continue;
                }

                // Re-run the decision exactly as the shipped bot does in blind play, traced.
                let seat = Seat { cpu: side as u8 };
                let view = capture_view(sim, seat, bk);
                trace::ROOT.with(|r| *r.borrow_mut() = Some(Vec::new()));
                let mut rng = JsRng::new(1);
                let again = search::decide_with(
                    sim, seat, &view, Mv { move_index: 0, extra_data: 0 }, &HELL_WEIGHTS, MUNCH_SINGLES_DEPTH,
                    false, false, &mut rng, &MUNCH_SINGLES,
                );
                let rows = trace::ROOT.with(|r| r.borrow_mut().take()).unwrap_or_default();

                let ids_other = if side == 0 { &spec.p1_ids } else { &spec.p0_ids };
                let (oact, ovp) = if side == 0 { (a1, VCPU) } else { (a0, VOPP) };
                println!("\n=== game seed {} turn {} side {} ===", spec.seed, t, side);
                println!(
                    "  {} hp {}/{} sta {}   vs   {} hp {}/{} sta {}",
                    mon_name,
                    mon_current_hp(sim, OBS, bk, vp, active),
                    mon_max_hp(sim, OBS, bk, vp, active),
                    mon_current_stamina(sim, OBS, bk, vp, active),
                    roster.mon_name(ids_other[oact]),
                    mon_current_hp(sim, OBS, bk, ovp, oact),
                    mon_max_hp(sim, OBS, bk, ovp, oact),
                    mon_current_stamina(sim, OBS, bk, ovp, oact),
                );
                for (i, &id) in ids.iter().enumerate() {
                    let st = u64::try_from(chomp_engine::Engine::getMonStatusClass(
                        &mut sim.world, bk, U256::from(side as u64), U256::from(i as u64),
                    ))
                    .unwrap_or(0);
                    println!(
                        "    team[{i}] {:<10} hp {:>4}/{:<4} status {st}{}",
                        roster.mon_name(id),
                        mon_current_hp(sim, OBS, bk, vp, i),
                        mon_max_hp(sim, OBS, bk, vp, i),
                        if i == active { "  (active)" } else { "" }
                    );
                }
                println!("  actual pick: lane {} extra {} | re-run pick: {:?}", mv.move_index, mv.extra_data, again);
                let name = |m: Option<Mv>| match m {
                    Some(m) if m.move_index < 4 => format!("{} [x{}]", roster.move_name(target.id, m.move_index), m.extra_data),
                    Some(m) if m.move_index == 125 => format!("switch->{} ({})", m.extra_data, roster.mon_name(ids[m.extra_data as usize])),
                    Some(_) => "rest".to_string(),
                    None => "-".to_string(),
                };
                for (a, phase, v) in rows {
                    println!("    {} {:<34} {:>10.2}", if phase == 0 { "guide" } else { "DEEP " }, name(a), v);
                }
                if args.iter().any(|a| a == "--isolated") {
                    for (a, v) in search::isolated_guidance(sim, seat, &view, &HELL_WEIGHTS, MUNCH_SINGLES_DEPTH, &MUNCH_SINGLES) {
                        println!("    iso   {:<34} {:>10.2}", name(a), v);
                    }
                }
                if args.iter().any(|a| a == "--leaf") {
                    // One ply down: the chosen move vs rest against each legal opponent reply, as
                    // weighted feature differences (chosen minus rest; nonzero lanes only).
                    use chomp_strategies::evaluator::{features_ext, N_FEATURES};
                    use chomp_strategies::sim::HypoMove as H;
                    use chomp_strategies::view::apply_hypothetical;
                    let opp_phys = U256::from((1 - side) as u64);
                    let mut replies: Vec<Mv> = (0..4u8)
                        .filter(|&l| sim.validate_move(bk, opp_phys, l, 0))
                        .map(|l| Mv { move_index: l, extra_data: 0 })
                        .collect();
                    replies.push(Mv { move_index: 126, extra_data: 0 });
                    let lanes = ["HP","KO","MATCHUP","STAMINA","STAT_DELTA","SKIP","STATUS","STARVED","BENCH_STAM","SPEED","THREAT","ACTIVE_HP","RACE","HP_END","KO_RATIO","STAM_CONCAVE","STAT_SAT","STAM_SAT"];
                    for o in replies {
                        let mut f = [[0.0f64; N_FEATURES]; 2];
                        let pair = if when.is_some() {
                            [Mv { move_index: lane, extra_data: 0 }, mv]
                        } else {
                            [mv, Mv { move_index: 126, extra_data: 0 }]
                        };
                        for (k, mine) in pair.into_iter().enumerate() {
                            let me = Some(H { move_index: mine.move_index, salt: 7, extra_data: mine.extra_data });
                            let them = Some(H { move_index: o.move_index, salt: 9, extra_data: o.extra_data });
                            let child = apply_hypothetical(sim, seat, them, me);
                            let av = active_mon_indices(sim, OBS, child);
                            let my_act = if side == 0 { av.0 } else { av.1 };
                            println!(
                                "        [{}] mover stamina {} skip {} flag {}",
                                if k == 0 { "first " } else { "second" },
                                mon_current_stamina(sim, OBS, child, vp, my_act),
                                chomp_strategies::view::mon_skip_turn(sim, OBS, child, vp, my_act),
                                chomp_engine::Engine::getBattleContext(&mut sim.world, child).playerSwitchForTurnFlag
                            );
                            let v = capture_view(sim, seat, child);
                            f[k] = features_ext(sim, seat, &v, &HELL_WEIGHTS);
                            sim.dispose_fork(child);
                        }
                        let diffs: Vec<String> = (0..N_FEATURES)
                            .filter(|&i| (f[0][i] - f[1][i]).abs() > 1e-9 && HELL_WEIGHTS[i] != 0.0)
                            .map(|i| format!("{} {:+.2}", lanes[i], HELL_WEIGHTS[i] * (f[0][i] - f[1][i])))
                            .collect();
                        println!("      vs opp lane {:>3}: first-minus-second (first = --move in --when mode, else the pick; second = the pick, else rest)  {}", o.move_index, if diffs.is_empty() { "(identical)".to_string() } else { diffs.join(", ") });
                    }
                }
            }
        });
    }
    if summary {
        println!(
            "{} {} fizzles below max stamina: {}\n  statused benched teammate existed: {}\n  isolated value vs rest: tie {}, chosen>rest {}, chosen<rest {}\n  resting would have ended with more stamina (costly): {}",
            mon_name, move_name, found, tally[0], tally[1], tally[2], tally[3], tally[4]
        );
        println!(
            "  full-depth isolated, shipped caps: chosen>rest {}, tie {}, chosen<rest {}\n  full-depth isolated, full width:   chosen>rest {}, tie {}, chosen<rest {}",
            deep[0], deep[1], deep[2], deep[3], deep[4], deep[5]
        );
    }
}
