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
//!   trajlab --matrix countdown,fieldlord,stormcaller --games 150   # pairwise redundancy
//!
//! Games are cached per (pilot, team, opponent, drafts, seed, behaviour overrides) under
//! `--cache` (default `transpiler/rs-output/trajlab-cache`): Hell's baseline and floor runs are
//! played once per team set and reused by every candidate, and `--matrix` reuses every candidate's.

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
/// Every candidate plays on its own game salts (keyed by its label): all runs are independent, so
/// under "the candidate is just Hell" the candidate and floor labels are exchangeable, and two
/// candidates can be compared with each other (with shared salts a near-Hell candidate would
/// replay Hell's games and look closer to Hell than Hell is to itself).
fn cand_salt(label: &str) -> u32 {
    let mut h: u32 = 0x0ca2_d1d0;
    for b in label.bytes() {
        h = (h ^ b as u32).wrapping_mul(0x0100_0193);
    }
    h
}

/// Bump when `Game` or what `play` records changes: cached games from another version are ignored.
const CACHE_VERSION: &str = "v1";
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
#[derive(Default, Clone, serde::Serialize, serde::Deserialize)]
#[serde(from = "GameRec", into = "GameRec")]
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

/// `Game` on disk (move names as strings; interned back to `&'static str` on load).
#[derive(serde::Serialize, serde::Deserialize)]
struct GameRec {
    pairs: Vec<(String, String, u64)>,
    states: Vec<(String, u64)>,
    nums: [f64; 10],
    arc: [f64; 5],
}

fn intern(s: &str) -> &'static str {
    static TABLE: std::sync::OnceLock<std::sync::Mutex<HashMap<String, &'static str>>> = std::sync::OnceLock::new();
    let mut t = TABLE.get_or_init(Default::default).lock().unwrap();
    if let Some(v) = t.get(s) {
        return v;
    }
    let v: &'static str = Box::leak(s.to_string().into_boxed_str());
    t.insert(s.to_string(), v);
    v
}

impl From<Game> for GameRec {
    fn from(g: Game) -> GameRec {
        GameRec {
            pairs: g.pairs.iter().map(|((a, b), c)| (a.to_string(), b.to_string(), *c)).collect(),
            states: g.states.iter().map(|(k, c)| (k.clone(), *c)).collect(),
            nums: [g.invest, g.swing_sum, g.payoffs, g.rich_sum, g.free, g.lead, g.turns, g.kit, g.score, g.early_invest],
            arc: g.arc,
        }
    }
}

impl From<GameRec> for Game {
    fn from(r: GameRec) -> Game {
        let pairs: HashMap<Pair, u64> = r.pairs.iter().map(|(a, b, c)| ((intern(a), intern(b)), *c)).collect();
        let states: HashMap<String, u64> = r.states.into_iter().collect();
        let [invest, swing_sum, payoffs, rich_sum, free, lead, turns, kit, score, early_invest] = r.nums;
        Game {
            pair_set: pairs.keys().copied().collect(),
            state_set: states.keys().cloned().collect(),
            pairs,
            states,
            invest,
            swing_sum,
            payoffs,
            rich_sum,
            free,
            lead,
            turns,
            kit,
            score,
            arc: r.arc,
            early_invest,
        }
    }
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

/// Pairwise redundancy: for every pair (A, B), the board and combo distance between A and B minus
/// the floor's distance from Hell (two Hell runs), tested against a permutation null that
/// exchanges A's and B's games per unit. A pair is redundant when neither distance is significant
/// AND above its practical minimum.
fn matrix(names: &[&'static str], per: &[Vec<Vec<Game>>], hb: &[Vec<Game>], hf: &[Vec<Game>], seed: u32) {
    let n_units = hb.len();
    let floor_s = tv(&pool(hf.iter().flatten()).states, &pool(hb.iter().flatten()).states);
    let floor_p = tv(&pool(hf.iter().flatten()).pairs, &pool(hb.iter().flatten()).pairs);
    println!("\n# pairwise distance minus the Hell-vs-Hell floor (boards / combos), p from a permutation null");
    println!("# floor: boards {floor_s:.3}, combos {floor_p:.3}");
    let mut rng = derive(seed, 0x3a7);
    let mut redundant = Vec::new();
    for i in 0..names.len() {
        for j in (i + 1)..names.len() {
            let dist = |swap: &[bool]| -> (f64, f64) {
                let a = pool((0..n_units).flat_map(|u| if swap[u] { per[j][u].iter() } else { per[i][u].iter() }));
                let b = pool((0..n_units).flat_map(|u| if swap[u] { per[i][u].iter() } else { per[j][u].iter() }));
                (tv(&a.states, &b.states) - floor_s, tv(&a.pairs, &b.pairs) - floor_p)
            };
            let (ds, dp) = dist(&vec![false; n_units]);
            let null: Vec<(f64, f64)> = (0..BOOT).map(|_| dist(&(0..n_units).map(|_| rng.next() < 0.5).collect::<Vec<_>>())).collect();
            let p = |v: f64, k: usize| (1 + null.iter().filter(|x| if k == 0 { x.0 >= v } else { x.1 >= v }).count()) as f64 / (1 + BOOT) as f64;
            let (ps, pp) = (p(ds, 0), p(dp, 1));
            let same = !(ps < 0.05 && ds >= MIN_BOARD) && !(pp < 0.05 && dp >= MIN_COMBO);
            println!("{:>12} vs {:<12} boards {ds:+.3} (p={ps:.3})  combos {dp:+.3} (p={pp:.3}){}", names[i], names[j], if same { "  REDUNDANT" } else { "" });
            if same {
                redundant.push(format!("{}~{}", names[i], names[j]));
            }
        }
    }
    println!("MATRIX redundant=[{}]", redundant.join(","));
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
    let cand = bots::parse(&arg(&args, "--cand").unwrap_or_else(|| "search-shipped".into())).expect("unknown --cand");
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
    // The candidate label carries every behaviour override in the environment, so a sweep never
    // reads another setting's cached games.
    let overrides: String = {
        let mut v: Vec<String> = std::env::vars()
            .filter(|(k, _)| ["STYLE_", "PLAN_", "RAMP_", "ARCH_"].iter().any(|p| k.starts_with(p)))
            .map(|(k, v)| format!("{k}={v}"))
            .collect();
        v.sort();
        if v.is_empty() { String::new() } else { format!("+{}", v.join("+")) }
    };
    let cache_dir = PathBuf::from(arg(&args, "--cache").unwrap_or_else(|| root.join("transpiler/rs-output/trajlab-cache").to_string_lossy().into()));
    let _ = std::fs::create_dir_all(&cache_dir);
    let mut tmpl_cache: HashMap<String, Vec<GameSpec>> = HashMap::new();
    // One pilot's games against one opponent: units[draft] = both seats. Cached on disk.
    let mut units_for = |strat: &'static str, label: &str, salt: u32, o: &str| -> Vec<Vec<Game>> {
        let key = format!("{CACHE_VERSION}_{label}_{}_{o}_{drafts}_{wseed:x}", team_name.replace([':', ','], "-"));
        let path = cache_dir.join(format!("{key}.json"));
        if let Some(u) = std::fs::read(&path).ok().and_then(|b| serde_json::from_slice::<Vec<Vec<Game>>>(&b).ok()) {
            return u;
        }
        let opp = bots::parse(o).expect("unknown opponent");
        let templates = tmpl_cache
            .entry(o.to_string())
            .or_insert_with(|| build_specs_full(&roster, drafts, wseed, 10_000, &[(base, opp)], false, Field::None).0)
            .clone();
        let mut jobs = Vec::new();
        let mut meta = Vec::new();
        for (d, tpl) in templates.iter().enumerate() {
            for seat in [1usize, 0] {
                let mut s = tpl.clone();
                s.peek_seat = Some(seat as u8);
                s.seed ^= salt;
                if let Some(ts) = &teams {
                    seat_fixed_team(&mut s, seat as u8, &ts[d]);
                }
                if seat == 1 {
                    (s.p1_strategy, s.p0_strategy) = (strat, opp);
                } else {
                    (s.p0_strategy, s.p1_strategy) = (strat, opp);
                }
                jobs.push(s);
                meta.push((d, seat));
            }
        }
        let res = run_batch_indexed(&jobs, threads, |i, s| play(s, meta[i].1, &book, &rev));
        let mut units: Vec<Vec<Game>> = (0..templates.len()).map(|_| Vec::new()).collect();
        for (i, r) in res.into_iter().enumerate() {
            let (d, seat) = meta[i];
            let Ok((w, tr)) = r else { continue };
            let sc = match w {
                Some(s) if s as usize == seat => 1.0,
                Some(_) => 0.0,
                None => 0.5,
            };
            units[d].push(summarize(&tr, sc));
        }
        if let Ok(b) = serde_json::to_vec(&units) {
            let _ = std::fs::write(&path, b);
        }
        units
    };
    let base_label = format!("{base}-base");
    let floor_label = format!("{base}-floor");

    // --matrix a,b,c: pairwise distances between candidates on the same teams and opponents.
    if let Some(list) = arg(&args, "--matrix") {
        let names: Vec<&'static str> = list.split(',').map(|n| bots::parse(n).expect("unknown --matrix bot")).collect();
        let mut per: Vec<Vec<Vec<Game>>> = vec![Vec::new(); names.len()];
        let (mut hb, mut hf) = (Vec::new(), Vec::new());
        for o in opps.split(',') {
            for (i, &n) in names.iter().enumerate() {
                let label = format!("{n}{overrides}");
                per[i].extend(units_for(n, &label, cand_salt(&label), o));
            }
            hb.extend(units_for(base, &base_label, 0, o));
            hf.extend(units_for(base, &floor_label, FLOOR_SALT, o));
        }
        matrix(&names, &per, &hb, &hf, wseed);
        return;
    }

    let cand_label = format!("{cand}{overrides}");
    // games[pilot][unit] = the unit's games (both seats); a unit is one (opponent, draft).
    let mut games: [Vec<Vec<Game>>; 3] = Default::default();
    let mut win_rows = Vec::new();
    for o in opps.split(',') {
        let u = [
            units_for(cand, &cand_label, cand_salt(&cand_label), o),
            units_for(base, &base_label, 0, o),
            units_for(base, &floor_label, FLOOR_SALT, o),
        ];
        let score: Vec<Vec<f64>> = u.iter().map(|x| x.iter().flat_map(|g| g.iter().map(|g| g.score)).collect()).collect();
        for (pi, x) in u.into_iter().enumerate() {
            games[pi].extend(x);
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
