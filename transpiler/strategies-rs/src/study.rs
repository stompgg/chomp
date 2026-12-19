//! Studies: a declarative experiment ([`Study`]: draft shape, batch size and seeds, field,
//! information mode, workers), and the bench row reducer.

use std::collections::HashMap;

use chomp_rt::Address;

use crate::bot::{BattleMode, InfoMode};
use crate::cli::{arg, arg_u, chomp_root, has, threads};
use crate::draft::{apply_info_mode, field, persona_team_set, rotation, seat_fixed_team, FixedTeam};
use crate::persona::Style;
use crate::roster::{address_book, load_roster, Roster};
use crate::sim::Field;
use crate::game::{play, run_batch, Match, Outcome, Pilot};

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
    /// `--team set:PERSONA`: the candidate plays game `i` with `cand_teams[i]` (a persona team set,
    /// `draft::persona_team_set`); the opponent keeps the draft's p0 team.
    pub cand_teams: Option<Vec<FixedTeam>>,
}

impl Study {
    /// From the common flags: `--mode singles|doubles --games N --seed S --seed-base B --threads T
    /// --rotate --field F --info I`.
    pub fn from_args(args: &[String], default_games: usize) -> Study {
        let mode = match arg(args, "--mode").as_deref() {
            None | Some("singles") => BattleMode::Singles,
            Some("doubles") => BattleMode::Doubles,
            Some(m) => panic!("--mode: singles | doubles (got {m})"),
        };
        Study {
            roster: load_roster(&chomp_root()),
            book: address_book(),
            mode,
            games: arg_u(args, "--games", default_games as u64) as usize,
            seed: arg_u(args, "--seed", 0xbeefcafe) as u32,
            seed_base: arg_u(args, "--seed-base", 10_000) as u32,
            threads: threads(args),
            rotate: has(args, "--rotate"),
            field: arg(args, "--field").map(|v| Field::parse(&v).expect("--field: none | flux | elemental | unstable")).unwrap_or(Field::None),
            info: arg(args, "--info").map(|v| InfoMode::parse(&v).expect("--info: blind | rotate | cand")).unwrap_or(InfoMode::Blind),
            cand_teams: None,
        }
        .with_team_set(arg(args, "--team").as_deref())
    }

    /// Apply `--team set:PERSONA` (absent or `drafted` keeps the drafted teams).
    fn with_team_set(mut self, team: Option<&str>) -> Study {
        if let Some(t) = team.filter(|&t| t != "drafted") {
            let name = t.strip_prefix("set:").unwrap_or_else(|| panic!("--team takes set:PERSONA or drafted, got {t}"));
            self.cand_teams = Some(match (Style::parse(name), crate::duo::Duo::parse(name)) {
                (Some(Style::Plan(persona)), _) => persona_team_set(&self.roster, persona, self.games, self.seed),
                (_, Some(duo)) if duo.set_score().is_some() => crate::draft::team_set(&self.roster, &duo.set_score().unwrap(), self.games, self.seed),
                _ => match crate::solo::Solo::parse(name).and_then(|s| s.set_score()) {
                    Some(score) => crate::draft::team_set(&self.roster, &score, self.games, self.seed),
                    None => panic!("--team set:{name}: not a plan persona or a persona with a set"),
                },
            });
        }
        self
    }

    pub fn doubles(&self) -> bool {
        self.mode == BattleMode::Doubles
    }

    /// The random field rotated through physical [p0, p1] `pairs`, with the study's field and
    /// information mode stamped on.
    pub fn basket(&self, pairs: &[[Pilot; 2]]) -> Vec<Match> {
        let mut m = rotation(field(&self.roster, self.games, self.seed, self.rotate), self.seed_base, self.mode, pairs);
        m.iter_mut().for_each(|g| g.field = self.field);
        m.iter_mut().for_each(|g| crate::draft::equip_pilot_loadouts(&self.roster, g));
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
/// ([`crate::events`]) is appended to the buffer; with `audit` = (first game id, buffer), each
/// game's fizzle audit ([`crate::fizzle::Audit`]).
pub fn bench(st: &Study, cand: Pilot, opp: Pilot, events: Option<(usize, &mut String)>, audit: Option<(usize, &mut String)>) -> BenchRow {
    let mut matches = st.basket(&[[opp, cand], [cand, opp]]);
    if let Some(teams) = &st.cand_teams {
        for (i, (m, t)) in matches.iter_mut().zip(teams).enumerate() {
            seat_fixed_team(m, if i % 2 == 0 { 1 } else { 0 }, t);
        }
    }
    let outcomes = if events.is_none() && audit.is_none() {
        st.outcomes(&matches)
    } else {
        let first = events.as_ref().map(|e| e.0).or(audit.as_ref().map(|a| a.0)).unwrap_or(0);
        let (outcomes, text, audited) =
            crate::events::play_observed(&matches, first, &st.book, st.threads, events.is_some(), audit.is_some());
        if let Some((_, buf)) = events {
            buf.push_str(&text);
        }
        if let Some((_, buf)) = audit {
            buf.push_str(&audited);
        }
        outcomes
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

