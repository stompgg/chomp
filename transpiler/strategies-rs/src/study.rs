//! Studies: a declarative experiment ([`Study`]: draft shape, batch size and seeds, field,
//! information mode, workers), and the bench row reducer.

use std::collections::HashMap;

use chomp_rt::Address;

use crate::bot::{BattleMode, InfoMode};
use crate::cli::{arg, arg_u, chomp_root, has, threads};
use crate::draft::{apply_info_mode, equip_pilot_loadouts, field, rotation, Pool};
use crate::roster::{address_book, load_roster, Roster};
use crate::sim::Field;
use crate::config::Pilot;
use crate::game::{play, run_batch, Match, Outcome};

/// A declarative experiment over the random field: pilots come per call, reducers fold what
/// [`Study::outcomes`] returns.
pub struct Study {
    pub roster: Roster,
    pub book: HashMap<String, Address>,
    pub mode: BattleMode,
    pub games: usize,
    pub seed: u32,
    pub seed_base: u32,
    pub threads: usize,
    /// Equip each drafted slot with a uniform 4-subset of its catalog instead of lanes 0-3.
    pub rotate: bool,
    pub field: Field,
    pub info: InfoMode,
    /// `--pool FILE`: the candidate's pooled mons draw their loadouts from this pool
    /// (`draft::Pool`), per draft, over whatever loadout they had; the opponent keeps its own.
    pub pool: Option<Pool>,
    /// `--drafted-loadouts`: no pilot equips its own loadouts (`Policy::loadout` pins and
    /// `Policy::pool` pools are ignored); `--pool` still applies.
    pub drafted_loadouts: bool,
}

impl Study {
    /// From the common flags: `--mode singles|doubles --games N --seed S --seed-base B --threads T
    /// --rotate --field F --info I --pool FILE --drafted-loadouts`.
    pub fn from_args(args: &[String], default_games: usize) -> Study {
        let mode = match arg(args, "--mode").as_deref() {
            None | Some("singles") => BattleMode::Singles,
            Some("doubles") => BattleMode::Doubles,
            Some(m) => panic!("--mode: singles | doubles (got {m})"),
        };
        let roster = load_roster(&chomp_root());
        let pool = arg(args, "--pool").map(|p| Pool::load(&roster, &p));
        Study {
            roster,
            book: address_book(),
            mode,
            games: arg_u(args, "--games", default_games as u64) as usize,
            seed: arg_u(args, "--seed", 0xbeefcafe) as u32,
            seed_base: arg_u(args, "--seed-base", 10_000) as u32,
            threads: threads(args),
            rotate: has(args, "--rotate"),
            field: arg(args, "--field").map(|v| Field::parse(&v).expect("--field: none | flux | elemental | unstable")).unwrap_or(Field::None),
            info: arg(args, "--info").map(|v| InfoMode::parse(&v).expect("--info: blind | rotate | cand")).unwrap_or(InfoMode::Blind),
            pool,
            drafted_loadouts: has(args, "--drafted-loadouts"),
        }
    }

    /// `bench`'s matches for `cand` against `opp` (the candidate on p1 for even games), with the
    /// `--pool` applied to the candidate's seat.
    pub fn bench_matches(&self, cand: Pilot, opp: Pilot) -> Vec<Match> {
        let mut matches = self.basket(&[[opp, cand], [cand, opp]]);
        if let Some(pool) = &self.pool {
            for (i, m) in matches.iter_mut().enumerate() {
                pool.equip(&self.roster, m, if i % 2 == 0 { 1 } else { 0 }, self.seed, i);
            }
        }
        matches
    }

    pub fn doubles(&self) -> bool {
        self.mode == BattleMode::Doubles
    }

    /// The random field rotated through physical [p0, p1] `pairs`, with the study's field and
    /// information mode stamped on, and each pilot's own loadouts equipped (match `i` is draft `i`;
    /// none with `--drafted-loadouts`).
    pub fn basket(&self, pairs: &[[Pilot; 2]]) -> Vec<Match> {
        let mut m = rotation(field(&self.roster, self.games, self.seed, self.rotate), self.seed_base, self.mode, pairs);
        m.iter_mut().for_each(|g| g.field = self.field);
        if !self.drafted_loadouts {
            m.iter_mut().enumerate().for_each(|(i, g)| equip_pilot_loadouts(&self.roster, g, self.seed, i));
        }
        apply_info_mode(&mut m, pairs.len(), self.info);
        m
    }

    /// Every match played, in match order; a panicking game is `Err`.
    pub fn outcomes(&self, matches: &[Match]) -> Vec<Result<Outcome, String>> {
        run_batch(matches, self.threads, |m| play(m, &self.book, &mut ()))
    }
}

/// One bot's record against one opponent, aggregated over BOTH seat orders. Seats are not
/// perfectly symmetric — mirror matchups sit a point or two off 50% — so each draft is played from
/// alternating sides, which cancels the seat term instead of leaving it in the reported number.
pub struct BenchRow {
    pub opponent: &'static str,
    /// Independent drafts (one game each); the interval depends on this number.
    pub drafts: u32,
    pub wins: u32,
    pub losses: u32,
    pub draws: u32,
    /// One line per game that errored (an engine panic, counted with the draws): enough to rerun
    /// that one game.
    pub errors: Vec<String>,
}

impl BenchRow {
    /// Win share over decisive games.
    pub fn win_rate(&self) -> f64 {
        let decisive = self.wins + self.losses;
        if decisive == 0 { 0.0 } else { self.wins as f64 / decisive as f64 }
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

/// Score `cand` against `opp` on the study's drafts, the candidate on p1 for even games and p0 for
/// odd ones. An engine panic counts with the draws rather than crediting either side, and is listed
/// in the row's `errors`. With `events` = (first game id, buffer), each game's event log
/// ([`crate::events`]) is appended to the buffer.
pub fn bench(st: &Study, cand: Pilot, opp: Pilot, events: Option<(usize, &mut String)>) -> BenchRow {
    let matches = st.bench_matches(cand, opp);
    let outcomes = match events {
        None => st.outcomes(&matches),
        Some((first, buf)) => {
            let (outcomes, text) = crate::events::play_logged(&matches, first, &st.book, st.threads);
            buf.push_str(&text);
            outcomes
        }
    };
    let mut row = BenchRow { opponent: opp.name, drafts: 0, wins: 0, losses: 0, draws: 0, errors: Vec::new() };
    for (i, o) in outcomes.iter().enumerate() {
        let cand_seat = if i % 2 == 0 { 1u8 } else { 0u8 };
        row.drafts += 1;
        if let Err(e) = o {
            let m = &matches[i];
            let peek = m.peek_seat.map_or("none".to_string(), |p| format!("p{p}"));
            row.errors.push(format!(
                "game {i} seed {} peek {peek} p0={} {:?} p1={} {:?}: {e}",
                m.seed, m.pilots[0].name, m.ids[0], m.pilots[1].name, m.ids[1]
            ));
        }
        match o.as_ref().ok().and_then(|o| o.winner) {
            Some(s) if s == cand_seat => row.wins += 1,
            Some(_) => row.losses += 1,
            None => row.draws += 1,
        }
    }
    row
}

