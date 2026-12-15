//! Candidate probe — scripted 1v1 turns that print both actives' HP / stamina / stat deltas /
//! status after each turn, to confirm a candidate move does what its text says.
//!
//!   CHOMP_ROOT=<root with candidate rows> cargo run --release -p chomp-strategies --bin candprobe -- \
//!     --mon Glob --cand "Halo Smash" [--opp Malalien] [--extra 1]
//!
//! Script: the mon uses the candidate (lane 0) every turn while the opponent rests, sets up
//! (its lane 0), then attacks (its lane 1) twice.

use chomp_engine::Engine;
use chomp_engine::Enums::MonStateIndexName as S;
use chomp_engine::Structs::Mon;
use chomp_rt::{B256, U256};
use chomp_strategies::arena::build_team_mon;
use chomp_strategies::roster::{self, load_roster};
use chomp_strategies::sim::{Field, Sim};
use chomp_strategies::view::{mon_current_hp, mon_current_stamina, mon_max_hp, mon_state, Seat, VCPU, VOPP};
use std::path::PathBuf;

fn arg(args: &[String], flag: &str) -> Option<String> {
    args.iter().position(|a| a == flag).and_then(|i| args.get(i + 1)).cloned()
}

fn line(sim: &mut Sim, vp: u8, mon: usize, label: &str) -> String {
    let obs = Seat { cpu: 1 };
    let bk: B256 = sim.battle_key;
    let side = if vp == VOPP { 0u64 } else { 1u64 };
    let status = Engine::getMonStatusClass(&mut sim.world, bk, U256::from(side), U256::from(mon as u64));
    let (effs, _) = Engine::getEffects(&mut sim.world, bk, U256::from(side), U256::from(mon as u64));
    let book = roster::address_book();
    let names: Vec<String> = effs
        .iter()
        .map(|e| {
            let a = format!("{:?}", e.effect);
            book.iter().find(|(_, v)| format!("{:?}", v) == a).map(|(k, _)| k.clone()).unwrap_or(a)
        })
        .collect();
    format!(
        "{label:>9} hp {:>4}/{:<4} sta {:>2} atk {:+5} def {:+5} spa {:+5} spd {:+5} spe {:+5} status {} fx [{}]",
        mon_current_hp(sim, obs, bk, vp, mon),
        mon_max_hp(sim, obs, bk, vp, mon),
        mon_current_stamina(sim, obs, bk, vp, mon),
        mon_state(sim, obs, bk, vp, mon, S::Attack),
        mon_state(sim, obs, bk, vp, mon, S::Defense),
        mon_state(sim, obs, bk, vp, mon, S::SpecialAttack),
        mon_state(sim, obs, bk, vp, mon, S::SpecialDefense),
        mon_state(sim, obs, bk, vp, mon, S::Speed),
        status,
        names.join(",")
    )
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let mon_name = arg(&args, "--mon").expect("--mon");
    let cand = arg(&args, "--cand").expect("--cand");
    let opp_name = arg(&args, "--opp").unwrap_or_else(|| "Aurox".to_string());
    let setup: u8 = arg(&args, "--setup").map(|v| v.parse().unwrap()).unwrap_or(2);
    let attack: u8 = arg(&args, "--attack").map(|v| v.parse().unwrap()).unwrap_or(0);
    let extra: u16 = arg(&args, "--extra").map(|v| v.parse().unwrap()).unwrap_or(0);
    let chomp_root = std::env::var("CHOMP_ROOT").map(PathBuf::from).expect("CHOMP_ROOT");
    let roster = load_roster(&chomp_root);
    let book = roster::address_book();
    let by_name = |n: &str| roster.mons.iter().find(|m| m.name == n).unwrap_or_else(|| panic!("no mon {n}"));
    let m = by_name(&mon_name);
    let cm = m.catalog.iter().find(|c| c.name == cand).expect("candidate not in catalog");
    let mut kit: Mon = build_team_mon(m);
    kit.moves[0] = cm.word;
    let fillers: Vec<Mon> = ["Sofabbi", "Inutia", "Malalien"]
        .iter()
        .filter(|n| **n != mon_name && **n != opp_name)
        .take(2)
        .map(|n| build_team_mon(by_name(n)))
        .collect();
    let opp = build_team_mon(by_name(&opp_name));
    let opp_fill: Vec<Mon> =
        ["Embursa", "Gorillax", "Volthare"].iter().map(|n| build_team_mon(by_name(n))).collect();
    let p0 = vec![kit, build_team_mon(by_name("Xmon")), fillers[0].clone(), fillers[1].clone()];
    let p1 = vec![opp, opp_fill[0].clone(), opp_fill[1].clone(), opp_fill[2].clone()];
    let mut sim = Sim::new_with_field(4, p0, p1, vec![], vec![], &book, Field::None);

    sim.execute_turn(125, 11, 0, 125, 22, 0);
    println!("{} [{}] vs {}", mon_name, cand, opp_name);
    println!("{}", line(&mut sim, VOPP, 0, "start"));
    println!("{}", line(&mut sim, VCPU, 0, "opp"));
    let script: [(u8, &str); 5] = [(126, "opp rests"), (setup, "opp setup"), (attack, "opp attack"), (attack, "opp attack"), (126, "opp rests")];
    for (i, (opp_mv, what)) in script.iter().enumerate() {
        if sim.winner_index() != 2 {
            println!("game over");
            break;
        }
        sim.execute_turn(0, 1000 + i as u128, extra, *opp_mv, 2000 + i as u128, 0);
        let bk_now = sim.battle_key;
        let (a0, a1) = chomp_strategies::view::active_mon_indices(&mut sim, Seat { cpu: 1 }, bk_now);
        println!("-- turn {} (cand vs {what}) actives p0={a0} p1={a1}", i + 1);
        println!("{}", line(&mut sim, VOPP, 0, &mon_name[..mon_name.len().min(9)]));
        println!("{}", line(&mut sim, VCPU, 0, &opp_name[..opp_name.len().min(9)]));
    }
}
