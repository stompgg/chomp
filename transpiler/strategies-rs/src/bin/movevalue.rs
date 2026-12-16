//! Move value — is a rarely chosen move weak, or does the pilot misjudge it?
//!
//! At sampled turns where `--mon` is active, `--move` is legal and the pilot chose something else,
//! the turn is replayed twice on forks with the same opponent move and salts: once with the
//! pilot's action, once with `--move` forced. Each branch is played to the end with the same pilots
//! from the same rollout seeds (paired). A positive delta in some state means the pilot passes up
//! the move where forcing it wins more: a pilot blind spot, not a flaw in the move. Negative
//! everywhere means the move is weak in this kit and meta (with the pilot playing on).
//!
//! A move with a target payload (self-mon / opponent-mon) tries every valid target on seeds A and
//! scores the best on disjoint seeds B, so picking the target does not inflate its score.
//!
//! Games are the one-mon drafts monprofile uses, taken in order until `--events` events are
//! collected (at most two per game), so results do not depend on `--threads`.
//!
//!   CHOMP_ROOT=../.. ./target/release/movevalue --mon Embursa --move Q5 --events 300 \
//!       [--level-effect Baselight] [--pilot search-shipped] [--seeds 4]

use chomp_engine::moves::MoveSlotLib;
use chomp_rt::{B256, U256};
use chomp_strategies::arena::{mon_draft_spec, mon_drafts};
use chomp_strategies::bot::BotConfig;
use chomp_strategies::bots;
use chomp_strategies::cli::{arg, arg_u, chomp_root};
use chomp_strategies::game::{play_game_hooked, rollout_from, run_batch, BotName};
use chomp_strategies::roster::{self, input_type_of, load_roster, InputType};
use chomp_strategies::sim::{HypoMove, Sim};
use chomp_strategies::view::{
    active_mon_indices, effect_level, ko_bitmap, mon_current_hp, mon_current_stamina, move_slot, team_size, Seat,
    VCPU, VOPP,
};
use std::collections::BTreeMap;

const OBS: Seat = Seat { cpu: 1 };
const PER_GAME_CAP: usize = 2;

struct Ev {
    chosen: f64,
    forced: f64,
    keys: Vec<(&'static str, String)>,
}

/// One game's events and its count of turns where the move was legal / chosen.
#[derive(Default)]
struct GameEvents {
    events: Vec<Ev>,
    legal: usize,
    chose: usize,
}

/// Mover-side win fraction over `seeds` rollouts after replaying this turn with `mine` for `side`.
#[allow(clippy::too_many_arguments)]
fn branch_score(
    sim: &mut Sim,
    side: usize,
    mine: (u8, u16),
    other: Option<(u8, u16)>,
    salts: [u128; 2],
    pilot: BotName,
    seed0: u32,
    seeds: u32,
) -> f64 {
    let mut mv: [Option<HypoMove>; 2] = [None, None];
    mv[side] = Some(HypoMove { move_index: mine.0, salt: salts[side], extra_data: mine.1 });
    if let Some((oi, oe)) = other {
        mv[1 - side] = Some(HypoMove { move_index: oi, salt: salts[1 - side], extra_data: oe });
    }
    let fork = sim.apply_hypothetical(mv[0], mv[1]);
    let live = sim.battle_key;
    sim.battle_key = fork;
    let mut wins = 0.0;
    for k in 0..seeds {
        let w = rollout_from(sim, [(pilot, BotConfig::default()), (pilot, BotConfig::default())], None, seed0.wrapping_add(k), 300);
        wins += match w {
            Some(w) if w as usize == side => 1.0,
            Some(_) => 0.0,
            None => 0.5,
        };
    }
    sim.battle_key = live;
    sim.dispose_fork(fork);
    wins / seeds as f64
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let games = arg_u(&args, "--games", 4000) as usize;
    let max_events = arg_u(&args, "--events", 300) as usize;
    let seeds = arg_u(&args, "--seeds", 4) as u32;
    let mon_name = arg(&args, "--mon").expect("--mon NAME");
    let move_name = arg(&args, "--move").expect("--move NAME");
    let level_effect = arg(&args, "--level-effect");
    let wseed = arg_u(&args, "--seed", 0xbeefcafe) as u32;
    let seed_base = arg_u(&args, "--seed-base", 10_000) as u32;
    let threads =
        arg_u(&args, "--threads", std::thread::available_parallelism().map(|n| n.get() as u64).unwrap_or(4)) as usize;
    let pilot_arg = arg(&args, "--pilot").unwrap_or_else(|| bots::SEARCH_SHIPPED.to_string());
    let pilot: BotName = bots::NAMES.iter().copied().find(|n| *n == pilot_arg).expect("--pilot: a registered singles bot");

    let roster = load_roster(&chomp_root());
    let book = roster::address_book();
    let tid = roster.mons.iter().find(|m| m.name == mon_name).map(|m| m.id).expect("--mon not in roster");
    let lane = (0..4u8).find(|&l| roster.move_name(tid, l) == move_name).expect("--move not in the mon's kit");
    let max_hp = roster.mon_by_id(tid).map(|m| m.stats.hp as i64).unwrap_or(1).max(1);
    let specs: Vec<_> =
        mon_drafts(&roster, tid, games, wseed, seed_base).iter().map(|d| mon_draft_spec(&roster, d, pilot, None)).collect();

    let play = |spec: &chomp_strategies::game::GameSpec| -> GameEvents {
        let mut g = GameEvents::default();
        play_game_hooked(spec, &book, false, |sim, t, moves, salts| {
            let bk: B256 = sim.battle_key;
            let (a0, a1) = active_mon_indices(sim, OBS, bk);
            for side in 0..2usize {
                let Some(mv) = moves[side] else { continue };
                let (active, ids, vp, ovp, opp_ids, opp_active) = if side == 0 {
                    (a0, &spec.p0_ids, VOPP, VCPU, &spec.p1_ids, a1)
                } else {
                    (a1, &spec.p1_ids, VCPU, VOPP, &spec.p0_ids, a0)
                };
                if ids.get(active) != Some(&tid) {
                    continue;
                }
                // Candidate payloads for the forced move (empty: not legal this turn).
                let Some(word) = move_slot(sim, OBS, bk, vp, active, lane as usize) else { continue };
                let mut extras: Vec<u16> = vec![0];
                if !MoveSlotLib::isInline(word) {
                    match input_type_of(MoveSlotLib::toIMoveSet(word)) {
                        InputType::SelfMon => {
                            let ko = ko_bitmap(sim, OBS, bk, vp);
                            extras = (0..team_size(sim, OBS, vp))
                                .filter(|&j| j != active && ko & (1u32 << j) == 0)
                                .map(|j| j as u16)
                                .collect();
                        }
                        InputType::OpponentMon => {
                            let ko = ko_bitmap(sim, OBS, bk, ovp);
                            extras = (0..team_size(sim, OBS, ovp)).filter(|&j| ko & (1u32 << j) == 0).map(|j| j as u16).collect();
                        }
                        InputType::None => {}
                    }
                }
                let phys = U256::from(side as u64);
                extras.retain(|&e| sim.validate_move(bk, phys, lane, e));
                if extras.is_empty() {
                    continue;
                }
                g.legal += 1;
                if mv.move_index == lane {
                    g.chose += 1;
                    continue;
                }
                if g.events.len() >= PER_GAME_CAP {
                    continue;
                }
                let other = moves[1 - side].map(|m| (m.move_index, m.extra_data));
                let seed_a = spec.seed.wrapping_mul(7919).wrapping_add(t * 31);
                let seed_b = seed_a.wrapping_add(1_000_003);
                let mut pick = extras[0];
                if extras.len() > 1 {
                    let mut best = -1.0;
                    for &e in &extras {
                        let sc = branch_score(sim, side, (lane, e), other, salts, pilot, seed_a, seeds);
                        if sc > best {
                            best = sc;
                            pick = e;
                        }
                    }
                }
                let chosen = branch_score(sim, side, (mv.move_index, mv.extra_data), other, salts, pilot, seed_b, seeds);
                let forced = branch_score(sim, side, (lane, pick), other, salts, pilot, seed_b, seeds);

                let hp = mon_current_hp(sim, OBS, bk, vp, active).max(0);
                let band = match 100 * hp / max_hp {
                    0..=33 => "0-33%",
                    34..=66 => "34-66%",
                    _ => "67-100%",
                };
                let instead = match mv.move_index {
                    0..=3 => roster.move_name(tid, mv.move_index),
                    125 => "(switch)".into(),
                    _ => "(rest)".into(),
                };
                let mut keys: Vec<(&'static str, String)> = vec![
                    ("hp", band.into()),
                    ("stamina", mon_current_stamina(sim, OBS, bk, vp, active).to_string()),
                    ("turn", match t { 0..=5 => "0-5", 6..=15 => "6-15", _ => "16+" }.into()),
                    ("instead of", instead),
                    ("vs", roster.mon_name(opp_ids[opp_active]).to_string()),
                    // What the opponent actually did this turn (reads such as Rock Pull).
                    ("opponent", match other.map(|o| o.0) {
                        Some(125) => "switch",
                        Some(126) => "rest",
                        Some(_) => "move",
                        None => "none",
                    }
                    .into()),
                ];
                if let Some(e) = &level_effect {
                    let lv = effect_level(sim, bk, side as u64, active, e).map(|v| v & 0xFF).unwrap_or(0);
                    keys.insert(0, ("level", lv.to_string()));
                }
                g.events.push(Ev { chosen, forced, keys });
            }
        });
        g
    };

    // Games in spec order, a chunk at a time, until the event budget is met. The game that meets it
    // still counts its legal / chosen turns in full; later games are discarded.
    let (mut ev, mut legal, mut chose) = (Vec::new(), 0usize, 0usize);
    let chunk = (threads * 4).max(1);
    'outer: for block in specs.chunks(chunk) {
        for g in run_batch(block, threads, &play).into_iter().flatten() {
            legal += g.legal;
            chose += g.chose;
            ev.extend(g.events);
            if ev.len() >= max_events {
                ev.truncate(max_events);
                break 'outer;
            }
        }
    }

    let stats = |sel: &[&Ev]| {
        let n = sel.len() as f64;
        let d: Vec<f64> = sel.iter().map(|e| e.forced - e.chosen).collect();
        let md = d.iter().sum::<f64>() / n;
        let var = d.iter().map(|x| (x - md) * (x - md)).sum::<f64>() / (n - 1.0).max(1.0);
        (
            100.0 * sel.iter().map(|e| e.chosen).sum::<f64>() / n,
            100.0 * sel.iter().map(|e| e.forced).sum::<f64>() / n,
            100.0 * md,
            100.0 * (var / n).sqrt(),
        )
    };
    println!(
        "# {} / {}  pilot={}  rollouts/branch={}  legal turns {}  pilot chose it {} ({:.1}%)  events {}",
        mon_name,
        move_name,
        pilot,
        seeds,
        legal,
        chose,
        100.0 * chose as f64 / legal.max(1) as f64,
        ev.len()
    );
    let all: Vec<&Ev> = ev.iter().collect();
    let (c, f, d, se) = stats(&all);
    println!("ALL\tn {}\tpilot's choice {:.1}%\tforced {:.1}%\tdelta {:+.1} ± {:.1}", all.len(), c, f, d, se);
    let dims: Vec<&'static str> = ev.first().map(|e| e.keys.iter().map(|k| k.0).collect()).unwrap_or_default();
    for dim in dims {
        let mut by: BTreeMap<String, Vec<&Ev>> = BTreeMap::new();
        for e in &ev {
            if let Some((_, v)) = e.keys.iter().find(|k| k.0 == dim) {
                by.entry(v.clone()).or_default().push(e);
            }
        }
        println!("-- by {dim}");
        for (k, sel) in &by {
            if sel.len() < 8 {
                continue;
            }
            let (c, f, d, se) = stats(sel);
            println!("  {:<18} n {:>4}  pilot {:>5.1}%  forced {:>5.1}%  delta {:+6.1} ± {:.1}", k, sel.len(), c, f, d, se);
        }
    }
}
