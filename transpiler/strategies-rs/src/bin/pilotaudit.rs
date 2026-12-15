//! Pilot audit — finds actions a bot takes that do nothing.
//!
//! For every regular move (lanes 0-3) a pilot picks, the turn is replayed on two forks with the
//! same opponent move and salts: once with the chosen move, once with the mover resting instead.
//! If the two resulting states match on everything except the mover's own stamina (see
//! `audit::signature`), the move was WASTED: it achieved nothing resting would not have. A waste is
//! COSTLY when resting would also have ended the turn with more stamina (regen caps at max, so a
//! cheap no-op near full stamina is free).
//!
//!   CHOMP_ROOT=../.. ./target/release/pilotaudit --games 2000 --pilot search-shipped

use std::collections::BTreeMap;
use std::ops::AddAssign;
use std::path::PathBuf;

use chomp_engine::Engine;
use chomp_rt::{B256, U256};
use chomp_strategies::arena::build_specs_with;
use chomp_strategies::audit::signature;
use chomp_strategies::bots;
use chomp_strategies::game::{play_game_hooked, run_batch, BotName};
use chomp_strategies::roster::{self, load_roster};
use chomp_strategies::sim::HypoMove;
use chomp_strategies::study::{seat_pilot, HellCfg, Pilot};
use chomp_strategies::view::{
    active_mon_indices, ko_bitmap, mon_current_stamina, mon_skip_turn, move_slot, slot_is_damaging, Seat,
    NO_OP_INDEX, SWITCH_MOVE_INDEX, VCPU, VOPP,
};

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

const OBS: Seat = Seat { cpu: 1 };
const SLEEP_CLASS: u64 = 3;
const ZAP_CLASS: u64 = 5;

/// One move's uses and wasted uses, the latter split by cause.
#[derive(Default)]
struct MoveTally {
    uses: u64,
    wasted: u64,
    skipped: u64,     // turn skipped (sleep / zap / skip flag)
    died: u64,        // mover KO'd before it could matter
    dmg_noop: u64,    // damaging move that changed nothing (miss / immunity)
    status_noop: u64, // non-damaging move that changed nothing (pilot error)
    costly: u64,      // ... of which resting would have kept more stamina
}

impl AddAssign<&MoveTally> for MoveTally {
    fn add_assign(&mut self, o: &MoveTally) {
        self.uses += o.uses;
        self.wasted += o.wasted;
        self.skipped += o.skipped;
        self.died += o.died;
        self.dmg_noop += o.dmg_noop;
        self.status_noop += o.status_noop;
        self.costly += o.costly;
    }
}

#[derive(Default)]
struct MonTally {
    turns: u64,
    rests: u64,
    rests_full: u64,
    switches: u64,
    moves: BTreeMap<u8, MoveTally>,
}

impl AddAssign<&MonTally> for MonTally {
    fn add_assign(&mut self, o: &MonTally) {
        self.turns += o.turns;
        self.rests += o.rests;
        self.rests_full += o.rests_full;
        self.switches += o.switches;
        for (lane, mt) in &o.moves {
            *self.moves.entry(*lane).or_default() += mt;
        }
    }
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let games = arg_u(&args, "--games", 2000) as usize;
    let wseed = arg_u(&args, "--seed", 0xbeefcafe) as u32;
    let seed_base = arg_u(&args, "--seed-base", 10_000) as u32;
    let threads =
        arg_u(&args, "--threads", std::thread::available_parallelism().map(|n| n.get() as u64).unwrap_or(4))
            as usize;
    let pilot_arg = arg(&args, "--pilot").unwrap_or_else(|| bots::SEARCH_SHIPPED.to_string());
    let pilot: BotName = bots::NAMES.iter().copied().find(|n| *n == pilot_arg).expect("--pilot");

    let chomp_root = std::env::var("CHOMP_ROOT").map(PathBuf::from).unwrap_or_else(|_| {
        PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("..").join("..").join("..")
    });
    let roster = load_roster(&chomp_root);
    let book = roster::address_book();
    let (mut specs, _) = build_specs_with(&roster, games, wseed, seed_base, &[(pilot, pilot)]);
    // `--cfg "<HellCfg tokens>"`: pilot both seats with an edited shipped search instead of `--pilot`
    // (e.g. `--cfg "dv=0"`), so search-shape A/Bs audit the same drafts.
    let cfg = arg(&args, "--cfg").map(|c| HellCfg::parse(&c));
    if let Some(c) = &cfg {
        for spec in specs.iter_mut() {
            seat_pilot(spec, 0, &Pilot::Hell(*c));
            seat_pilot(spec, 1, &Pilot::Hell(*c));
        }
    }

    let results = run_batch(&specs, threads, |spec| {
        let mut out: BTreeMap<u32, MonTally> = BTreeMap::new();
        play_game_hooked(spec, &book, false, |sim, _t, moves, salts| {
            let bk: B256 = sim.battle_key;
            let (a0, a1) = active_mon_indices(sim, OBS, bk);
            for side in 0..2usize {
                let Some(mv) = moves[side] else { continue };
                let (active, ids, vp) = if side == 0 { (a0, &spec.p0_ids, VOPP) } else { (a1, &spec.p1_ids, VCPU) };
                let Some(&id) = ids.get(active) else { continue };
                let t = out.entry(id).or_default();
                t.turns += 1;
                if mv.move_index == SWITCH_MOVE_INDEX {
                    t.switches += 1;
                    continue;
                }
                if mv.move_index >= 4 {
                    t.rests += 1;
                    let max = roster.mon_by_id(id).map(|m| m.stats.stamina as i64).unwrap_or(5);
                    if mon_current_stamina(sim, OBS, bk, vp, active) >= max {
                        t.rests_full += 1;
                    }
                    continue;
                }

                // Replay the turn with the chosen move and with rest; same opponent move and salts.
                let opp = moves[1 - side]
                    .map(|o| HypoMove { move_index: o.move_index, salt: salts[1 - side], extra_data: o.extra_data });
                let fork = |sim: &mut chomp_strategies::sim::Sim, move_index: u8, extra_data: u16| {
                    let mut m = [None, None];
                    m[side] = Some(HypoMove { move_index, salt: salts[side], extra_data });
                    m[1 - side] = opp;
                    sim.apply_hypothetical(m[0], m[1])
                };
                let skip = Some((vp, active));
                let fa = fork(sim, mv.move_index, mv.extra_data);
                let (sig_chosen, sta_chosen) = (signature(sim, fa, skip), mon_current_stamina(sim, OBS, fa, vp, active));
                let died = ko_bitmap(sim, OBS, fa, vp) & (1u32 << active) != 0;
                sim.dispose_fork(fa);
                let fb = fork(sim, NO_OP_INDEX, 0);
                let (sig_rest, sta_rest) = (signature(sim, fb, skip), mon_current_stamina(sim, OBS, fb, vp, active));
                sim.dispose_fork(fb);

                let e = t.moves.entry(mv.move_index).or_default();
                e.uses += 1;
                if sig_chosen != sig_rest {
                    continue;
                }
                e.wasted += 1;
                let status = u64::try_from(Engine::getMonStatusClass(
                    &mut sim.world,
                    bk,
                    U256::from(side as u64),
                    U256::from(active as u64),
                ))
                .unwrap_or(0);
                if mon_skip_turn(sim, OBS, bk, vp, active) || status == SLEEP_CLASS || status == ZAP_CLASS {
                    e.skipped += 1;
                } else if died {
                    e.died += 1;
                } else if move_slot(sim, OBS, bk, vp, active, mv.move_index as usize)
                    .map(|w| slot_is_damaging(sim, bk, w))
                    .unwrap_or(false)
                {
                    e.dmg_noop += 1;
                } else {
                    e.status_noop += 1;
                    if sta_rest > sta_chosen {
                        e.costly += 1;
                    }
                }
            }
        });
        out
    });

    let mut merged: BTreeMap<u32, MonTally> = BTreeMap::new();
    let mut errors = 0usize;
    for r in &results {
        match r {
            Ok(game) => {
                for (id, t) in game {
                    *merged.entry(*id).or_default() += t;
                }
            }
            Err(_) => errors += 1,
        }
    }

    let label = match &cfg {
        Some(_) => format!("cfg({})", arg(&args, "--cfg").unwrap_or_default()),
        None => pilot.to_string(),
    };
    println!("# pilot={} games={} seed={:#x} errors={}", label, games, wseed, errors);
    let mut all = MoveTally::default();
    let mut turns = 0u64;
    for t in merged.values() {
        turns += t.turns;
        for mt in t.moves.values() {
            all += mt;
        }
    }
    println!(
        "# total: turns={} move_uses={} status_noop={} ({:.2}% of uses) costly={} ({:.2}% of uses)",
        turns,
        all.uses,
        all.status_noop,
        100.0 * all.status_noop as f64 / all.uses.max(1) as f64,
        all.costly,
        100.0 * all.costly as f64 / all.uses.max(1) as f64
    );
    println!("mon\tmove\tuse%\twasted%\tskipped%\tdied%\tdmg_noop%\tstatus_noop%\tcostly%\t(% of uses)");
    for (id, t) in &merged {
        let name = roster.mon_name(*id);
        let of_turns = |x: u64| 100.0 * x as f64 / t.turns.max(1) as f64;
        for (lane, mt) in &t.moves {
            let of_uses = |x: u64| 100.0 * x as f64 / mt.uses.max(1) as f64;
            println!(
                "{}\t{}\t{:.1}\t{:.1}\t{:.1}\t{:.1}\t{:.1}\t{:.1}\t{:.1}",
                name,
                roster.move_name(*id, *lane),
                of_turns(mt.uses),
                of_uses(mt.wasted),
                of_uses(mt.skipped),
                of_uses(mt.died),
                of_uses(mt.dmg_noop),
                of_uses(mt.status_noop),
                of_uses(mt.costly)
            );
        }
        println!(
            "{}\t(rest)\t{:.1}\tfull-stamina rests {:.1}% of rests",
            name,
            of_turns(t.rests),
            100.0 * t.rests_full as f64 / t.rests.max(1) as f64
        );
        println!("{}\t(switch)\t{:.1}", name, of_turns(t.switches));
    }
}
