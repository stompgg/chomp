//! Trajectory novelty of one singles bot against Hell, on paired games.
//!
//! Every draft is played by the candidate, by the baseline (Hell, `search-shipped`) and by the
//! baseline again on different game salts (`floor`), each in both seats, with the pilots peeking.
//! The candidate plays on its own salts too, so the three runs are independent (the win difference
//! is noisier than humanlab's shared-salt pairing; use humanlab for strength).
//! The floor is Hell against itself on the same teams: every number below is reported next to it,
//! and the distances as candidate minus floor ("excess"). Significance: distances get a permutation
//! null (candidate and floor games exchanged per (opponent, draft) unit: no duplicated games, same
//! sample size); means get a 90% paired bootstrap over units. A persona is distinct when at least one
//! family (boards, board breadth, combos, combo breadth, payoff swing, payoff hits) is significant AND
//! clears a practical minimum (`MIN_*`); otherwise the verdict is VETO(similar-to-Hell).
//!
//! What the player should feel is "it was setting up for THIS" or "I haven't seen that combo", so
//! the metrics weigh board states and multi-turn payoffs over repeated move sequences:
//!
//! * **Board novelty** (states): total-variation distance between the distributions of abstract
//!   board states at the pilot's free decisions and Hell's. A state is: non-default global effects
//!   (fields), own active boosted, own / opposing active status, statused opposing mons (0/1/2+),
//!   opposing active boosted, own active's effects acquired after it came in (charges, traps).
//! * **Board breadth**: distinct "signature" boards a game reaches, where a signature board is one
//!   the pilot visits at least 5x as often as Hell (Laplace-smoothed) with at least 20 visits in
//!   all. Counts variety, not repetition of one line.
//! * **Set-up payoff**: after each own non-damaging move (an investment: set-up, status, field,
//!   charge, trap), the HP swing over the next 5 turns (a 4-turn Chronoffense charge included) (opposing summed HP fraction lost minus own),
//!   and the investments per game followed within 5 turns by a big hit (an opposing mon losing 40%
//!   of its max HP in one turn, or a KO).
//! * **Combos** (lines): the same distance and breadth over consecutive own free-action pairs.
//! * **Concentration**: share of the board distance carried by the 10 most over-visited states
//!   (diagnostic: high = one repeated pattern).
//! * **Arc**: own minus opposing summed HP fraction at turns 3, 6, 9, 12 and 15 (a finished game
//!   holds its final value), against Hell's: a CPU that ramps trails early and leads late. Also the
//!   investments made in the first 10 turns.
//! * Context: engineered features per decision, lead changes, turns, distinct moves per game.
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
use chomp_strategies::view::{
    active_mon_indices, capture_view, move_slot, slot_is_damaging, MonSnap, Seat, NO_OP_INDEX, SWITCH_MOVE_INDEX,
};

fn arg(args: &[String], flag: &str) -> Option<String> {
    args.iter().position(|a| a == flag).and_then(|i| args.get(i + 1)).cloned()
}

const OBS: Seat = Seat { cpu: 1 };
const FLOOR_SALT: u32 = 0x00f1_0012;
/// The candidate also plays on its own game salts: all three runs are independent, so under "the
/// candidate is just Hell" the candidate and floor labels are exchangeable (with shared salts a
/// near-Hell candidate would replay Hell's games and look closer to Hell than Hell is to itself).
const CAND_SALT: u32 = 0x0ca2_d1d0;
const PAYOFF_TURNS: usize = 5;
const BIG_HIT: f64 = 0.4;
const SIG_RATIO: f64 = 5.0;
const SIG_MIN: u64 = 20;
const BOOT: usize = 60;
const ARC: [usize; 5] = [3, 6, 9, 12, 15];
/// Practical minimums for a novelty family to count (on top of significance).
const MIN_BOARD: f64 = 0.03;
const MIN_COMBO: f64 = 0.03;
const MIN_BREADTH: f64 = 0.25;
const MIN_SWING: f64 = 0.02;
const MIN_PAYOFFS: f64 = 0.25;

type Pair = (&'static str, &'static str);

/// One game's trajectory from the pilot's seat.
#[derive(Default)]
struct Traj {
    pairs: Vec<Pair>,
    states: Vec<String>,
    rich_sum: u64,
    free: u64,
    /// Per turn start: (own summed HP fraction, opposing summed HP fraction, opposing per-mon fractions).
    hp: Vec<(f64, f64, Vec<f64>)>,
    /// Turn indices (into `hp`) of own investments.
    invest: Vec<usize>,
    won: bool,
    lead_changes: u64,
    kit: usize,
}

/// Per-game summary, the bootstrap unit's ingredients.
#[derive(Default, Clone)]
struct Game {
    pairs: HashMap<Pair, u64>,
    states: HashMap<String, u64>,
    state_set: BTreeSet<String>,
    pair_set: BTreeSet<Pair>,
    invest: f64,
    swing_sum: f64,
    payoffs: f64,
    rich_sum: f64,
    free: f64,
    lead: f64,
    turns: f64,
    kit: f64,
    score: f64,
    arc: [f64; 5],
    early_invest: f64,
}

fn status(sim: &mut Sim, bk: B256, phys: usize, mon: usize) -> u8 {
    u64::try_from(Engine::getMonStatusClass(&mut sim.world, bk, U256::from(phys as u64), U256::from(mon as u64))).unwrap_or(0) as u8
}

fn names(sim: &mut Sim, bk: B256, target: u64, mon: u64, rev: &HashMap<Address, String>) -> BTreeSet<String> {
    let (effs, _) = Engine::getEffects(&mut sim.world, bk, U256::from(target), U256::from(mon));
    effs.iter().filter_map(|e| rev.get(&e.effect).cloned()).filter(|n| !n.ends_with("Status")).collect()
}

fn frac(ms: &[MonSnap]) -> f64 {
    ms.iter().map(|m| m.hp.max(0) as f64 / m.max_hp.max(1) as f64).sum()
}

fn play(spec: &GameSpec, seat: usize, book: &HashMap<String, Address>, rev: &HashMap<Address, String>) -> (Option<u8>, Traj) {
    let mut tr = Traj::default();
    let vp = seat as u8; // OBS view: virtual index == physical index
    let opp_phys = 1 - seat;
    let mut base_fields: Option<BTreeSet<String>> = None;
    let mut first_effects: HashMap<usize, BTreeSet<String>> = HashMap::new();
    let mut prev_token: Option<&'static str> = None;
    let mut prev_adv = 0i32;
    let mut used: BTreeSet<&'static str> = BTreeSet::new();
    let cseat = Seat { cpu: seat as u8 };
    let out = play_game_hooked(spec, book, false, |sim, t, moves, _| {
        let bk = sim.battle_key;
        let view = capture_view(sim, cseat, bk);
        let (own_f, opp_f) = (frac(&view.p1), frac(&view.p0));
        let per: Vec<f64> = view.p0.iter().map(|m| m.hp.max(0) as f64 / m.max_hp.max(1) as f64).collect();
        let opp_statused_n = (0..view.p0.len()).filter(|&m| !view.p0[m].ko && matches!(status(sim, bk, opp_phys, m), 1..=5)).count();
        tr.hp.push((own_f, opp_f, per));
        let adv = own_f - opp_f;
        let sign = if adv > 0.05 { 1 } else if adv < -0.05 { -1 } else { 0 };
        if sign != 0 {
            if prev_adv != 0 && sign != prev_adv {
                tr.lead_changes += 1;
            }
            prev_adv = sign;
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
        let opp_boosted = stat_sat_score(sim, OBS, bk, opp_phys as u8, opp) > 0.05;
        let own_st = status(sim, bk, seat, me);
        let opp_st = status(sim, bk, opp_phys, opp);
        let rich = (!fields.is_empty()) as u64 + boosted as u64 + matches!(opp_st, 1..=5) as u64 + (!acquired.is_empty()) as u64;
        let flag = Engine::getBattleContext(&mut sim.world, bk).playerSwitchForTurnFlag;
        let Some(mv) = moves[seat] else { return };
        if flag != 2 || t == 0 {
            return;
        }
        let (token, damaging): (&'static str, bool) = match mv.move_index {
            SWITCH_MOVE_INDEX => ("switch", false),
            NO_OP_INDEX => ("rest", false),
            i => match move_slot(sim, OBS, bk, vp, me, i as usize) {
                Some(w) => (roster::move_name_of(w).unwrap_or("?"), slot_is_damaging(sim, bk, w)),
                None => ("?", false),
            },
        };
        if mv.move_index < 4 {
            used.insert(token);
            if !damaging {
                tr.invest.push(tr.hp.len() - 1);
            }
        }
        if let Some(p) = prev_token {
            tr.pairs.push((p, token));
        }
        prev_token = Some(token);
        tr.free += 1;
        tr.rich_sum += rich;
        tr.states.push(format!(
            "F[{}] boost={}/{} st={}/{} opp-statused={} acq[{}]",
            fields.join(","),
            boosted as u8,
            opp_boosted as u8,
            own_st,
            opp_st,
            opp_statused_n.min(2),
            acquired.join(",")
        ));
    });
    tr.kit = used.len();
    tr.won = out.winner_seat == Some(seat as u8);
    (out.winner_seat, tr)
}

fn summarize(tr: &Traj, score: f64) -> Game {
    let mut g = Game { score, ..Default::default() };
    for p in &tr.pairs {
        *g.pairs.entry(*p).or_default() += 1;
        g.pair_set.insert(*p);
    }
    for s in &tr.states {
        *g.states.entry(s.clone()).or_default() += 1;
        g.state_set.insert(s.clone());
    }
    let n = tr.hp.len();
    // A big hit on turn j: some opposing mon lost BIG_HIT of its max HP between turn starts j and
    // j+1, or (last turn) the pilot won, i.e. the final turn KO'd the last opposing mon.
    let big = |j: usize| -> bool {
        if j + 1 < n {
            tr.hp[j].2.iter().zip(&tr.hp[j + 1].2).any(|(a, b)| a - b >= BIG_HIT)
        } else {
            tr.won && j + 1 == n
        }
    };
    for &i in &tr.invest {
        let k = (i + PAYOFF_TURNS).min(n - 1);
        g.swing_sum += (tr.hp[i].1 - tr.hp[k].1) - (tr.hp[i].0 - tr.hp[k].0);
        g.payoffs += ((i + 1)..=(i + PAYOFF_TURNS)).any(|j| j < n && big(j)) as u8 as f64;
    }
    g.invest = tr.invest.len() as f64;
    g.early_invest = tr.invest.iter().filter(|&&i| i < 10).count() as f64;
    for (k, &t) in ARC.iter().enumerate() {
        let (o, p, _) = &tr.hp[t.min(n - 1)];
        // A game that ended before turn t holds its result: +1 per side's team won outright.
        g.arc[k] = if t < n { o - p } else if tr.won { tr.hp[0].0 } else { -tr.hp[0].1 };
    }
    g.rich_sum = tr.rich_sum as f64;
    g.free = tr.free as f64;
    g.lead = tr.lead_changes as f64;
    g.turns = n as f64;
    g.kit = tr.kit as f64;
    g
}

/// Pooled counts and per-game means over a set of games.
#[derive(Default)]
struct Pool {
    pairs: HashMap<Pair, u64>,
    states: HashMap<String, u64>,
    games: f64,
    invest: f64,
    swing: f64,
    payoffs: f64,
    rich: f64,
    free: f64,
    lead: f64,
    turns: f64,
    kit: f64,
    score: f64,
    arc: [f64; 5],
    early_invest: f64,
}

fn pool<'a>(games: impl Iterator<Item = &'a Game>) -> Pool {
    let mut p = Pool::default();
    for g in games {
        for (k, v) in &g.pairs {
            *p.pairs.entry(*k).or_default() += v;
        }
        for (k, v) in &g.states {
            *p.states.entry(k.clone()).or_default() += v;
        }
        p.games += 1.0;
        p.invest += g.invest;
        p.swing += g.swing_sum;
        p.payoffs += g.payoffs;
        p.rich += g.rich_sum;
        p.free += g.free;
        p.lead += g.lead;
        p.turns += g.turns;
        p.kit += g.kit;
        p.score += g.score;
        p.early_invest += g.early_invest;
        for k in 0..5 {
            p.arc[k] += g.arc[k];
        }
    }
    p
}

fn tv<K: std::hash::Hash + Eq>(a: &HashMap<K, u64>, b: &HashMap<K, u64>) -> f64 {
    let (na, nb) = (a.values().sum::<u64>().max(1) as f64, b.values().sum::<u64>().max(1) as f64);
    let mut s = 0.0;
    for (k, &c) in a {
        s += (c as f64 / na - *b.get(k).unwrap_or(&0) as f64 / nb).max(0.0);
    }
    s // = TV: the positive part of p - q sums to the total variation
}

/// Keys visited at least SIG_RATIO x as often as in `b` (Laplace-smoothed), with SIG_MIN visits.
fn signature<K: std::hash::Hash + Eq + Clone>(a: &HashMap<K, u64>, b: &HashMap<K, u64>) -> BTreeSet<K>
where
    K: Ord,
{
    let (na, nb) = (a.values().sum::<u64>().max(1) as f64, b.values().sum::<u64>().max(1) as f64);
    a.iter()
        .filter(|(k, &c)| c >= SIG_MIN && (c as f64 / na) >= SIG_RATIO * ((*b.get(*k).unwrap_or(&0) as f64 + 1.0) / nb))
        .map(|(k, _)| k.clone())
        .collect()
}

/// Mean distinct signature keys reached per game.
fn breadth<K: Ord>(games: &[&BTreeSet<K>], sig: &BTreeSet<K>) -> f64 {
    games.iter().map(|s| s.intersection(sig).count() as f64).sum::<f64>() / games.len().max(1) as f64
}

fn concentration<K: std::hash::Hash + Eq>(a: &HashMap<K, u64>, b: &HashMap<K, u64>, top: usize) -> f64 {
    let (na, nb) = (a.values().sum::<u64>().max(1) as f64, b.values().sum::<u64>().max(1) as f64);
    let mut ex: Vec<f64> = a.iter().map(|(k, &c)| (c as f64 / na - *b.get(k).unwrap_or(&0) as f64 / nb).max(0.0)).collect();
    ex.sort_by(|x, y| y.total_cmp(x));
    let tot: f64 = ex.iter().sum();
    if tot <= 0.0 {
        0.0
    } else {
        ex.iter().take(top).sum::<f64>() / tot
    }
}

fn over<K: std::hash::Hash + Eq + Clone>(a: &HashMap<K, u64>, b: &HashMap<K, u64>, n: usize) -> Vec<(K, f64, f64)> {
    let (na, nb) = (a.values().sum::<u64>().max(1) as f64, b.values().sum::<u64>().max(1) as f64);
    let mut v: Vec<(K, f64, f64)> =
        a.iter().map(|(k, &c)| (k.clone(), 100.0 * c as f64 / na, 100.0 * *b.get(k).unwrap_or(&0) as f64 / nb)).collect();
    v.sort_by(|x, y| (y.1 - y.2).total_cmp(&(x.1 - x.2)));
    v.truncate(n);
    v
}

/// The metrics compared on one (resampled) set of units: candidate, base, floor.
struct Row {
    states_x: f64,
    pairs_x: f64,
    breadth_s_x: f64,
    breadth_p_x: f64,
    swing_x: f64,
    payoff_x: f64,
    win: f64,
    arc: [f64; 5],
}

/// The metrics on `units`, with the candidate's and the floor's games exchanged in the units where
/// `swap` holds (the permutation null: under "the candidate is just another Hell replicate" the
/// labels are exchangeable). Signature sets are selected on the same data, so the null includes the
/// selection.
fn row(units: &[usize], swap: &[bool], g: &[Vec<Vec<Game>>; 3]) -> Row {
    let who = |p: usize, u: usize| if p != 1 && swap[u] { 2 - p } else { p };
    let pick = |p: usize| units.iter().flat_map(move |&u| g[who(p, u)][u].iter());
    let (c, b, f) = (pool(pick(0)), pool(pick(1)), pool(pick(2)));
    let (sig_sc, sig_sf) = (&signature(&c.states, &b.states), &signature(&f.states, &b.states));
    let (sig_pc, sig_pf) = (&signature(&c.pairs, &b.pairs), &signature(&f.pairs, &b.pairs));
    let sets = |p: usize| -> (Vec<&BTreeSet<String>>, Vec<&BTreeSet<Pair>>) {
        (pick(p).map(|x| &x.state_set).collect(), pick(p).map(|x| &x.pair_set).collect())
    };
    let ((sc, pc), (sf, pf)) = (sets(0), sets(2));
    let per = |x: f64, d: f64| x / d.max(1.0);
    Row {
        states_x: tv(&c.states, &b.states) - tv(&f.states, &b.states),
        pairs_x: tv(&c.pairs, &b.pairs) - tv(&f.pairs, &b.pairs),
        breadth_s_x: breadth(&sc, sig_sc) - breadth(&sf, sig_sf),
        breadth_p_x: breadth(&pc, sig_pc) - breadth(&pf, sig_pf),
        swing_x: per(c.swing, c.invest) - per(b.swing, b.invest),
        payoff_x: per(c.payoffs, c.games) - per(b.payoffs, b.games),
        win: 100.0 * (per(c.score, c.games) - per(b.score, b.games)),
        arc: std::array::from_fn(|k| per(c.arc[k], c.games) - per(b.arc[k], b.games)),
    }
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
    let team_name = team_arg.as_deref().unwrap_or("drafted");
    println!("# trajlab cand={cand} base={base} drafts={drafts} per opponent, team {team_name}, pilots peek, seat-swapped; floor = base on other game salts");
    let pilots = [cand, base, base]; // candidate, baseline, floor
    // games[pilot][unit] = the unit's games (both seats); a unit is one (opponent, draft).
    let mut games: [Vec<Vec<Game>>; 3] = Default::default();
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
                    } else if pi == 0 {
                        s.seed ^= CAND_SALT;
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
        let base_unit = games[0].len();
        for g in games.iter_mut() {
            g.extend((0..templates.len()).map(|_| Vec::new()));
        }
        let mut score = [Vec::new(), Vec::new(), Vec::new()];
        for (i, r) in res.into_iter().enumerate() {
            let (d, pi, seat) = meta[i];
            let Ok((w, tr)) = r else { continue };
            let sc = match w {
                Some(s) if s as usize == seat => 1.0,
                Some(_) => 0.0,
                None => 0.5,
            };
            score[pi].push(sc);
            games[pi][base_unit + d].push(summarize(&tr, sc));
        }
        let diff: Vec<f64> = score[0].iter().zip(&score[1]).map(|(a, b)| a - b).collect();
        let fdiff: Vec<f64> = score[2].iter().zip(&score[1]).map(|(a, b)| a - b).collect();
        win_rows.push((o.to_string(), mean_ci(&score[0]).0, mean_ci(&score[1]).0, mean_ci(&diff), mean_ci(&fdiff)));
    }
    println!("{:>15} {:>8} {:>8} {:>16} {:>16}", "opponent", "cand", "base", "cand-base", "floor-base");
    for (o, c, b, (dm, dc), (fm, fc)) in &win_rows {
        println!("{o:>15} {:>7.1}% {:>7.1}% {:>+8.1} ±{:>4.1}pt {:>+8.1} ±{:>4.1}pt", c * 100.0, b * 100.0, dm * 100.0, dc * 100.0, fm * 100.0, fc * 100.0);
    }

    let n_units = games[0].len();
    let all: Vec<usize> = (0..n_units).collect();
    let no_swap = vec![false; n_units];
    let point = row(&all, &no_swap, &games);
    let mut rng = derive(wseed, 0xb007);
    // Means (win, swing, payoffs, arc): paired bootstrap over units, unbiased for a mean.
    let boots: Vec<Row> = (0..BOOT)
        .map(|_| row(&(0..n_units).map(|_| (rng.next() * n_units as f64) as usize % n_units).collect::<Vec<_>>(), &no_swap, &games))
        .collect();
    // Distances (boards, combos and their breadth): permutation null, candidate and floor games
    // exchanged per unit; no duplicated games, same sample size.
    let perms: Vec<Row> =
        (0..BOOT).map(|_| row(&all, &(0..n_units).map(|_| rng.next() < 0.5).collect::<Vec<_>>(), &games)).collect();
    let ci = |f: &dyn Fn(&Row) -> f64| -> (f64, f64) {
        let mut v: Vec<f64> = boots.iter().map(f).collect();
        v.sort_by(|a, b| a.total_cmp(b));
        (v[(0.05 * BOOT as f64) as usize], v[((0.95 * BOOT as f64) as usize).min(BOOT - 1)])
    };
    // (null 95th percentile, one-sided p) of a distance.
    let null = |v: f64, f: &dyn Fn(&Row) -> f64| -> (f64, f64) {
        let mut n: Vec<f64> = perms.iter().map(f).collect();
        n.sort_by(|a, b| a.total_cmp(b));
        let p = (1 + n.iter().filter(|&&x| x >= v).count()) as f64 / (1 + n.len()) as f64;
        (n[((0.95 * BOOT as f64) as usize).min(BOOT - 1)], p)
    };
    let show = |name: &str, v: f64, f: &dyn Fn(&Row) -> f64| {
        let (lo, hi) = ci(f);
        println!("{name:<34} {v:>+8.3}   90% [{lo:+.3}, {hi:+.3}]");
    };
    let show_d = |name: &str, v: f64, f: &dyn Fn(&Row) -> f64| {
        let (q, p) = null(v, f);
        println!("{name:<34} {v:>+8.3}   null 95% {q:+.3}, p={p:.3}");
    };
    let pk = |p: usize| pool(all.iter().flat_map(|&u| games[p][u].iter()));
    let (c, b, f) = (pk(0), pk(1), pk(2));
    println!("\n# distances: excess over the floor (candidate vs Hell minus Hell-on-other-salts vs Hell), permutation null");
    show_d("board novelty (states TV)", point.states_x, &|r| r.states_x);
    show_d("board breadth (signature/game)", point.breadth_s_x, &|r| r.breadth_s_x);
    show_d("combo novelty (pairs TV)", point.pairs_x, &|r| r.pairs_x);
    show_d("combo breadth (signature/game)", point.breadth_p_x, &|r| r.breadth_p_x);
    println!("# means: candidate minus Hell, 90% paired bootstrap");
    show("win diff vs Hell (points)", point.win, &|r| r.win);
    show("set-up swing (HP frac/investment)", point.swing_x, &|r| r.swing_x);
    show("set-up payoffs (big hits/game)", point.payoff_x, &|r| r.payoff_x);
    for (k, t) in ARC.iter().enumerate() {
        show(&format!("arc: HP advantage vs Hell at turn {t}"), point.arc[k], &|r| r.arc[k]);
    }
    let per = |x: f64, d: f64| x / d.max(1.0);
    println!("\n# raw (cand / base / floor)");
    println!("investments in the first 10 turns/game {:.2}/{:.2}/{:.2}", per(c.early_invest, c.games), per(b.early_invest, b.games), per(f.early_invest, f.games));
    println!(
        "investments/game {:.2}/{:.2}/{:.2}; swing per investment {:+.3}/{:+.3}/{:+.3}; set-up payoffs/game {:.2}/{:.2}/{:.2}",
        per(c.invest, c.games), per(b.invest, b.games), per(f.invest, f.games),
        per(c.swing, c.invest), per(b.swing, b.invest), per(f.swing, f.invest),
        per(c.payoffs, c.games), per(b.payoffs, b.games), per(f.payoffs, f.games)
    );
    let (sig_s, sig_p) = (signature(&c.states, &b.states), signature(&c.pairs, &b.pairs));
    println!(
        "signature boards {} (floor {}), signature combos {} (floor {}); board concentration top-10 {:.0}% (floor {:.0}%)",
        sig_s.len(), signature(&f.states, &b.states).len(), sig_p.len(), signature(&f.pairs, &b.pairs).len(),
        100.0 * concentration(&c.states, &b.states, 10), 100.0 * concentration(&f.states, &b.states, 10)
    );
    println!(
        "engineered features/decision {:.3}/{:.3}/{:.3}; lead changes/game {:.2}/{:.2}/{:.2}; turns/game {:.1}/{:.1}/{:.1}; distinct moves/game {:.2}/{:.2}/{:.2}",
        per(c.rich, c.free), per(b.rich, b.free), per(f.rich, f.free), per(c.lead, c.games), per(b.lead, b.games), per(f.lead, f.games),
        per(c.turns, c.games), per(b.turns, b.games), per(f.turns, f.games), per(c.kit, c.games), per(b.kit, b.games), per(f.kit, f.games)
    );
    // A family passes when it is significant (p < 0.05 / interval above 0) AND clears its practical
    // minimum: tiny differences on near-identical paired games are real but not worth a persona.
    let mut pass: Vec<&str> = Vec::new();
    let dist = [
        ("boards", point.states_x, MIN_BOARD, null(point.states_x, &|r| r.states_x).1),
        ("board-breadth", point.breadth_s_x, MIN_BREADTH, null(point.breadth_s_x, &|r| r.breadth_s_x).1),
        ("combos", point.pairs_x, MIN_COMBO, null(point.pairs_x, &|r| r.pairs_x).1),
        ("combo-breadth", point.breadth_p_x, MIN_BREADTH, null(point.breadth_p_x, &|r| r.breadth_p_x).1),
    ];
    for (n, v, min, p) in dist {
        if p < 0.05 && v >= min {
            pass.push(n);
        }
    }
    if ci(&|r| r.swing_x).0 > 0.0 && point.swing_x >= MIN_SWING {
        pass.push("payoff-swing");
    }
    if ci(&|r| r.payoff_x).0 > 0.0 && point.payoff_x >= MIN_PAYOFFS {
        pass.push("payoff-hits");
    }
    println!(
        "SUMMARY cand={cand} team={team_name} win={:+.2} board={:+.3} breadth={:+.2} combos={:+.3} combo-breadth={:+.2} swing={:+.3} payoffs={:+.2} arc={} verdict={}",
        point.win, point.states_x, point.breadth_s_x, point.pairs_x, point.breadth_p_x, point.swing_x, point.payoff_x,
        point.arc.iter().map(|a| format!("{a:+.2}")).collect::<Vec<_>>().join("/"),
        if pass.is_empty() { "VETO(similar-to-Hell)".to_string() } else { format!("distinct[{}]", pass.join(",")) }
    );
    println!("\n# signature boards (per 100 free decisions: cand vs base)");
    for (s, x, y) in over(&c.states, &b.states, 12) {
        println!("  {s}: {x:.2} vs {y:.2}");
    }
    println!("# signature combos (per 100 move pairs: cand vs base)");
    for ((a, bb), x, y) in over(&c.pairs, &b.pairs, 10) {
        println!("  {a} -> {bb}: {x:.2} vs {y:.2}");
    }
}
