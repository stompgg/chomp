//! Draft distributions: who plays which mons. Team draws are a faithful port of munch's
//! `workload.ts`, so a seed draws the same teams there and here, whoever pilots them.

use std::collections::HashMap;

use chomp_engine::Structs::Mon;

use crate::bot::{BattleMode, InfoMode};
use crate::game::{Match, Pilot};
use crate::roster::{Roster, RosterMon};

pub const TEAM_SIZE: usize = 4;

/// The baseline singles basket, physical [p0, p1]; consecutive entries swap seats so a pair's
/// peek edge cancels when aggregated.
pub const STRAT_PAIRS: &[[&str; 2]] = &[
    ["heuristic", "heuristic"], ["greedy", "heuristic"], ["heuristic", "greedy"],
    ["greedy", "greedy"], ["greedy", "override"], ["heuristic", "override"],
];

/// The doubles difficulty basket, physical [p0, p1] — separates the tiers.
pub const DIFF_PAIRS: &[[&str; 2]] = &[
    ["doubles-hard", "doubles-hard"], ["doubles-medium", "doubles-hard"], ["doubles-easy", "doubles-hard"],
    ["doubles-medium", "doubles-medium"], ["doubles-easy", "doubles-medium"], ["doubles-easy", "doubles-easy"],
];

/// xorshift32 in [0,1) — a faithful port of workload.ts:makeWrand (the `>> 17` step is JS's signed
/// ToInt32 shift, hence the i32 cast).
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
    /// A uniform index below `n`.
    fn pick(&mut self, n: usize) -> usize {
        (self.next() * n as f64) as usize
    }
}

/// Draw TEAM_SIZE distinct mon ids — port of workload.ts:drawTeam.
pub fn draw_team(roster: &Roster, rng: &mut Wrand) -> Vec<u32> {
    let mut pool: Vec<u32> = roster.mons.iter().map(|m| m.id).collect();
    (0..TEAM_SIZE).map(|_| pool.remove(rng.pick(pool.len()))).collect()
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

/// Every legal 4-move loadout for a mon: each 4-subset of its catalog, in lane order. A catalog of
/// 4 or fewer yields exactly [`build_team_mon`].
pub fn loadouts(m: &RosterMon) -> Vec<Mon> {
    if m.catalog.len() <= 4 {
        return vec![build_team_mon(m)];
    }
    combos(m.catalog.len(), 4)
        .into_iter()
        .map(|pick| Mon { stats: m.stats.clone(), ability: m.ability, moves: pick.iter().map(|&i| m.catalog[i].word).collect() })
        .collect()
}

/// All k-subsets of 0..n (lexicographic).
pub fn combos(n: usize, k: usize) -> Vec<Vec<usize>> {
    let mut out = Vec::new();
    if k == 0 || k > n {
        return out;
    }
    let mut idx: Vec<usize> = (0..k).collect();
    loop {
        out.push(idx.clone());
        let mut i = k;
        loop {
            if i == 0 {
                return out;
            }
            i -= 1;
            if idx[i] != i + n - k {
                break;
            }
        }
        idx[i] += 1;
        for j in i + 1..k {
            idx[j] = idx[j - 1] + 1;
        }
    }
}

/// Default-loadout mons for a list of ids.
pub fn team(roster: &Roster, ids: &[u32]) -> Vec<Mon> {
    ids.iter().map(|&id| build_team_mon(roster.mon_by_id(id).expect("drafted mon id in roster"))).collect()
}

/// Both sides' mon ids and equipped mons (physical p0, p1).
#[derive(Clone)]
pub struct Draft {
    pub ids: [Vec<u32>; 2],
    pub teams: [Vec<Mon>; 2],
}

/// `n` independent random 4v4 drafts: p0's team then p1's from `wseed`. With `rotate`, each slot
/// equips a uniform loadout from its mon's full 4-subset set, drawn on a separate stream so the
/// team draft stays identical to an unrotated run at the same seed. (Callers that map an equipped
/// lane back to a move name must leave rotation off — the lane→catalog mapping is then per-game.)
pub fn field(roster: &Roster, n: usize, wseed: u32, rotate: bool) -> Vec<Draft> {
    let table: HashMap<u32, Vec<Mon>> = roster.mons.iter().map(|m| (m.id, loadouts(m))).collect();
    let mut rng = Wrand::new(wseed);
    let mut lrng = Wrand::new(wseed ^ 0x9e37_79b9);
    let mut equip = |ids: &[u32]| -> Vec<Mon> {
        ids.iter()
            .map(|id| {
                let opts = &table[id];
                let k = if rotate && opts.len() > 1 { lrng.pick(opts.len()) } else { 0 };
                opts[k.min(opts.len() - 1)].clone()
            })
            .collect()
    };
    (0..n)
        .map(|_| {
            let ids = [draw_team(roster, &mut rng), draw_team(roster, &mut rng)];
            let teams = [equip(&ids[0]), equip(&ids[1])];
            Draft { ids, teams }
        })
        .collect()
}

/// Match `i` plays draft `i` at seed `seed_base + i` with the physical [p0, p1] pilots
/// `pairs[i % len]`.
pub fn rotation(drafts: Vec<Draft>, seed_base: u32, mode: BattleMode, pairs: &[[Pilot; 2]]) -> Vec<Match> {
    drafts
        .into_iter()
        .enumerate()
        .map(|(i, d)| Match::new(seed_base.wrapping_add(i as u32), mode, d, pairs[i % pairs.len()]))
        .collect()
}

/// [`field`] drafts rotated through `pairs` — the standard batch most tools run.
pub fn basket(roster: &Roster, mode: BattleMode, n: usize, wseed: u32, seed_base: u32, pairs: &[[Pilot; 2]], rotate: bool) -> Vec<Match> {
    rotation(field(roster, n, wseed, rotate), seed_base, mode, pairs)
}

/// The doubles basket's pilots: the difficulty tiers, or (`depth` ≥ 1) the full-width doubles
/// search at that depth on every seat.
pub fn doubles_pilots(depth: u32) -> Vec<[Pilot; 2]> {
    let mut search = Pilot::named("doubles-search");
    search.cfg.search_depth = depth;
    if depth == 0 { named(DIFF_PAIRS) } else { vec![[search; 2]; DIFF_PAIRS.len()] }
}

/// Registry-named pairs as pilots with default tuning.
pub fn named(pairs: &[[&str; 2]]) -> Vec<[Pilot; 2]> {
    pairs.iter().map(|p| p.map(Pilot::named)).collect()
}

/// A fixed team for one seat: mon ids plus a pinned 4-move loadout per mon (on-chain CPU teams pin
/// any loadout via `moveSelections`; unlock levels don't apply).
#[derive(Clone)]
pub struct FixedTeam {
    pub ids: Vec<u32>,
    pub mons: Vec<Mon>,
}

/// A random team for a team set: `TEAM_SIZE` distinct mons, each with a loadout of any 4 of its
/// catalog moves (kept in catalog order). The loadouts maximise `score` (e.g. how many of a
/// persona's plans the team supports), ties going to the fewest moves off the default loadout.
/// None if no loadout scores above zero.
pub fn role_team(roster: &Roster, rng: &mut crate::jsrng::JsRng, score: &dyn Fn(&[crate::plans::Lanes]) -> usize) -> Option<FixedTeam> {
    let mut pool: Vec<&RosterMon> = roster.mons.iter().collect();
    let mut picked: Vec<&RosterMon> = Vec::new();
    while picked.len() < TEAM_SIZE && !pool.is_empty() {
        let i = crate::view::pick_uniform(pool.len(), rng)?;
        picked.push(pool.swap_remove(i));
    }
    // Per mon: every 4-move loadout as (catalog indices, moves off the default loadout).
    let options: Vec<Vec<(Vec<usize>, usize)>> = picked
        .iter()
        .map(|m| match m.catalog.len() {
            n if n <= 4 => vec![((0..n).collect(), 0)],
            n => combos(n, 4).into_iter().map(|ix| { let off = ix.iter().filter(|&&i| i >= 4).count(); (ix, off) }).collect(),
        })
        .collect();
    let lanes_of = |m: &RosterMon, ix: &[usize]| -> crate::plans::Lanes {
        std::array::from_fn(|k| ix.get(k).and_then(|&i| crate::roster::move_name_of(m.catalog[i].word)))
    };
    let mut best: Option<(usize, usize, Vec<usize>)> = None; // (score, swaps, choice per mon)
    let mut choice = vec![0usize; picked.len()];
    loop {
        let team: Vec<crate::plans::Lanes> = picked.iter().enumerate().map(|(i, m)| lanes_of(m, &options[i][choice[i]].0)).collect();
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

/// A persona's team set: one role-filling team ([`role_team`], scored by how many of the persona's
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
pub fn seat_fixed_team(m: &mut Match, seat: u8, team: &FixedTeam) {
    if seat == 0 {
        m.teams[1] = std::mem::replace(&mut m.teams[0], team.mons.clone());
        m.ids[1] = std::mem::replace(&mut m.ids[0], team.ids.clone());
    } else {
        m.teams[1] = team.mons.clone();
        m.ids[1] = team.ids.clone();
    }
}

/// Stamp the information mode across a rotation of `n_pairs` pilot pairs. Rotation counts
/// occurrences of each pair rather than raw index: the pair cycle and a plain `i % 2` share a
/// factor, which would pin every pair to one peek seat forever instead of alternating. `CandPeek`
/// gives the reveal to pair 0's p1 and pair 1's p0 (the candidate, in bench's seat swap).
pub fn apply_info_mode(matches: &mut [Match], n_pairs: usize, mode: InfoMode) {
    let mut seen = vec![0usize; n_pairs];
    for (i, m) in matches.iter_mut().enumerate() {
        let pair = i % n_pairs;
        m.peek_seat = match mode {
            InfoMode::Blind => None,
            InfoMode::CandPeek => Some(if pair == 0 { 1 } else { 0 }),
            InfoMode::RotatePeek => {
                seen[pair] += 1;
                Some(((seen[pair] - 1) % 2) as u8)
            }
        };
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::roster::load_roster;
    use std::collections::HashSet;

    /// Each mon's loadout set is exactly C(catalog, 4), and every catalog move reaches some loadout.
    #[test]
    fn loadouts_cover_every_catalog_move() {
        let roster = load_roster(&crate::cli::chomp_root());
        for m in &roster.mons {
            let ls = loadouts(m);
            let expected = if m.catalog.len() <= 4 { 1 } else { combos(m.catalog.len(), 4).len() };
            assert_eq!(ls.len(), expected, "{}: expected {expected} loadouts", m.name);
            assert!(ls.iter().all(|l| l.moves.len() == 4), "{}: loadout must equip 4 lanes", m.name);
            let seen: HashSet<_> = ls.iter().flat_map(|l| l.moves.iter().copied()).collect();
            for c in &m.catalog {
                assert!(seen.contains(&c.word), "{}: catalog move {} unreachable", m.name, c.name);
            }
        }
    }

    /// Rotation leaves the team draft untouched (matched drafts) but does vary the equipped moves.
    #[test]
    fn rotation_preserves_drafts_and_varies_loadouts() {
        let roster = load_roster(&crate::cli::chomp_root());
        let plain = field(&roster, 300, 0xbeefcafe, false);
        let rot = field(&roster, 300, 0xbeefcafe, true);
        for (a, b) in plain.iter().zip(rot.iter()) {
            assert_eq!(a.ids, b.ids, "rotation must not disturb the draft");
        }
        let variants = |ds: &[Draft]| -> usize {
            let mut s: HashSet<(u32, Vec<chomp_rt::U256>)> = HashSet::new();
            for d in ds {
                for side in 0..2 {
                    for (id, mon) in d.ids[side].iter().zip(d.teams[side].iter()) {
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
