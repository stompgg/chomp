//! Draft distributions: who plays which mons. Team draws are a faithful port of munch's
//! `workload.ts`, so a seed draws the same teams there and here, whoever pilots them.

use std::collections::HashMap;

use chomp_engine::Structs::Mon;

use crate::bot::{BattleMode, InfoMode};
use crate::config::Pilot;
use crate::game::Match;
use crate::roster::{Roster, RosterMon};

pub const TEAM_SIZE: usize = 4;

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
    pub fn pick(&mut self, n: usize) -> usize {
        (self.next() * n as f64) as usize
    }
}

/// Draw TEAM_SIZE distinct mon ids — port of workload.ts:drawTeam.
pub fn draw_team(roster: &Roster, rng: &mut Wrand) -> Vec<u32> {
    draw_ids(roster, TEAM_SIZE, rng)
}

/// Draw `n` distinct mon ids.
pub fn draw_ids(roster: &Roster, n: usize, rng: &mut Wrand) -> Vec<u32> {
    let mut pool: Vec<u32> = roster.mons.iter().map(|m| m.id).collect();
    (0..n).map(|_| pool.remove(rng.pick(pool.len()))).collect()
}

/// Default loadout: the first up-to-4 catalog lanes (level-0 moves), padded to 4 by repeating the
/// last (duplicate lanes are inert). Mirrors buildTeamMon with `equip = undefined`.
pub fn build_team_mon(m: &RosterMon) -> Mon {
    equip_lanes(m, &(0..m.catalog.len().min(4)).collect::<Vec<_>>())
}

/// Every legal 4-move loadout for a mon: each 4-subset of its catalog, in lane order. A catalog of
/// 4 or fewer yields exactly [`build_team_mon`].
pub fn loadouts(m: &RosterMon) -> Vec<Mon> {
    if m.catalog.len() <= 4 {
        return vec![build_team_mon(m)];
    }
    combos(m.catalog.len(), 4)
        .into_iter()
        .map(|pick| equip_lanes(m, &pick))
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
#[cfg(test)]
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

/// Re-equip each seat from its pilot's own loadouts, for draft `draft` of the study seeded `wseed`:
/// the loadouts a value persona pins (`Policy::loadout`), then a promoted persona's pool
/// (`Policy::pool`, drawn by [`Pool::equip`]). The drafted mons stay, only their 4-move loadouts
/// change (an on-chain CPU team pins any loadout via `moveSelections`).
pub fn equip_pilot_loadouts(roster: &Roster, m: &mut Match, wseed: u32, draft: usize) {
    for seat in 0..2 {
        equip_seat(roster, m.pilots[seat], &m.ids[seat], &mut m.teams[seat], wseed, draft);
    }
}

/// One seat of [`equip_pilot_loadouts`]: `pilot`'s pinned loadouts, then its pool, on `team`.
pub fn equip_seat(roster: &Roster, pilot: Pilot, ids: &[u32], team: &mut [Mon], wseed: u32, draft: usize) {
    for (k, id) in ids.iter().enumerate() {
        let Some(rm) = roster.mon_by_id(*id) else { continue };
        if let Some(ix) = pilot.policy.loadout(rm) {
            team[k] = equip_lanes(rm, &ix);
        }
    }
    if let Some(spec) = pilot.policy.pool() {
        let pool = Pool::parse(roster, spec).unwrap_or_else(|e| panic!("{}'s pool: {e}", pilot.name));
        pool.equip_team(roster, ids, team, wseed, draft);
    }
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

/// A loadout pool: per pooled mon, a list of requirements, each with the loadouts (catalog indices,
/// catalog order) that satisfy it. Each draft, every pooled mon on a seat draws one requirement
/// uniformly (no draw when there is only one), then a loadout uniformly among those satisfying it;
/// mons outside the pool keep the loadout they had (drafted, rotated or pinned). A promoted persona
/// carries its pool in its policy (`Policy::pool`); `bench --pool FILE` re-equips the candidate's
/// seat from a pool file on top of that.
///
/// Text format, one mon per line (`#` starts a comment), requirements separated by `|`:
/// `Aurox: Big Bellow + Bull Rush | default`. A requirement is `default` (the first four catalog
/// moves), `any` (every 4-subset of the catalog), or moves joined by `+` that the loadout must hold
/// (all four named: exactly that loadout).
pub struct Pool {
    by_id: HashMap<u32, Vec<Vec<Vec<usize>>>>,
}

impl Pool {
    pub fn parse(roster: &Roster, text: &str) -> Result<Pool, String> {
        let mut by_id = HashMap::new();
        for line in text.lines() {
            let line = line.split('#').next().unwrap_or("").trim();
            if line.is_empty() {
                continue;
            }
            let (name, reqs) = line.split_once(':').ok_or_else(|| format!("pool line without ':': {line}"))?;
            let m = roster.mons.iter().find(|m| m.name == name.trim()).ok_or_else(|| format!("pool: unknown mon {:?}", name.trim()))?;
            let all: Vec<Vec<usize>> = if m.catalog.len() <= 4 { vec![(0..m.catalog.len()).collect()] } else { combos(m.catalog.len(), 4) };
            let mut out = Vec::new();
            for req in reqs.split('|').map(str::trim) {
                let ok: Vec<Vec<usize>> = match req {
                    "default" => vec![(0..m.catalog.len().min(4)).collect()],
                    "any" => all.clone(),
                    _ => {
                        let need: Vec<usize> = req
                            .split('+')
                            .map(|mv| m.catalog.iter().position(|c| c.name == mv.trim()).ok_or_else(|| format!("pool: {} has no move {:?}", m.name, mv.trim())))
                            .collect::<Result<_, _>>()?;
                        all.iter().filter(|ix| need.iter().all(|n| ix.contains(n))).cloned().collect()
                    }
                };
                if ok.is_empty() {
                    return Err(format!("pool: no {} loadout satisfies {req:?}", m.name));
                }
                out.push(ok);
            }
            if by_id.insert(m.id, out).is_some() {
                return Err(format!("pool: {} listed twice", m.name));
            }
        }
        Ok(Pool { by_id })
    }

    /// Read a pool file (panics with the path on a bad file).
    pub fn load(roster: &Roster, path: &str) -> Pool {
        let text = std::fs::read_to_string(path).unwrap_or_else(|e| panic!("--pool {path}: {e}"));
        Pool::parse(roster, &text).unwrap_or_else(|e| panic!("--pool {path}: {e}"))
    }

    /// Re-equip `seat`'s pooled mons for draft `draft` of the study seeded `wseed`. The draw is on a
    /// stream of its own keyed by (`wseed`, `draft`) alone: every pilot on this pool equips the same
    /// loadouts on a draft, whatever the opponent, the seat or the game seed, and the team draft is
    /// untouched.
    pub fn equip(&self, roster: &Roster, m: &mut Match, seat: usize, wseed: u32, draft: usize) {
        self.equip_team(roster, &m.ids[seat], &mut m.teams[seat], wseed, draft);
    }

    /// [`Pool::equip`] on one team and its ids.
    pub fn equip_team(&self, roster: &Roster, ids: &[u32], team: &mut [Mon], wseed: u32, draft: usize) {
        let mut s = (wseed ^ 0x5bd1_e995).wrapping_mul(0x0100_0193) ^ (draft as u32).wrapping_add(1).wrapping_mul(0x9e37_79b9);
        if s == 0 {
            s = 1;
        }
        let mut rng = Wrand::new(s);
        for _ in 0..4 {
            rng.next();
        }
        for (k, id) in ids.iter().enumerate() {
            let (Some(rm), Some(reqs)) = (roster.mon_by_id(*id), self.by_id.get(id)) else { continue };
            let req = if reqs.len() > 1 { &reqs[rng.pick(reqs.len())] } else { &reqs[0] };
            let ix = &req[rng.pick(req.len())];
            team[k] = equip_lanes(rm, ix);
        }
    }
}

/// `rm` equipped with the catalog lanes `ix`, padded to 4 by repeating the last.
pub fn equip_lanes(rm: &RosterMon, ix: &[usize]) -> Mon {
    let mut moves: Vec<_> = ix.iter().map(|&j| rm.catalog[j].word).collect();
    while moves.len() < 4 {
        moves.push(*moves.last().unwrap());
    }
    Mon { stats: rm.stats, ability: rm.ability, moves }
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
    use std::collections::HashSet;

    /// Each mon's loadout set is exactly C(catalog, 4), and every catalog move reaches some loadout.
    #[test]
    fn loadouts_cover_every_catalog_move() {
        let roster = crate::testutil::roster();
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

    /// A pool equips only loadouts satisfying a drawn requirement, the same ones whichever pilot
    /// sits on the seat, and leaves unpooled mons and the other seat alone.
    #[test]
    fn pool_equips_matching_loadouts_independent_of_pilot() {
        let roster = crate::testutil::roster();
        let pool = Pool::parse(roster, "Aurox: Big Bellow + Bull Rush | default # comment\nXmon: Invoke Taboo\n").unwrap();
        assert!(Pool::parse(roster, "Aurox: Hydro Pump").is_err());
        assert!(Pool::parse(roster, "Aurox: default\nAurox: any").is_err());
        let name = |w| crate::roster::move_name_of(w).unwrap_or("?");
        let pilots = |a: &str, b: &str| [crate::config::Pilot::named(a), crate::config::Pilot::named(b)];
        let a = rotation(field(roster, 400, 7, false), 10_000, BattleMode::Singles, &[pilots("search-shipped", "brawler")]);
        let b = rotation(field(roster, 400, 7, false), 20_000, BattleMode::Singles, &[pilots("search-shipped", "search-shipped")]);
        let (mut seen_bellow, mut seen_default) = (false, false);
        for (d, (mut x, mut y)) in a.into_iter().zip(b).enumerate() {
            let other = x.teams[0].clone();
            pool.equip(roster, &mut x, 1, 7, d);
            pool.equip(roster, &mut y, 1, 7, d);
            let moves = |t: &[Mon]| t.iter().map(|m| m.moves.clone()).collect::<Vec<_>>();
            assert_eq!(moves(&x.teams[1]), moves(&y.teams[1]), "draft {d}: the draw depends on the pilot or the game seed");
            assert_eq!(moves(&x.teams[0]), moves(&other), "draft {d}: the other seat changed");
            for (id, mon) in x.ids[1].iter().zip(&x.teams[1]) {
                let rm = roster.mon_by_id(*id).unwrap();
                let names: Vec<&str> = mon.moves.iter().map(|w| name(*w)).collect();
                match rm.name.as_str() {
                    "Xmon" => assert!(names.contains(&"Invoke Taboo")),
                    "Aurox" if names.contains(&"Big Bellow") => {
                        assert!(names.contains(&"Bull Rush"));
                        seen_bellow = true
                    }
                    "Aurox" => {
                        assert_eq!(mon.moves, build_team_mon(rm).moves);
                        seen_default = true
                    }
                    _ => assert_eq!(mon.moves, build_team_mon(rm).moves),
                }
            }
        }
        assert!(seen_bellow && seen_default, "both Aurox requirements should be drawn");
    }

    /// Rotation leaves the team draft untouched (matched drafts) but does vary the equipped moves.
    #[test]
    fn rotation_preserves_drafts_and_varies_loadouts() {
        let roster = crate::testutil::roster();
        let plain = field(roster, 300, 0xbeefcafe, false);
        let rot = field(roster, 300, 0xbeefcafe, true);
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
