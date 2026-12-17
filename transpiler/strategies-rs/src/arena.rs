//! Standalone pure-Rust arena — the FFI-free replacement for the TS batch benchmark. Draws random
//! 4v4 teams (port of workload.ts), runs the strategy-pair matchups through the native engine, and
//! aggregates win rates. No bun, no chomp_run_games.

use chomp_engine::Structs::Mon;
use crate::doubles::{run_doubles_games, Difficulty, DoublesSideCfg, DoublesSpec};
use crate::bot::InfoMode;
use crate::game::{run_games, BotName, GameSpec, SeatSpec};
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
    pub ids: Vec<u32>,
    pub mons: Vec<Mon>,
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
    Some(FixedTeam { ids, mons })
}

/// A persona's team set: one role-filling team (`role_team`, scored by how many of the persona's
/// plans it supports) per draft, reproducible from `wseed`.
pub fn persona_team_set(roster: &Roster, persona: crate::plans::Persona, drafts: usize, wseed: u32) -> Vec<FixedTeam> {
    let score = |t: &[crate::plans::Lanes]| persona.support(t).len();
    (0..drafts)
        .map(|d| {
            (0..10_000u32)
                .find_map(|k| role_team(roster, &mut crate::jsrng::derive(wseed ^ 0x5e75, (d as u32) * 10_000 + k), &score))
                .expect("set: no role-filling team")
        })
        .collect()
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

/// One drafted matchup: each side's mon ids and equipped mons.
#[derive(Clone)]
pub struct Draft {
    pub p0_ids: Vec<u32>,
    pub p1_ids: Vec<u32>,
    pub p0_team: Vec<Mon>,
    pub p1_team: Vec<Mon>,
}

/// `n` matched drafts from `wseed` (port of workload.ts's draw order: p0's team, then p1's). With
/// `rotate`, each drafted slot equips a uniform loadout from that mon's full 4-subset set instead
/// of catalog lanes 0-3; the loadout draw runs on its own rng stream, so the team draws stay
/// bit-identical to an unrotated run at the same seed.
pub fn draw_drafts(roster: &Roster, n: usize, wseed: u32, rotate: bool) -> Vec<Draft> {
    // Build each mon's loadout set once, then clone per draft.
    let table: std::collections::HashMap<u32, Vec<Mon>> = roster.mons.iter().map(|m| (m.id, loadouts(m))).collect();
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
    (0..n)
        .map(|_| {
            let p0_ids = draw_team(roster, &mut rng);
            let p1_ids = draw_team(roster, &mut rng);
            let p0_team = equip(&p0_ids, &mut lrng);
            let p1_team = equip(&p1_ids, &mut lrng);
            Draft { p0_ids, p1_ids, p0_team, p1_team }
        })
        .collect()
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

/// `build_specs_with` plus a `rotate` switch (see [`draw_drafts`]) and a battlefield `field`.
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
    let mut specs = Vec::with_capacity(games);
    let mut pair_of = Vec::with_capacity(games);
    for (i, Draft { p0_ids, p1_ids, p0_team, p1_team }) in draw_drafts(roster, games, wseed, rotate).into_iter().enumerate() {
        let pi = i % pairs.len();
        let (p1s, p0s) = pairs[pi];
        specs.push(GameSpec {
            seed: seed_base.wrapping_add(i as u32),
            max_turns: MAX_TURNS,
            mons_per_team: TEAM_SIZE as u64,
            p0_team,
            p1_team,
            p0_ids,
            p1_ids,
            field,
            p0: SeatSpec::new(p0s),
            p1: SeatSpec::new(p1s),
            peek_seat: None,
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
    let mut specs = Vec::with_capacity(games);
    let mut pair_of = Vec::with_capacity(games);
    for (i, d) in draw_drafts(roster, games, wseed, rotate).into_iter().enumerate() {
        let pi = i % DIFF_PAIRS.len();
        let (p1d, p0d) = DIFF_PAIRS[pi];
        specs.push(doubles_spec(
            seed_base.wrapping_add(i as u32),
            d,
            DoublesSideCfg { difficulty: p0d, depth: search_depth, ..Default::default() },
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

/// A DoublesSpec for one draft and its two side configs.
fn doubles_spec(seed: u32, d: Draft, p0: DoublesSideCfg, p1: DoublesSideCfg) -> DoublesSpec {
    let Draft { p0_ids, p1_ids, p0_team, p1_team } = d;
    DoublesSpec {
        seed,
        max_turns: MAX_TURNS,
        mons_per_team: TEAM_SIZE as u64,
        p0_team,
        p1_team,
        p0_ids,
        p1_ids,
        p0,
        p1,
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
        p0: SeatSpec::new(pilot),
        p1: SeatSpec::new(pilot),
        peek_seat: None,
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
    let drafts = draw_drafts(roster, games, wseed, false);
    ladder
        .iter()
        .map(|&opponent| {
            let mut specs = Vec::with_capacity(games);
            for (i, d) in drafts.iter().enumerate() {
                // Alternate which seat the candidate pilots, one fresh draft each.
                let (c0, c1) = if i % 2 == 0 {
                    (DoublesSideCfg { bot: opponent, ..Default::default() },
                     DoublesSideCfg { bot: cand, ..Default::default() })
                } else {
                    (DoublesSideCfg { bot: cand, ..Default::default() },
                     DoublesSideCfg { bot: opponent, ..Default::default() })
                };
                specs.push(doubles_spec(seed_base.wrapping_add(i as u32), d.clone(), c0, c1));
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
    let mut specs = Vec::with_capacity(drafts * 4);
    for (i, d) in draw_drafts(roster, drafts, wseed, false).into_iter().enumerate() {
        for cfg in [cand, base] {
            // Config under test on side 1, then on side 0; teams stay on their sides.
            specs.push(doubles_spec(seed_base.wrapping_add(i as u32), d.clone(), opp, cfg));
            specs.push(doubles_spec(seed_base.wrapping_add(i as u32), d.clone(), cfg, opp));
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
    let mut specs = Vec::with_capacity(drafts * 2);
    for (i, d) in draw_drafts(roster, drafts, wseed, false).into_iter().enumerate() {
        specs.push(doubles_spec(seed_base.wrapping_add(i as u32), d.clone(), base, cand));
        specs.push(doubles_spec(seed_base.wrapping_add(i as u32), d, cand, base));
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
