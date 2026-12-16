//! Standalone pure-Rust arena — the FFI-free replacement for the TS batch benchmark. Draws random
//! 4v4 teams (port of workload.ts), runs the strategy-pair matchups through the native engine, and
//! aggregates win rates. No bun, no chomp_run_games.

use chomp_engine::Structs::Mon;
use crate::doubles::{run_doubles_games, Difficulty, DoublesEvalW, DoublesSpec};
use crate::bot::InfoMode;
use crate::bots;
use crate::evaluator::{Weights, DEFAULT_WEIGHTS};
use crate::game::{run_games, GameSpec, BotName};
use crate::sim::Field;
use crate::roster::{self, Roster, RosterMon};

const TEAM_SIZE: usize = 4;
const MAX_TURNS: u32 = 300;

/// [p1_strategy, p0_strategy] — matches workload.ts STRAT_PAIRS. The a-vs-b / b-vs-a entries are the
/// seat swap that cancels the p1 move-peek when aggregated.
pub const STRAT_PAIRS: &[(&str, &str)] = &[
    ("heuristic", "heuristic"), ("heuristic", "greedy"), ("greedy", "heuristic"),
    ("greedy", "greedy"), ("override", "greedy"), ("override", "heuristic"),
];

/// xorshift32 in [0,1) — a faithful port of workload.ts:makeWrand (the `>> 17` step is JS's signed
/// ToInt32 shift, hence the i32 cast), so the Rust arena draws the same teams as the TS one per seed.
pub struct Wrand {
    s: u32,
}
impl Wrand {
    pub fn new(seed: u32) -> Self {
        Wrand { s: seed }
    }
    pub fn next(&mut self) -> f64 {
        self.s ^= self.s << 13;
        self.s ^= ((self.s as i32) >> 17) as u32;
        self.s ^= self.s << 5;
        self.s as f64 / 4294967296.0
    }
}

/// Draw TEAM_SIZE distinct mon ids (0..NUM_MONS) — port of workload.ts:drawTeam.
pub fn draw_team(roster: &Roster, rng: &mut Wrand) -> Vec<u32> {
    let mut pool: Vec<u32> = roster.mons.iter().map(|m| m.id).collect();
    (0..TEAM_SIZE)
        .map(|_| pool.remove((rng.next() * pool.len() as f64) as usize))
        .collect()
}

/// Default loadout: the first up-to-4 catalog lanes (level-0 moves), padded to 4 by repeating the
/// last (duplicate lanes are inert). Mirrors buildTeamMon with `equip = undefined`.
pub fn build_team_mon(m: &RosterMon) -> Mon {
    let n = m.catalog.len().min(4);
    let mut moves: Vec<_> = (0..n).map(|i| m.catalog[i].word).collect();
    while moves.len() < 4 {
        moves.push(*moves.last().unwrap());
    }
    Mon { stats: m.stats.clone(), ability: m.ability, moves }
}

/// A fixed team for one seat: mon ids plus a pinned 4-move loadout per mon (on-chain CPU teams pin
/// any loadout via `moveSelections`; unlock levels don't apply).
#[derive(Clone)]
pub struct FixedTeam {
    pub name: String,
    pub ids: Vec<u32>,
    pub mons: Vec<Mon>,
}

/// Persona teams by name (`notes/PERSONAS.md`, "Teams"). Loadouts list moves in catalog
/// order so lanes match the default loadout wherever the catalog prefix is kept.
pub const NAMED_TEAMS: &[(&str, &str)] = &[
    (
        "alchemist",
        "Pengym:Chill Out/Deadlift/Deep Freeze/Pistol Squat,\
         Ghouliath:Infernal Flame/Wither Away/Osteoporosis/Grave Affliction,\
         Aurox:Volatile Punch/Gilded Recovery/Iron Wall/Bull Rush,\
         Malalien:Triple Think/Federal Investigation/Negative Thoughts/Infinite Love",
    ),
    (
        "trickster",
        "Xmon:Contagious Slumber/Vital Siphon/Somniphobia/Invoke Taboo,\
         Nirvamma:Hard Reset/Scary Numbers/Chronoffense/Modal Bolt,\
         Gorillax:Rock Pull/Pound Ground/Blow/Throw Pebble,\
         Malalien:Triple Think/Federal Investigation/Negative Thoughts/Infinite Love",
    ),
    (
        "stormcaller",
        "Mulong:Summon Storm/Grand Respite/Thunderclap/Cloud Strike,\
         Volthare:Electrocute/Round Trip/Mega Star Blast/Dual Shock,\
         Inutia:Chain Expansion/Initialize/Big Bite/Hit And Dip,\
         Pengym:Chill Out/Deadlift/Deep Freeze/Pistol Squat",
    ),
    (
        "clockwork",
        "Nirvamma:Hard Reset/Scary Numbers/Chronoffense/Modal Bolt,\
         Ekineki:Bubble Bop/Sneak Attack/Nine Nine Nine/Overflow,\
         Iblivion:Unbounded Strike/Loop/Brightback/Renormalize,\
         Ghouliath:Eternal Grudge/Infernal Flame/Wither Away/Grave Affliction",
    ),
    // Alternates: the same roles filled by other mons (personas bind roles, not teams).
    (
        "alchemist-b",
        "Nirvamma,Ghouliath:Infernal Flame/Wither Away/Osteoporosis/Grave Affliction,\
         Xmon:Contagious Slumber/Vital Siphon/Somniphobia/Old Vengeance,Embursa",
    ),
    ("alchemist-c", "Xmon,Ghouliath:Infernal Flame/Wither Away/Osteoporosis/Grave Affliction,Volthare,Glob"),
    (
        "trickster-b",
        "Xmon:Contagious Slumber/Vital Siphon/Old Vengeance/Invoke Taboo,Nirvamma,\
         Aurox:Volatile Punch/Gilded Recovery/Iron Wall/Bull Rush,Glob",
    ),
    (
        "stormcaller-b",
        "Volthare:Electrocute/Round Trip/Mega Star Blast/Dual Shock,\
         Inutia:Chain Expansion/Initialize/Big Bite/Hit And Dip,\
         Aurox:Volatile Punch/Gilded Recovery/Iron Wall/Bull Rush,Glob",
    ),
    ("stormcaller-c", "Inutia:Chain Expansion/Initialize/Big Bite/Hit And Dip,Pengym,Gorillax,Malalien"),
    ("clockwork-b", "Nirvamma,Ghouliath,Aurox:Volatile Punch/Gilded Recovery/Iron Wall/Bull Rush,Malalien"),
    ("clockwork-c", "Nirvamma,Sofabbi,Embursa,Glob"),
    (
        // Curated setup moves stay in their `better_cpu_config` lanes (the style reads lanes).
        "sweeper",
        "Malalien:Triple Think/Federal Investigation/Negative Thoughts/Infinite Love,\
         Iblivion:Unbounded Strike/Loop/Brightback/Renormalize,\
         Pengym:Chill Out/Deadlift/Deep Freeze/Pistol Squat,\
         Inutia:Chain Expansion/Initialize/Big Bite/Hit And Dip",
    ),
    (
        // Second sweeper team, different setup kinds: crit window, Loop, Heat Beacon, Iron Wall.
        "sweeper-b",
        "Ekineki:Bubble Bop/Sneak Attack/Nine Nine Nine/Overflow,\
         Iblivion:Unbounded Strike/Loop/Brightback/Renormalize,\
         Embursa:Honey Bribe/Set Ablaze/Heat Beacon/Q5,\
         Aurox:Volatile Punch/Gilded Recovery/Iron Wall/Bull Rush",
    ),
    (
        // Second brawler team: big special hitters plus Old Vengeance / Sneak Attack priority.
        "brawler-b",
        "Ghouliath:Infernal Flame/Wither Away/Osteoporosis/Eternal Grudge,\
         Ekineki:Bubble Bop/Sneak Attack/Nine Nine Nine/Overflow,\
         Xmon:Old Vengeance/Vital Siphon/Contagious Slumber/Somniphobia,\
         Mulong:Thunderclap/Grand Respite/Cloud Strike/Summon Storm",
    ),
    (
        "sweeper-eki",
        "Malalien:Triple Think/Federal Investigation/Negative Thoughts/Infinite Love,\
         Iblivion:Unbounded Strike/Loop/Brightback/Renormalize,\
         Pengym:Chill Out/Deadlift/Deep Freeze/Pistol Squat,\
         Ekineki:Bubble Bop/Sneak Attack/Nine Nine Nine/Overflow",
    ),
    (
        "brawler",
        "Gorillax:Rock Pull/Pound Ground/Blow/Throw Pebble,\
         Aurox:Volatile Punch/Gilded Recovery/Iron Wall/Bull Rush,\
         Sofabbi:Gachachacha/Guest Feature/Unexpected Carrot/Snack Break,\
         Volthare:Electrocute/Quickstorm/Mega Star Blast/Dual Shock",
    ),
    (
        "brawler-eki",
        "Gorillax:Rock Pull/Pound Ground/Blow/Throw Pebble,\
         Aurox:Volatile Punch/Gilded Recovery/Iron Wall/Bull Rush,\
         Ekineki:Bubble Bop/Sneak Attack/Nine Nine Nine/Overflow,\
         Volthare:Electrocute/Quickstorm/Mega Star Blast/Dual Shock",
    ),
];

/// A named team, or a spec `Mon:Move/Move/Move/Move,Mon,...` (a bare mon takes its default lanes).
pub fn fixed_team(roster: &Roster, spec: &str) -> FixedTeam {
    let (name, body) = match NAMED_TEAMS.iter().find(|(n, _)| *n == spec) {
        Some((n, b)) => (n.to_string(), *b),
        None => ("custom".to_string(), spec),
    };
    let mut ids = Vec::new();
    let mut mons = Vec::new();
    for part in body.split(',').map(str::trim).filter(|p| !p.is_empty()) {
        let (mon_name, moves) = part.split_once(':').unwrap_or((part, ""));
        let m = roster
            .mons
            .iter()
            .find(|m| m.name.eq_ignore_ascii_case(mon_name.trim()))
            .unwrap_or_else(|| panic!("team: unknown mon {mon_name:?}"));
        let mon = if moves.is_empty() {
            build_team_mon(m)
        } else {
            let words: Vec<_> = moves
                .split('/')
                .map(|mv| {
                    let mv = mv.trim();
                    m.catalog
                        .iter()
                        .find(|c| c.name.eq_ignore_ascii_case(mv))
                        .unwrap_or_else(|| panic!("team: {} has no move {mv:?}", m.name))
                        .word
                })
                .collect();
            assert_eq!(words.len(), 4, "team: {} needs exactly 4 moves", m.name);
            Mon { stats: m.stats.clone(), ability: m.ability, moves: words }
        };
        ids.push(m.id);
        mons.push(mon);
    }
    assert_eq!(ids.len(), TEAM_SIZE, "team: needs {TEAM_SIZE} mons");
    FixedTeam { name, ids, mons }
}

/// A random team for a team set: `TEAM_SIZE` distinct mons, each with a loadout of any 4 of its
/// catalog moves (kept in catalog order; on-chain CPU teams pin any loadout, unlock levels aside).
/// The loadouts maximise `score` (e.g. how many of a persona's plans the team supports), ties going
/// to the fewest moves off the default loadout. None if no loadout scores above zero.
pub fn role_team(
    roster: &Roster, rng: &mut crate::jsrng::JsRng, score: &dyn Fn(&[crate::plans::Lanes]) -> usize,
) -> Option<FixedTeam> {
    let mut pool: Vec<&RosterMon> = roster.mons.iter().collect();
    let mut picked: Vec<&RosterMon> = Vec::new();
    while picked.len() < TEAM_SIZE && !pool.is_empty() {
        let i = crate::view::pick_uniform(pool.len(), rng)?;
        picked.push(pool.swap_remove(i));
    }
    // Per mon: every 4-move loadout as (catalog indices, moves off the default loadout).
    let options: Vec<Vec<(Vec<usize>, usize)>> = picked
        .iter()
        .map(|m| {
            let n = m.catalog.len();
            if n <= 4 {
                return vec![((0..n).collect(), 0)];
            }
            let mut out = Vec::new();
            let mut idx: Vec<usize> = (0..4).collect();
            loop {
                out.push((idx.clone(), idx.iter().filter(|&&i| i >= 4).count()));
                // Next combination in lexicographic order.
                let Some(k) = (0..4).rev().find(|&k| idx[k] < n - 4 + k) else { break };
                idx[k] += 1;
                for j in k + 1..4 {
                    idx[j] = idx[j - 1] + 1;
                }
            }
            out
        })
        .collect();
    let lanes_of = |m: &RosterMon, ix: &[usize]| -> crate::plans::Lanes {
        let mut l = [None; 4];
        for (k, &i) in ix.iter().enumerate() {
            l[k] = roster::move_name_of(m.catalog[i].word);
        }
        l
    };
    let mut best: Option<(usize, usize, Vec<usize>)> = None; // (score, swaps, choice per mon)
    let mut choice = vec![0usize; picked.len()];
    loop {
        let team: Vec<crate::plans::Lanes> =
            picked.iter().enumerate().map(|(i, m)| lanes_of(m, &options[i][choice[i]].0)).collect();
        let sc = score(&team);
        let sw: usize = (0..picked.len()).map(|i| options[i][choice[i]].1).sum();
        if sc > 0 && best.as_ref().is_none_or(|(bs, bw, _)| sc > *bs || (sc == *bs && sw < *bw)) {
            best = Some((sc, sw, choice.clone()));
        }
        // Odometer over the per-mon options.
        let Some(k) = (0..choice.len()).find(|&k| choice[k] + 1 < options[k].len()) else { break };
        choice[k] += 1;
        for c in choice.iter_mut().take(k) {
            *c = 0;
        }
    }
    let (_, _, choice) = best?;
    let ids = picked.iter().map(|m| m.id).collect();
    let mons = picked
        .iter()
        .enumerate()
        .map(|(i, m)| {
            let mut moves: Vec<_> = options[i][choice[i]].0.iter().map(|&j| m.catalog[j].word).collect();
            while moves.len() < 4 {
                moves.push(*moves.last().unwrap());
            }
            Mon { stats: m.stats.clone(), ability: m.ability, moves }
        })
        .collect();
    Some(FixedTeam { name: "set".into(), ids, mons })
}

/// Seat `team` on `seat` and give the other seat the draft's p0 team, so both orientations of a
/// seat-swapped pair face the same opposing draft.
pub fn seat_fixed_team(spec: &mut GameSpec, seat: u8, team: &FixedTeam) {
    let (opp_team, opp_ids) = (spec.p0_team.clone(), spec.p0_ids.clone());
    if seat == 0 {
        spec.p0_team = team.mons.clone();
        spec.p0_ids = team.ids.clone();
        spec.p1_team = opp_team;
        spec.p1_ids = opp_ids;
    } else {
        spec.p1_team = team.mons.clone();
        spec.p1_ids = team.ids.clone();
    }
}

/// Stamp the information mode across a batch of specs.
///
/// Rotation counts occurrences of each matchup rather than raw spec index:
/// the pair cycle and a plain `i % 2` share a factor, which would pin every
/// matchup to one peek seat forever instead of alternating.
pub fn apply_info_mode(specs: &mut [GameSpec], pair_of: &[usize], mode: InfoMode) {
    let mut seen: std::collections::HashMap<usize, usize> = std::collections::HashMap::new();
    for (i, spec) in specs.iter_mut().enumerate() {
        spec.peek_seat = match mode {
            InfoMode::Blind => None,
            // pair 0 seats the first-listed strategy at p1, pair 1 at p0.
            InfoMode::CandPeek => Some(if pair_of.get(i).copied().unwrap_or(0) == 0 { 1 } else { 0 }),
            InfoMode::RotatePeek => {
                let pair = pair_of.get(i).copied().unwrap_or(0);
                let n = seen.entry(pair).or_insert(0);
                *n += 1;
                Some(((*n - 1) % 2) as u8)
            }
        };
    }
}

#[derive(Clone)]
pub struct PairStats {
    pub p1_strat: &'static str,
    pub p0_strat: &'static str,
    pub games: u32,
    pub p1_wins: u32,
    pub p0_wins: u32,
    pub draws: u32,
}
impl PairStats {
    /// p1's win share over decisive games (draws excluded).
    pub fn p1_rate(&self) -> f64 {
        let decisive = self.p1_wins + self.p0_wins;
        if decisive == 0 { 0.0 } else { self.p1_wins as f64 / decisive as f64 }
    }
}

/// Build every game's spec (STRAT_PAIRS rotation, two random team draws each), returning the specs
/// parallel to their pair index. Exposed so trace tooling can reconstruct the exact same games.
pub fn build_specs(roster: &Roster, games: usize, wseed: u32, seed_base: u32) -> (Vec<GameSpec>, Vec<usize>) {
    let pairs: Vec<(BotName, BotName)> = STRAT_PAIRS
        .iter()
        .map(|&(p1, p0)| (p1, p0))
        .collect();
    build_specs_with(roster, games, wseed, seed_base, &pairs)
}

/// Every legal 4-move loadout for a mon: each 4-subset of its catalog, in lane order. Mons with a
/// catalog of 4 or fewer yield exactly one loadout (identical to [`build_team_mon`]), so rotation is
/// a no-op for them.
pub fn loadouts(m: &RosterMon) -> Vec<Mon> {
    if m.catalog.len() <= 4 {
        return vec![build_team_mon(m)];
    }
    crate::teams::combos(m.catalog.len(), 4)
        .into_iter()
        .map(|pick| Mon {
            stats: m.stats.clone(),
            ability: m.ability,
            moves: pick.iter().map(|&i| m.catalog[i].word).collect(),
        })
        .collect()
}

/// Per-mon loadout tables for a rotated draft. Indexed by mon id.
fn loadout_table(roster: &Roster) -> std::collections::HashMap<u32, Vec<Mon>> {
    roster.mons.iter().map(|m| (m.id, loadouts(m))).collect()
}

/// Like `build_specs` but with an explicit [p1, p0] strategy rotation (e.g. a single no-peek-vs-peek
/// pair). Team draws stay identical per seed regardless of the pilots — matched drafts.
pub fn build_specs_with(
    roster: &Roster,
    games: usize,
    wseed: u32,
    seed_base: u32,
    pairs: &[(BotName, BotName)],
) -> (Vec<GameSpec>, Vec<usize>) {
    build_specs_full(roster, games, wseed, seed_base, pairs, false, Field::None)
}

/// `build_specs_with` plus a `rotate` switch: when set, each drafted slot draws a uniform loadout
/// from that mon's full 4-subset set instead of always equipping catalog lanes 0-3. The loadout draw
/// runs on its own rng stream so team drafts stay bit-identical to an unrotated run at the same seed.
///
/// Callers that map an equipped lane index back to a move name (trace narration via
/// `Roster::move_name`) must leave this off — with rotation the lane→catalog mapping is per-game.
pub fn build_specs_full(
    roster: &Roster,
    games: usize,
    wseed: u32,
    seed_base: u32,
    pairs: &[(BotName, BotName)],
    rotate: bool,
    field: Field,
) -> (Vec<GameSpec>, Vec<usize>) {
    // Build each mon's loadout set once (13 mons), then clone per draft — avoids an O(n) find
    // and a fresh build_team_mon on every drafted slot across tens of thousands of games.
    let table = loadout_table(roster);
    let mut rng = Wrand::new(wseed);
    let mut lrng = Wrand::new(wseed ^ 0x9e37_79b9);
    let equip = |ids: &[u32], lrng: &mut Wrand| -> Vec<Mon> {
        ids.iter()
            .map(|id| {
                let opts = &table[id];
                let k = if rotate && opts.len() > 1 { (lrng.next() * opts.len() as f64) as usize } else { 0 };
                opts[k.min(opts.len() - 1)].clone()
            })
            .collect()
    };
    let mut specs = Vec::with_capacity(games);
    let mut pair_of = Vec::with_capacity(games);
    for i in 0..games {
        let pi = i % pairs.len();
        let (p1s, p0s) = pairs[pi];
        // workload draw order: teams[0] (→ p0) first, teams[1] (→ p1) second.
        let p0_ids = draw_team(roster, &mut rng);
        let p1_ids = draw_team(roster, &mut rng);
        let p0_team = equip(&p0_ids, &mut lrng);
        let p1_team = equip(&p1_ids, &mut lrng);
        specs.push(GameSpec {
            seed: seed_base.wrapping_add(i as u32),
            max_turns: MAX_TURNS,
            mons_per_team: TEAM_SIZE as u64,
            p0_team,
            p1_team,
            p0_ids,
            p1_ids,
            field,
            p0_strategy: p0s,
            p1_strategy: p1s,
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
        pair_of.push(pi);
    }
    (specs, pair_of)
}

/// Play `games` matchups (STRAT_PAIRS rotation, two random team draws each) and tally per pair.
pub fn run_arena(
    roster: &Roster,
    games: usize,
    wseed: u32,
    seed_base: u32,
    threads: usize,
    info: InfoMode,
    field: Field,
) -> Vec<PairStats> {
    let book = roster::address_book();
    let pairs: Vec<(BotName, BotName)> = STRAT_PAIRS.iter().map(|&(p1, p0)| (p1, p0)).collect();
    let (mut specs, pair_of) = build_specs_full(roster, games, wseed, seed_base, &pairs, false, field);
    apply_info_mode(&mut specs, &pair_of, info);
    let outcomes = run_games(&specs, &book, threads, false);

    let mut stats: Vec<PairStats> = STRAT_PAIRS
        .iter()
        .map(|&(p1, p0)| PairStats { p1_strat: p1, p0_strat: p0, games: 0, p1_wins: 0, p0_wins: 0, draws: 0 })
        .collect();
    for (i, outcome) in outcomes.iter().enumerate() {
        let s = &mut stats[pair_of[i]];
        s.games += 1;
        match outcome {
            Ok(o) => match o.winner_seat {
                Some(0) => s.p0_wins += 1,
                Some(1) => s.p1_wins += 1,
                _ => s.draws += 1, // turn-cap stalemate
            },
            Err(_) => s.draws += 1, // engine error (counted, not silently dropped)
        }
    }
    stats
}

/// The win share of a candidate weight vector — played on p1 by `p1_strat` at `p1_search_depth`
/// (0 = 1-ply, ≥1 = maximin search) — against a baseline field (`p0_strat` scoring with the linear
/// [`DEFAULT_WEIGHTS`]) over `games` matched drafts. Draws excluded from the denominator. Passing
/// `DEFAULT_WEIGHTS` at depth 0 reproduces the corresponding STRAT_PAIRS row exactly.
#[allow(clippy::too_many_arguments)]
pub fn eval_weights_winrate(
    roster: &Roster,
    cand: &Weights,
    p1_search_depth: u32,
    p1_search_peek: bool,
    p1_strat: BotName,
    p0_strat: BotName,
    p0_search_depth: u32,
    cand_opts: crate::search::SearchOpts,
    games: usize,
    wseed: u32,
    seed_base: u32,
    threads: usize,
    field: Field,
) -> f64 {
    let book = roster::address_book();
    let (mut specs, _) = build_specs_full(roster, games, wseed, seed_base, &[(p1_strat, p0_strat)], false, field);
    for s in &mut specs {
        s.p1_weights = *cand; // candidate under test
        s.p1_search_depth = p1_search_depth; // 0 = 1-ply greedy; ≥1 = maximin search
        s.p1_search_peek = p1_search_peek; // peek-at-root best-response
        s.p1_search_opts = cand_opts;
        s.p0_weights = DEFAULT_WEIGHTS; // frozen baseline
        s.p0_search_depth = p0_search_depth; // 0 = the named p0 strategy; ≥1 = same-depth baseline search
    }
    // Chunked so long runs stream a running tally to stderr (check-in friendly).
    let chunk = (specs.len() / 8).max(50);
    let (mut p1_wins, mut decisive) = (0u32, 0u32);
    let mut done = 0usize;
    for block in specs.chunks(chunk) {
        let outcomes = run_games(block, &book, threads, false);
        for o in &outcomes {
            if let Ok(g) = o {
                match g.winner_seat {
                    Some(1) => {
                        p1_wins += 1;
                        decisive += 1;
                    }
                    Some(0) => decisive += 1,
                    _ => {}
                }
            }
        }
        done += block.len();
        let running = if decisive == 0 { 0.0 } else { p1_wins as f64 * 100.0 / decisive as f64 };
        eprintln!("[{done}/{}] win {running:.1}%", specs.len());
    }
    if decisive == 0 { 0.0 } else { p1_wins as f64 / decisive as f64 }
}

// ── Doubles arena (difficulty matchups) ──────────────────────────────────────

/// [p1_difficulty, p0_difficulty] pairs. Doubles has no commit-reveal peek, so the sides are
/// symmetric — these just separate the tiers (hard should beat medium should beat easy).
pub const DIFF_PAIRS: &[(Difficulty, Difficulty)] = &[
    (Difficulty::Hard, Difficulty::Hard),
    (Difficulty::Hard, Difficulty::Medium),
    (Difficulty::Hard, Difficulty::Easy),
    (Difficulty::Medium, Difficulty::Medium),
    (Difficulty::Medium, Difficulty::Easy),
    (Difficulty::Easy, Difficulty::Easy),
];

#[derive(Clone)]
pub struct DiffPairStats {
    pub p1_diff: Difficulty,
    pub p0_diff: Difficulty,
    pub games: u32,
    pub p1_wins: u32,
    pub p0_wins: u32,
    pub draws: u32,
}
impl DiffPairStats {
    /// p1's win share over decisive games.
    pub fn p1_rate(&self) -> f64 {
        let decisive = self.p1_wins + self.p0_wins;
        if decisive == 0 { 0.0 } else { self.p1_wins as f64 / decisive as f64 }
    }
}

/// Play `games` doubles matchups (DIFF_PAIRS rotation, two random team draws each) and tally per pair.
/// Win share of the doubles maximin search (side 1, depth `depth`) vs the epsilon-greedy `Hard`
/// pilot (side 0) over `games` matched drafts. The Phase-3 substrate exit check.
pub fn doubles_search_winrate(roster: &Roster, depth: u32, games: usize, wseed: u32, seed_base: u32, threads: usize) -> f64 {
    let book = roster::address_book();
    let mut rng = Wrand::new(wseed);
    let mut specs = Vec::with_capacity(games);
    for i in 0..games {
        let (p0_team, p0_ids) = draw_built_team(roster, &mut rng);
        let (p1_team, p1_ids) = draw_built_team(roster, &mut rng);
        specs.push(doubles_spec(
            seed_base.wrapping_add(i as u32),
            p0_team,
            p0_ids,
            DoublesSideCfg::default(), // side 0 = epsilon-greedy Hard baseline
            p1_team,
            p1_ids,
            DoublesSideCfg { depth, ..Default::default() },
        ));
    }
    let outcomes = run_doubles_games(&specs, &book, threads);
    let (mut p1, mut decisive) = (0u32, 0u32);
    for o in &outcomes {
        match o.winner_side {
            Some(1) => {
                p1 += 1;
                decisive += 1;
            }
            Some(0) => decisive += 1,
            _ => {}
        }
    }
    if decisive == 0 { 0.0 } else { p1 as f64 / decisive as f64 }
}

/// Build the doubles field (DIFF_PAIRS rotation, two random team draws each). `rotate` draws each
/// slot's loadout from that mon's full 4-subset set; see [`build_specs_full`].
pub fn build_doubles_specs(
    roster: &Roster,
    games: usize,
    wseed: u32,
    seed_base: u32,
    rotate: bool,
    search_depth: u32,
) -> (Vec<DoublesSpec>, Vec<usize>) {
    let table = loadout_table(roster);
    let mut rng = Wrand::new(wseed);
    let mut lrng = Wrand::new(wseed ^ 0x9e37_79b9);
    let equip = |ids: &[u32], lrng: &mut Wrand| -> Vec<Mon> {
        ids.iter()
            .map(|id| {
                let opts = &table[id];
                let k = if rotate && opts.len() > 1 { (lrng.next() * opts.len() as f64) as usize } else { 0 };
                opts[k.min(opts.len() - 1)].clone()
            })
            .collect()
    };
    let mut specs = Vec::with_capacity(games);
    let mut pair_of = Vec::with_capacity(games);
    for i in 0..games {
        let pi = i % DIFF_PAIRS.len();
        let (p1d, p0d) = DIFF_PAIRS[pi];
        let p0_ids = draw_team(roster, &mut rng);
        let p1_ids = draw_team(roster, &mut rng);
        let p0_team = equip(&p0_ids, &mut lrng);
        let p1_team = equip(&p1_ids, &mut lrng);
        specs.push(doubles_spec(
            seed_base.wrapping_add(i as u32),
            p0_team,
            p0_ids,
            DoublesSideCfg { difficulty: p0d, depth: search_depth, ..Default::default() },
            p1_team,
            p1_ids,
            DoublesSideCfg { difficulty: p1d, depth: search_depth, ..Default::default() },
        ));
        pair_of.push(pi);
    }
    (specs, pair_of)
}

pub fn run_doubles_arena(roster: &Roster, games: usize, wseed: u32, seed_base: u32, threads: usize) -> Vec<DiffPairStats> {
    let book = roster::address_book();
    let (specs, pair_of) = build_doubles_specs(roster, games, wseed, seed_base, false, 0);
    let outcomes = run_doubles_games(&specs, &book, threads);

    let mut stats: Vec<DiffPairStats> = DIFF_PAIRS
        .iter()
        .map(|&(p1, p0)| DiffPairStats { p1_diff: p1, p0_diff: p0, games: 0, p1_wins: 0, p0_wins: 0, draws: 0 })
        .collect();
    for (i, o) in outcomes.iter().enumerate() {
        let s = &mut stats[pair_of[i]];
        s.games += 1;
        match o.winner_side {
            Some(0) => s.p0_wins += 1,
            Some(1) => s.p1_wins += 1,
            _ => s.draws += 1,
        }
    }
    stats
}

/// One side's doubles driver config: pilot difficulty (used at depth 0), search depth, eval weights.
#[derive(Clone, Copy)]
pub struct DoublesSideCfg {
    /// Registered doubles bot; empty falls back to `difficulty`/`depth`.
    pub bot: &'static str,
    pub difficulty: Difficulty,
    pub depth: u32,
    pub eval: DoublesEvalW,
}
impl Default for DoublesSideCfg {
    fn default() -> Self {
        Self { bot: "", difficulty: Difficulty::Hard, depth: 0, eval: DoublesEvalW::default() }
    }
}

/// Draw a team and materialize its default-loadout mons.
fn draw_built_team(roster: &Roster, rng: &mut Wrand) -> (Vec<Mon>, Vec<u32>) {
    let ids = draw_team(roster, rng);
    let team = ids.iter().map(|&id| build_team_mon(roster.mon_by_id(id).expect("drawn mon id in roster"))).collect();
    (team, ids)
}

/// Fill a DoublesSpec from per-side configs — the one place the spec's field mapping lives.
#[allow(clippy::too_many_arguments)]
fn doubles_spec(
    seed: u32,
    p0_team: Vec<Mon>,
    p0_ids: Vec<u32>,
    p0: DoublesSideCfg,
    p1_team: Vec<Mon>,
    p1_ids: Vec<u32>,
    p1: DoublesSideCfg,
) -> DoublesSpec {
    DoublesSpec {
        seed,
        max_turns: MAX_TURNS,
        mons_per_team: TEAM_SIZE as u64,
        p0_team,
        p1_team,
        p0_ids,
        p1_ids,
        p0_difficulty: p0.difficulty,
        p1_difficulty: p1.difficulty,
        p0_bot: p0.bot,
        p1_bot: p1.bot,
        p0_search_depth: p0.depth,
        p1_search_depth: p1.depth,
        p0_eval: p0.eval,
        p1_eval: p1.eval,
    }
}

pub struct DoublesAbResult {
    /// Candidate's win share of decisive games.
    pub share: f64,
    pub cand_wins: u32,
    pub base_wins: u32,
    pub draws: u32,
}

/// A/B two search configs: every drawn team pair plays twice with the same teams and seats but the
/// CONFIGS exchanged, so team-matchup luck and any engine side bias cancel per pair. Returns the
/// candidate (`cand`) side's record vs the baseline (`base`).
pub fn doubles_ab_winrate(
    roster: &Roster,
    cand: DoublesSideCfg,
    base: DoublesSideCfg,
    games: usize,
    wseed: u32,
    seed_base: u32,
    threads: usize,
) -> DoublesAbResult {
    let book = roster::address_book();
    let mut rng = Wrand::new(wseed);
    // Weight A/Bs compare two SEARCH configs, so depth 0 is bumped to 1 — otherwise the
    // comparison silently falls back to the un-evaluated greedy pilot. A named bot opts out:
    // its name selects the pilot and this would misreport what actually played.
    let bump = |c: DoublesSideCfg| {
        if c.bot.is_empty() { DoublesSideCfg { depth: c.depth.max(1), ..c } } else { c }
    };
    let (cand, base) = (bump(cand), bump(base));
    let pairs = (games / 2).max(1);
    let mut specs = Vec::with_capacity(pairs * 2);
    for i in 0..pairs {
        let (p0_team, p0_ids) = draw_built_team(roster, &mut rng);
        let (p1_team, p1_ids) = draw_built_team(roster, &mut rng);
        // Game A: candidate in the p1 seat; game B: same everything, configs swapped.
        for &(c1, c0) in &[(cand, base), (base, cand)] {
            specs.push(doubles_spec(
                seed_base.wrapping_add(i as u32),
                p0_team.clone(),
                p0_ids.clone(),
                c0,
                p1_team.clone(),
                p1_ids.clone(),
                c1,
            ));
        }
    }
    let outcomes = run_doubles_games(&specs, &book, threads);
    let (mut cand_wins, mut base_wins, mut draws) = (0u32, 0u32, 0u32);
    for (i, o) in outcomes.iter().enumerate() {
        let cand_seat = if i % 2 == 0 { 1 } else { 0 };
        match o.winner_side {
            Some(s) if s == cand_seat => cand_wins += 1,
            Some(_) => base_wins += 1,
            None => draws += 1,
        }
    }
    let decisive = cand_wins + base_wins;
    DoublesAbResult {
        share: if decisive == 0 { 0.0 } else { cand_wins as f64 / decisive as f64 },
        cand_wins,
        base_wins,
        draws,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::roster::load_roster;
    use std::collections::HashSet;

    fn chomp_root() -> std::path::PathBuf {
        std::env::var("CHOMP_ROOT").map(std::path::PathBuf::from).unwrap_or_else(|_| {
            std::path::PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("..").join("..").join("..")
        })
    }

    /// Each mon's loadout set is exactly C(catalog, 4), and every catalog move reaches some loadout —
    /// the level-6 moves that the default lanes-0-3 loadout can never equip.
    #[test]
    fn loadouts_cover_every_catalog_move() {
        let roster = load_roster(&chomp_root());
        for m in &roster.mons {
            let ls = loadouts(m);
            let expected = if m.catalog.len() <= 4 { 1 } else { combos_len(m.catalog.len(), 4) };
            assert_eq!(ls.len(), expected, "{}: expected {expected} loadouts, got {}", m.name, ls.len());
            for l in &ls {
                assert_eq!(l.moves.len(), 4, "{}: loadout must equip 4 lanes", m.name);
            }
            let seen: HashSet<_> = ls.iter().flat_map(|l| l.moves.iter().copied()).collect();
            for c in &m.catalog {
                assert!(seen.contains(&c.word), "{}: catalog move {} unreachable", m.name, c.name);
            }
        }
    }

    fn combos_len(n: usize, k: usize) -> usize {
        (0..k).fold(1usize, |acc, i| acc * (n - i) / (i + 1))
    }

    /// Rotation leaves the team draft untouched (matched drafts) but does vary the equipped moves.
    #[test]
    fn rotation_preserves_drafts_and_varies_loadouts() {
        let roster = load_roster(&chomp_root());
        let pairs = [(crate::bots::GREEDY, crate::bots::GREEDY)];
        let (plain, _) = build_specs_full(&roster, 300, 0xbeefcafe, 10_000, &pairs, false, Field::None);
        let (rot, _) = build_specs_full(&roster, 300, 0xbeefcafe, 10_000, &pairs, true, Field::None);

        for (a, b) in plain.iter().zip(rot.iter()) {
            assert_eq!(a.p0_ids, b.p0_ids, "rotation must not disturb the p0 draft");
            assert_eq!(a.p1_ids, b.p1_ids, "rotation must not disturb the p1 draft");
        }
        // The plain field equips one fixed loadout per mon; the rotated field must show more.
        let variants = |specs: &[GameSpec]| -> usize {
            let mut s: HashSet<(u32, Vec<chomp_rt::U256>)> = HashSet::new();
            for sp in specs {
                for (ids, team) in [(&sp.p0_ids, &sp.p0_team), (&sp.p1_ids, &sp.p1_team)] {
                    for (id, mon) in ids.iter().zip(team.iter()) {
                        s.insert((*id, mon.moves.clone()));
                    }
                }
            }
            s.len()
        };
        assert_eq!(variants(&plain), roster.mons.len(), "unrotated field should equip one loadout per mon");
        assert!(variants(&rot) > variants(&plain), "rotated field should equip more than one loadout per mon");
    }
}


// ---------------------------------------------------------------------------
// Bench: score one bot against a ladder of opponents
// ---------------------------------------------------------------------------

/// One bot's record against one opponent, aggregated over BOTH seat orders.
///
/// Seats are not perfectly symmetric — mirror matchups sit a point or two off
/// 50% — so every row plays each draft from both sides and sums. That cancels
/// the seat term instead of leaving it in the reported number.
pub struct BenchRow {
    pub opponent: &'static str,
    pub games: u32,
    /// Independent drafts behind `games`. Equal to `games` here; a matched-pair
    /// construction would halve it, and the interval depends on THIS number.
    pub drafts: u32,
    pub wins: u32,
    pub losses: u32,
    pub draws: u32,
}

impl BenchRow {
    /// Win share over decisive games.
    pub fn win_rate(&self) -> f64 {
        let decisive = self.wins + self.losses;
        if decisive == 0 {
            0.0
        } else {
            self.wins as f64 / decisive as f64
        }
    }

    /// Half-width of the 95% interval on `win_rate` (normal approximation).
    pub fn ci95(&self) -> f64 {
        let decisive = (self.wins + self.losses) as f64;
        if decisive == 0.0 {
            return 0.0;
        }
        let p = self.win_rate();
        1.96 * (p * (1.0 - p) / decisive).sqrt()
    }
}

/// Head-to-head between two SHAPES of the same search: identical depth, weights and peek,
/// differing only in [`SearchOpts`]. Answers "does the cheaper shape hold its strength".
///
/// Both levers rotate independently — the candidate's seat on `(i >> 1) & 1`, the peek seat on
/// `i & 1` — so across each run of four specs every (seat, peek) combination appears once. Sharing
/// one parity between them would pin the candidate to a fixed side of the reveal, which is the
/// whole thing the peek asymmetry makes it easy to get wrong.
pub fn shape_ab_winrate(
    roster: &Roster,
    depth: u32,
    cand_opts: crate::search::SearchOpts,
    base_opts: crate::search::SearchOpts,
    games: usize,
    wseed: u32,
    seed_base: u32,
    threads: usize,
    field: Field,
) -> BenchRow {
    let book = roster::address_book();
    let pairs = [(bots::SEARCH, bots::SEARCH)];
    let (mut specs, _) = build_specs_full(roster, games, wseed, seed_base, &pairs, false, field);
    let mut cand_seats: Vec<u8> = Vec::with_capacity(specs.len());
    for (i, spec) in specs.iter_mut().enumerate() {
        let cand_seat = ((i >> 1) & 1) as u8;
        spec.peek_seat = Some((i & 1) as u8);
        spec.p0_search_depth = depth;
        spec.p1_search_depth = depth;
        spec.p0_search_peek = true;
        spec.p1_search_peek = true;
        spec.p0_weights = DEFAULT_WEIGHTS;
        spec.p1_weights = DEFAULT_WEIGHTS;
        let (p0, p1) = if cand_seat == 1 { (base_opts, cand_opts) } else { (cand_opts, base_opts) };
        spec.p0_search_opts = p0;
        spec.p1_search_opts = p1;
        cand_seats.push(cand_seat);
    }
    let outcomes = run_games(&specs, &book, threads, false);
    let mut row = BenchRow { opponent: "shipped", games: 0, drafts: 0, wins: 0, losses: 0, draws: 0 };
    for (i, outcome) in outcomes.iter().enumerate() {
        row.games += 1;
        row.drafts += 1;
        match outcome.as_ref().ok().and_then(|o| o.winner_seat) {
            Some(sd) if sd == cand_seats[i] => row.wins += 1,
            Some(_) => row.losses += 1,
            None => row.draws += 1,
        }
    }
    row
}

/// Score `cand` against every opponent in `ladder` (singles).
pub fn bench_singles(
    roster: &Roster,
    cand: &'static str,
    ladder: &[&'static str],
    games: usize,
    wseed: u32,
    seed_base: u32,
    threads: usize,
    info: InfoMode,
) -> Vec<BenchRow> {
    let book = roster::address_book();
    ladder
        .iter()
        .map(|&opponent| {
            // Alternating entries put the candidate in each seat for half the drafts.
            let pairs = [(cand, opponent), (opponent, cand)];
            let (mut specs, pair_of) = build_specs_with(roster, games, wseed, seed_base, &pairs);
            apply_info_mode(&mut specs, &pair_of, info);
            let outcomes = run_games(&specs, &book, threads, false);

            let mut row =
                BenchRow { opponent, games: 0, drafts: 0, wins: 0, losses: 0, draws: 0 };
            for (i, outcome) in outcomes.iter().enumerate() {
                // pair 0 seats the candidate at p1, pair 1 at p0.
                let cand_seat = if pair_of[i] == 0 { 1u8 } else { 0u8 };
                row.games += 1;
                row.drafts += 1;
                // An engine panic surfaces as Err; count it with the draws
                // rather than silently crediting either side.
                match outcome.as_ref().ok().and_then(|o| o.winner_seat) {
                    Some(s) if s == cand_seat => row.wins += 1,
                    Some(_) => row.losses += 1,
                    None => row.draws += 1,
                }
            }
            row
        })
        .collect()
}

/// Score `cand` against every opponent in `ladder` (doubles).
///
/// Independent drafts, one per game, with the candidate's seat alternating
/// across games. Deliberately NOT the matched-pair construction used by
/// `doubles_ab_winrate`: replaying each draft with the pilots swapped buys
/// precision by halving the number of distinct battles, which is the right
/// trade for "is this tweak better" and the wrong one for a ladder.
pub fn bench_doubles(
    roster: &Roster,
    cand: &'static str,
    ladder: &[&'static str],
    games: usize,
    wseed: u32,
    seed_base: u32,
    threads: usize,
) -> Vec<BenchRow> {
    let book = roster::address_book();
    ladder
        .iter()
        .map(|&opponent| {
            let mut rng = Wrand::new(wseed);
            let mut specs = Vec::with_capacity(games);
            for i in 0..games {
                let (p0_team, p0_ids) = draw_built_team(roster, &mut rng);
                let (p1_team, p1_ids) = draw_built_team(roster, &mut rng);
                // Alternate which seat the candidate pilots, one fresh draft each.
                let (c0, c1) = if i % 2 == 0 {
                    (DoublesSideCfg { bot: opponent, ..Default::default() },
                     DoublesSideCfg { bot: cand, ..Default::default() })
                } else {
                    (DoublesSideCfg { bot: cand, ..Default::default() },
                     DoublesSideCfg { bot: opponent, ..Default::default() })
                };
                specs.push(doubles_spec(
                    seed_base.wrapping_add(i as u32),
                    p0_team, p0_ids, c0,
                    p1_team, p1_ids, c1,
                ));
            }
            let outcomes = run_doubles_games(&specs, &book, threads);
            let mut row = BenchRow { opponent, games: 0, drafts: 0, wins: 0, losses: 0, draws: 0 };
            for (i, o) in outcomes.iter().enumerate() {
                let cand_seat = if i % 2 == 0 { 1u8 } else { 0u8 };
                row.games += 1;
                row.drafts += 1;
                match o.winner_side {
                    Some(sd) if sd == cand_seat => row.wins += 1,
                    Some(_) => row.losses += 1,
                    None => row.draws += 1,
                }
            }
            row
        })
        .collect()
}

/// Doubles paired A/B: candidate and baseline each pilot both sides of every draft against
/// `opp` on the same teams and seed. Per-draft differences give the paired interval.
pub fn doubles_paired_ab(
    roster: &Roster,
    cand: DoublesSideCfg,
    base: DoublesSideCfg,
    opp: DoublesSideCfg,
    drafts: usize,
    wseed: u32,
    seed_base: u32,
    threads: usize,
) -> crate::study::Paired {
    let book = roster::address_book();
    let mut rng = Wrand::new(wseed);
    let mut specs = Vec::with_capacity(drafts * 4);
    for i in 0..drafts {
        let (t0, i0) = draw_built_team(roster, &mut rng);
        let (t1, i1) = draw_built_team(roster, &mut rng);
        for cfg in [cand, base] {
            // Config under test on side 1, then on side 0; teams stay on their sides.
            specs.push(doubles_spec(seed_base.wrapping_add(i as u32), t0.clone(), i0.clone(), opp, t1.clone(), i1.clone(), cfg));
            specs.push(doubles_spec(seed_base.wrapping_add(i as u32), t0.clone(), i0.clone(), cfg, t1.clone(), i1.clone(), opp));
        }
    }
    let out = run_doubles_games(&specs, &book, threads);
    let mut r = crate::study::Paired { drafts, ..Default::default() };
    for d in 0..drafts {
        let (mut c, mut b, mut cd, mut bd) = (0.0, 0.0, 0.0, 0.0);
        for k in 0..4 {
            let seat = if k % 2 == 0 { 1u8 } else { 0u8 };
            let o = &out[d * 4 + k];
            let s = match o.winner_side {
                Some(w) if w == seat => 1.0,
                Some(_) => 0.0,
                None => 0.5,
            };
            let draw = o.winner_side.is_none();
            let sdl = if draw { 0.0 } else { s };
            if k < 2 {
                c += s;
                cd += sdl;
                r.cand_draws += draw as u32;
            } else {
                b += s;
                bd += sdl;
                r.base_draws += draw as u32;
            }
        }
        r.cand_score += c;
        r.base_score += b;
        r.diffs.push((c - b) / 2.0);
        r.diffs_dl.push((cd - bd) / 2.0);
    }
    r
}

/// Doubles lane diagnostic: `cfg` against `opp` with the config on each side of every draft.
/// Per game: (config won? Some(true/false), None on a draw), turns, max |boost|, max stamina.
pub fn doubles_probe(
    roster: &Roster,
    cfg: DoublesSideCfg,
    opp: DoublesSideCfg,
    drafts: usize,
    wseed: u32,
    seed_base: u32,
    threads: usize,
) -> Vec<(Option<bool>, u32, f64, i64)> {
    let book = roster::address_book();
    let mut rng = Wrand::new(wseed);
    let mut specs = Vec::with_capacity(drafts * 2);
    for i in 0..drafts {
        let (t0, i0) = draw_built_team(roster, &mut rng);
        let (t1, i1) = draw_built_team(roster, &mut rng);
        specs.push((doubles_spec(seed_base.wrapping_add(i as u32), t0.clone(), i0.clone(), opp, t1.clone(), i1.clone(), cfg), 1u8));
        specs.push((doubles_spec(seed_base.wrapping_add(i as u32), t0, i0, cfg, t1, i1, opp), 0u8));
    }
    let next = std::sync::atomic::AtomicUsize::new(0);
    let out = std::sync::Mutex::new(vec![None; specs.len()]);
    std::thread::scope(|sc| {
        for _ in 0..threads {
            sc.spawn(|| loop {
                let i = next.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
                if i >= specs.len() {
                    break;
                }
                let (spec, seat) = &specs[i];
                let r = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                    crate::doubles::doubles_lane_extremes(spec, &book)
                }));
                let row = match r {
                    Ok((o, b, s)) => (o.winner_side.map(|w| w == *seat), o.turns, b, s),
                    Err(_) => (None, 0, 0.0, 0),
                };
                out.lock().unwrap()[i] = Some(row);
            });
        }
    });
    out.into_inner().unwrap().into_iter().map(|r| r.unwrap()).collect()
}
