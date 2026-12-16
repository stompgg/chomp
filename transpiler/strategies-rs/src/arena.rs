//! Standalone pure-Rust arena — the FFI-free replacement for the TS batch benchmark. Draws random
//! 4v4 teams (port of workload.ts), runs the strategy-pair matchups through the native engine, and
//! aggregates win rates. No bun, no chomp_run_games.

use chomp_engine::Structs::Mon;
use crate::doubles::{run_doubles_games, Difficulty, DoublesEvalW, DoublesSpec};
use crate::bot::InfoMode;
use crate::evaluator::DEFAULT_WEIGHTS;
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

/// Play `games` doubles matchups (DIFF_PAIRS rotation, two random team draws each) and tally per pair.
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

// ── One-mon drafts: a mon forced onto one side of every game ─────────────────

/// A draft carrying one mon on a known side: the per-mon diagnosis and kit tools (monprofile,
/// movevalue, mock --kit) all use it, so a mon accrues turns on every game.
pub struct MonDraft {
    pub seed: u32,
    /// The side carrying the mon (alternates game by game).
    pub mon_seat: u8,
    /// The mon's team position (uniform).
    pub mon_pos: usize,
    pub p0_ids: Vec<u32>,
    pub p1_ids: Vec<u32>,
}

/// `games` drafts with `mon_id` at a random position of three random teammates, on p0 for even
/// games and p1 for odd ones; the opposing team is four random mons other than it.
pub fn mon_drafts(roster: &Roster, mon_id: u32, games: usize, wseed: u32, seed_base: u32) -> Vec<MonDraft> {
    let mut rng = Wrand::new(wseed);
    let others: Vec<u32> = roster.mons.iter().map(|m| m.id).filter(|&id| id != mon_id).collect();
    let mut out = Vec::with_capacity(games);
    for i in 0..games {
        let mut pool = others.clone();
        let mut mine: Vec<u32> =
            (0..TEAM_SIZE - 1).map(|_| pool.remove((rng.next() * pool.len() as f64) as usize)).collect();
        let pos = ((rng.next() * TEAM_SIZE as f64) as usize).min(TEAM_SIZE - 1);
        mine.insert(pos, mon_id);
        let mut pool = others.clone();
        let theirs: Vec<u32> = (0..TEAM_SIZE).map(|_| pool.remove((rng.next() * pool.len() as f64) as usize)).collect();
        let mon_seat = (i % 2) as u8;
        let (p0_ids, p1_ids) = if mon_seat == 0 { (mine, theirs) } else { (theirs, mine) };
        out.push(MonDraft { seed: seed_base.wrapping_add(i as u32), mon_seat, mon_pos: pos, p0_ids, p1_ids });
    }
    out
}

/// The blind self-play spec for a [`MonDraft`] under `pilot`, with default loadouts — or `kit` in
/// place of the drafted mon's.
pub fn mon_draft_spec(roster: &Roster, d: &MonDraft, pilot: BotName, kit: Option<&Mon>) -> GameSpec {
    let team = |ids: &[u32], mon_side: bool| -> Vec<Mon> {
        ids.iter()
            .enumerate()
            .map(|(k, &id)| match kit {
                Some(m) if mon_side && k == d.mon_pos => m.clone(),
                _ => build_team_mon(roster.mon_by_id(id).expect("drafted mon id in roster")),
            })
            .collect()
    };
    GameSpec {
        seed: d.seed,
        max_turns: MAX_TURNS,
        mons_per_team: TEAM_SIZE as u64,
        p0_team: team(&d.p0_ids, d.mon_seat == 0),
        p1_team: team(&d.p1_ids, d.mon_seat == 1),
        p0_ids: d.p0_ids.clone(),
        p1_ids: d.p1_ids.clone(),
        field: Field::None,
        p0_strategy: pilot,
        p1_strategy: pilot,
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

/// Doubles direct head-to-head: every draft played twice on the same teams and seed, with the
/// candidate on side 1 and then side 0. Scored like `study::h2h_blind` (the paired difference is
/// the candidate's per-draft share minus the even split).
pub fn doubles_h2h(
    roster: &Roster,
    cand: DoublesSideCfg,
    base: DoublesSideCfg,
    drafts: usize,
    wseed: u32,
    seed_base: u32,
    threads: usize,
) -> crate::study::Paired {
    let book = roster::address_book();
    let mut rng = Wrand::new(wseed);
    let mut specs = Vec::with_capacity(drafts * 2);
    for i in 0..drafts {
        let (t0, i0) = draw_built_team(roster, &mut rng);
        let (t1, i1) = draw_built_team(roster, &mut rng);
        specs.push(doubles_spec(seed_base.wrapping_add(i as u32), t0.clone(), i0.clone(), base, t1.clone(), i1.clone(), cand));
        specs.push(doubles_spec(seed_base.wrapping_add(i as u32), t0, i0, cand, t1, i1, base));
    }
    let out = run_doubles_games(&specs, &book, threads);
    let mut r = crate::study::Paired { drafts, ..Default::default() };
    let score = |w: Option<u8>, seat: u8| match w {
        Some(s) if s == seat => 1.0,
        Some(_) => 0.0,
        None => 0.5,
    };
    for d in 0..drafts {
        let (wa, wb) = (out[d * 2].winner_side, out[d * 2 + 1].winner_side);
        let (a, b) = (score(wa, 1), score(wb, 0));
        r.cand_draws += wa.is_none() as u32 + wb.is_none() as u32;
        r.cand_score += a + b;
        r.base_score += 2.0 - a - b;
        r.diffs.push((a + b) / 2.0 - 0.5);
    }
    r
}
