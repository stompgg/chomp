//! Trajectory novelty of one singles bot against Hell, on paired games.
//!
//! Every draft is played by the candidate, by the baseline (Hell, `search-shipped`) and by the
//! baseline again on different game salts (`floor`), each in both seats, with the pilots peeking.
//! The floor run is the noise level of every distance below: Hell against itself on the same teams.
//!
//! Metrics, all over the pilot's seat:
//! * **Lines**: total-variation distance between the distributions of the pilot's consecutive
//!   free-action pairs (move name / switch / rest, within a game). Which two-move sequences it
//!   plays that Hell does not.
//! * **States**: total-variation distance between the distributions of abstract board states at the
//!   pilot's free decisions: non-default global effects (fields), own active boosted, own and
//!   opposing active status, own active's effects acquired after it first came in (charges, traps).
//!   Which boards it steers into that Hell does not reach.
//! * **Rich**: mean number of engineered board features per free decision (a field up, own active
//!   boosted, opposing active statused, an acquired own effect), and the share of the damage the
//!   pilot's side dealt on turns that began on such a board (value realised through set-ups).
//! * **Drama**: lead changes per game (sign flips of own minus opposing summed HP fraction) and turns.
//! * **Kit**: distinct moves the pilot used per game.
//! Excess = candidate distance minus the floor distance. Novelty = excess lines + excess states.
//!
//!   trajlab --cand clockwork --team set:clockwork --games 300
//!   trajlab --cand heuristic --games 300            # Hard, for calibration

use std::collections::{BTreeSet, HashMap};
use std::path::PathBuf;

use chomp_engine::Engine;
use chomp_rt::{Address, B256, U256};
use chomp_strategies::arena::{build_specs_full, fixed_team, role_team, seat_fixed_team, FixedTeam};
use chomp_strategies::bots;
use chomp_strategies::evaluator::stat_sat_score;
use chomp_strategies::game::{play_game_hooked, run_batch_indexed, GameSpec};
use chomp_strategies::jsrng::derive;
use chomp_strategies::plans::{Lanes, PERSONAS};
use chomp_strategies::roster::{self, load_roster};
use chomp_strategies::sim::{Field, Sim};
use chomp_strategies::view::{active_mon_indices, capture_view, move_slot, Seat, NO_OP_INDEX, SWITCH_MOVE_INDEX};

fn arg(args: &[String], flag: &str) -> Option<String> {
    args.iter().position(|a| a == flag).and_then(|i| args.get(i + 1)).cloned()
}

const OBS: Seat = Seat { cpu: 1 };
const FLOOR_SALT: u32 = 0x00f1_0012;

/// One game's trajectory from the pilot's seat.
#[derive(Default)]
struct Traj {
    pairs: Vec<(&'static str, &'static str)>,
    states: Vec<String>,
    rich_sum: u64,
    free: u64,
    dmg_rich: i64,
    dmg_all: i64,
    lead_changes: u64,
    turns: u64,
    kit: usize,
}

fn status(sim: &mut Sim, bk: B256, phys: usize, mon: usize) -> u8 {
    u64::try_from(Engine::getMonStatusClass(&mut sim.world, bk, U256::from(phys as u64), U256::from(mon as u64))).unwrap_or(0) as u8
}

fn names(sim: &mut Sim, bk: B256, target: u64, mon: u64, rev: &HashMap<Address, String>) -> BTreeSet<String> {
    let (effs, _) = Engine::getEffects(&mut sim.world, bk, U256::from(target), U256::from(mon));
    effs.iter().filter_map(|e| rev.get(&e.effect).cloned()).filter(|n| !n.ends_with("Status")).collect()
}

fn play(spec: &GameSpec, seat: usize, book: &HashMap<String, Address>, rev: &HashMap<Address, String>) -> (Option<u8>, Traj) {
    let mut tr = Traj::default();
    let vp = seat as u8; // OBS view: virtual index == physical index
    let opp_phys = 1 - seat;
    let mut base_fields: Option<BTreeSet<String>> = None;
    let mut first_effects: HashMap<usize, BTreeSet<String>> = HashMap::new();
    let mut prev_token: Option<&'static str> = None;
    let mut prev_hp: Option<(i64, i64, bool)> = None; // (own sum, opposing sum, turn began rich)
    let mut prev_adv = 0i32;
    let mut used: BTreeSet<&'static str> = BTreeSet::new();
    let cseat = Seat { cpu: seat as u8 };
    let out = play_game_hooked(spec, book, false, |sim, t, moves, _| {
        let bk = sim.battle_key;
        tr.turns += 1;
        let view = capture_view(sim, cseat, bk);
        let (own_sum, opp_sum): (i64, i64) =
            (view.p1.iter().map(|m| m.hp.max(0)).sum(), view.p0.iter().map(|m| m.hp.max(0)).sum());
        let frac = |ms: &[chomp_strategies::view::MonSnap]| -> f64 { ms.iter().map(|m| m.hp.max(0) as f64 / m.max_hp.max(1) as f64).sum() };
        let adv = frac(&view.p1) - frac(&view.p0);
        let sign = if adv > 0.05 { 1 } else if adv < -0.05 { -1 } else { 0 };
        if sign != 0 {
            if prev_adv != 0 && sign != prev_adv {
                tr.lead_changes += 1;
            }
            prev_adv = sign;
        }
        if let Some((o0, p0, rich)) = prev_hp.take() {
            let dealt = (p0 - opp_sum).max(0);
            tr.dmg_all += dealt;
            if rich {
                tr.dmg_rich += dealt;
            }
            let _ = o0;
        }
        let (a0, a1) = active_mon_indices(sim, OBS, bk);
        let (me, opp) = if seat == 0 { (a0, a1) } else { (a1, a0) };
        let fields_now = names(sim, bk, 2, 2, rev);
        let base = base_fields.get_or_insert_with(|| fields_now.clone()).clone();
        let fields: Vec<String> = fields_now.difference(&base).cloned().collect();
        let mine = names(sim, bk, seat as u64, me as u64, rev);
        let first = first_effects.entry(me).or_insert_with(|| mine.clone()).clone();
        let acquired: Vec<String> = mine.difference(&first).cloned().collect();
        let boosted = stat_sat_score(sim, OBS, bk, vp, me) > 0.05;
        let own_st = status(sim, bk, seat, me);
        let opp_st = status(sim, bk, opp_phys, opp);
        let opp_statused = opp_st != 0 && opp_st != 6;
        let rich = (!fields.is_empty()) as u64 + boosted as u64 + opp_statused as u64 + (!acquired.is_empty()) as u64;
        prev_hp = Some((own_sum, opp_sum, rich > 0));
        let flag = Engine::getBattleContext(&mut sim.world, bk).playerSwitchForTurnFlag;
        let Some(mv) = moves[seat] else { return };
        if flag != 2 || t == 0 {
            return;
        }
        let token: &'static str = match mv.move_index {
            SWITCH_MOVE_INDEX => "switch",
            NO_OP_INDEX => "rest",
            i => move_slot(sim, OBS, bk, vp, me, i as usize).and_then(roster::move_name_of).unwrap_or("?"),
        };
        if mv.move_index < 4 {
            used.insert(token);
        }
        if let Some(p) = prev_token {
            tr.pairs.push((p, token));
        }
        prev_token = Some(token);
        tr.free += 1;
        tr.rich_sum += rich;
        tr.states.push(format!(
            "F[{}] boost={} st={}/{} acq[{}]",
            fields.join(","),
            boosted as u8,
            own_st,
            opp_st,
            acquired.join(",")
        ));
    });
    tr.kit = used.len();
    (out.winner_seat, tr)
}

#[derive(Default)]
struct Agg {
    pairs: HashMap<(&'static str, &'static str), u64>,
    states: HashMap<String, u64>,
    rich_sum: u64,
    free: u64,
    dmg_rich: i64,
    dmg_all: i64,
    lead: Vec<f64>,
    turns: Vec<f64>,
    kit: Vec<f64>,
    wins: Vec<f64>,
}

impl Agg {
    fn add(&mut self, t: &Traj, score: f64) {
        for p in &t.pairs {
            *self.pairs.entry(*p).or_default() += 1;
        }
        for s in &t.states {
            *self.states.entry(s.clone()).or_default() += 1;
        }
        self.rich_sum += t.rich_sum;
        self.free += t.free;
        self.dmg_rich += t.dmg_rich;
        self.dmg_all += t.dmg_all;
        self.lead.push(t.lead_changes as f64);
        self.turns.push(t.turns as f64);
        self.kit.push(t.kit as f64);
        self.wins.push(score);
    }
}

fn tv<K: std::hash::Hash + Eq + Clone>(a: &HashMap<K, u64>, b: &HashMap<K, u64>) -> f64 {
    let (na, nb) = (a.values().sum::<u64>().max(1) as f64, b.values().sum::<u64>().max(1) as f64);
    let mut keys: Vec<&K> = a.keys().collect();
    keys.extend(b.keys().filter(|k| !a.contains_key(*k)));
    0.5 * keys.iter().map(|k| (*a.get(*k).unwrap_or(&0) as f64 / na - *b.get(*k).unwrap_or(&0) as f64 / nb).abs()).sum::<f64>()
}

/// The keys the candidate over-plays most against the baseline: (key, per-100 candidate, per-100 base).
fn over<K: std::hash::Hash + Eq + Clone + std::fmt::Debug>(a: &HashMap<K, u64>, b: &HashMap<K, u64>, n: usize) -> Vec<(K, f64, f64)> {
    let (na, nb) = (a.values().sum::<u64>().max(1) as f64, b.values().sum::<u64>().max(1) as f64);
    let mut v: Vec<(K, f64, f64)> = a
        .iter()
        .map(|(k, &c)| (k.clone(), 100.0 * c as f64 / na, 100.0 * *b.get(k).unwrap_or(&0) as f64 / nb))
        .collect();
    v.sort_by(|x, y| (y.1 - y.2).total_cmp(&(x.1 - x.2)));
    v.truncate(n);
    v
}

fn mean_ci(v: &[f64]) -> (f64, f64) {
    let n = v.len().max(1) as f64;
    let m = v.iter().sum::<f64>() / n;
    let var = v.iter().map(|x| (x - m).powi(2)).sum::<f64>() / (n - 1.0).max(1.0);
    (m, 1.96 * (var / n).sqrt())
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let drafts = arg(&args, "--games").and_then(|v| v.parse().ok()).unwrap_or(300usize);
    let wseed = arg(&args, "--seed").and_then(|v| v.parse().ok()).unwrap_or(0xbeefcafe_u32);
    let threads = arg(&args, "--threads").and_then(|v| v.parse().ok()).unwrap_or(4usize);
    let cand = bots::parse(&arg(&args, "--cand").expect("--cand")).expect("unknown --cand");
    let base = bots::parse(&arg(&args, "--base").unwrap_or("search-shipped".into())).expect("unknown --base");
    let opps = arg(&args, "--opps").unwrap_or_else(|| "search-shipped,nopeek-wc,greedy,heuristic".into());
    let team_arg = arg(&args, "--team");
    let root = std::env::var("CHOMP_ROOT").map(PathBuf::from).unwrap_or_else(|_| PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../.."));
    let roster = load_roster(&root);
    let book = roster::address_book();
    let rev: HashMap<Address, String> = book.iter().map(|(n, a)| (*a, n.clone())).collect();

    let set_for = team_arg.as_deref().and_then(|t| t.strip_prefix("set:")).map(|n| {
        PERSONAS.iter().find(|(_, pn)| *pn == n).unwrap_or_else(|| panic!("unknown persona {n}")).0
    });
    let teams: Option<Vec<FixedTeam>> = match (set_for, team_arg.as_deref()) {
        (Some(p), _) => {
            let score = |t: &[Lanes]| p.support(t, false).len();
            Some(
                (0..drafts)
                    .map(|d| {
                        (0..10_000u32)
                            .find_map(|k| role_team(&roster, &mut derive(wseed ^ 0x5e75, (d as u32) * 10_000 + k), &score))
                            .expect("set: no role-filling team")
                    })
                    .collect(),
            )
        }
        (None, Some(t)) if t != "drafted" => Some(vec![fixed_team(&roster, t); drafts]),
        _ => None,
    };
    println!(
        "# trajlab cand={cand} base={base} drafts={drafts} per opponent, team {}, pilots peek, seat-swapped; floor = base on other game salts",
        team_arg.as_deref().unwrap_or("drafted")
    );
    let pilots = [cand, base, base]; // candidate, baseline, floor
    let mut agg: [Agg; 3] = Default::default();
    let mut win_rows = Vec::new();
    for o in opps.split(',') {
        let opp = bots::parse(o).expect("unknown opponent");
        let (templates, _) = build_specs_full(&roster, drafts, wseed, 10_000, &[(cand, opp)], false, Field::None);
        let mut jobs = Vec::new();
        let mut meta = Vec::new(); // (draft, pilot, seat)
        for (d, tpl) in templates.iter().enumerate() {
            for (pi, &p) in pilots.iter().enumerate() {
                for seat in [1usize, 0] {
                    let mut s = tpl.clone();
                    s.peek_seat = Some(seat as u8);
                    if pi == 2 {
                        s.seed ^= FLOOR_SALT;
                    }
                    if let Some(ts) = &teams {
                        seat_fixed_team(&mut s, seat as u8, &ts[d]);
                    }
                    if seat == 1 {
                        (s.p1_strategy, s.p0_strategy) = (p, opp);
                    } else {
                        (s.p0_strategy, s.p1_strategy) = (p, opp);
                    }
                    jobs.push(s);
                    meta.push((d, pi, seat));
                }
            }
        }
        let res = run_batch_indexed(&jobs, threads, |i, s| play(s, meta[i].2, &book, &rev));
        let mut score = [Vec::new(), Vec::new(), Vec::new()];
        for (i, r) in res.into_iter().enumerate() {
            let (_, pi, seat) = meta[i];
            let Ok((w, tr)) = r else { continue };
            let sc = match w {
                Some(s) if s as usize == seat => 1.0,
                Some(_) => 0.0,
                None => 0.5,
            };
            score[pi].push(sc);
            agg[pi].add(&tr, sc);
        }
        let diff: Vec<f64> = score[0].iter().zip(&score[1]).map(|(a, b)| a - b).collect();
        let fdiff: Vec<f64> = score[2].iter().zip(&score[1]).map(|(a, b)| a - b).collect();
        let (dm, dc) = mean_ci(&diff);
        let (fm, fc) = mean_ci(&fdiff);
        win_rows.push((o.to_string(), mean_ci(&score[0]).0, mean_ci(&score[1]).0, dm, dc, fm, fc));
    }
    println!("{:>15} {:>8} {:>8} {:>16} {:>16}", "opponent", "cand", "base", "cand-base", "floor-base");
    let mut mean_diff = 0.0;
    for (o, c, b, dm, dc, fm, fc) in &win_rows {
        println!("{o:>15} {:>7.1}% {:>7.1}% {:>+8.1} ±{:>4.1}pt {:>+8.1} ±{:>4.1}pt", c * 100.0, b * 100.0, dm * 100.0, dc * 100.0, fm * 100.0, fc * 100.0);
        mean_diff += dm * 100.0 / win_rows.len() as f64;
    }
    let [c, b, f] = &agg;
    let (lc, lf) = (tv(&c.pairs, &b.pairs), tv(&f.pairs, &b.pairs));
    let (sc, sf) = (tv(&c.states, &b.states), tv(&f.states, &b.states));
    let rich = |a: &Agg| a.rich_sum as f64 / a.free.max(1) as f64;
    let share = |a: &Agg| a.dmg_rich as f64 / a.dmg_all.max(1) as f64;
    println!("\n# novelty (pilot seat, all games)");
    println!("lines  TV {lc:.3} (floor {lf:.3}, excess {:+.3})", lc - lf);
    println!("states TV {sc:.3} (floor {sf:.3}, excess {:+.3})", sc - sf);
    println!("rich features/decision {:.3} vs base {:.3} (floor {:.3}); damage on engineered boards {:.1}% vs {:.1}% (floor {:.1}%)",
        rich(c), rich(b), rich(f), 100.0 * share(c), 100.0 * share(b), 100.0 * share(f));
    let m = |v: &[f64]| mean_ci(v).0;
    println!("lead changes/game {:.2} vs {:.2} (floor {:.2}); turns/game {:.1} vs {:.1}; distinct moves/game {:.2} vs {:.2}",
        m(&c.lead), m(&b.lead), m(&f.lead), m(&c.turns), m(&b.turns), m(&c.kit), m(&b.kit));
    println!(
        "SUMMARY cand={cand} team={} mean_diff={mean_diff:+.2} novelty={:+.3} lines_excess={:+.3} states_excess={:+.3} rich={:.3}/{:.3} engineered_dmg={:.1}/{:.1} lead={:.2}/{:.2} kit={:.2}/{:.2}",
        team_arg.as_deref().unwrap_or("drafted"), (lc - lf) + (sc - sf), lc - lf, sc - sf, rich(c), rich(b),
        100.0 * share(c), 100.0 * share(b), m(&c.lead), m(&b.lead), m(&c.kit), m(&b.kit)
    );
    println!("\n# lines the candidate over-plays (per 100 move pairs: cand vs base)");
    for ((a, bb), x, y) in over(&c.pairs, &b.pairs, 10) {
        println!("  {a} -> {bb}: {x:.2} vs {y:.2}");
    }
    println!("# board states the candidate over-visits (per 100 free decisions: cand vs base)");
    for (s, x, y) in over(&c.states, &b.states, 10) {
        println!("  {s}: {x:.2} vs {y:.2}");
    }
}
