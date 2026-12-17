//! Studies: a declarative experiment ([`Study`]: draft shape, batch size and seeds, field,
//! information mode, workers), and the bench row reducer.

use std::collections::HashMap;

use chomp_rt::Address;

use crate::bot::{BattleMode, InfoMode};
use crate::cli::{arg, arg_u, chomp_root, has, threads};
use crate::draft::{apply_info_mode, field, rotation};
use crate::probe::{run, Probe};
use crate::roster::{address_book, load_roster, Roster};
use crate::sim::Field;
use crate::game::{Match, Outcome, Pilot};
use crate::probe::run_plain;

/// A declarative experiment over the random field (or one-mon drafts): pilots come per call,
/// reducers fold what [`Study::run`] returns.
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
        }
    }

    pub fn doubles(&self) -> bool {
        self.mode == BattleMode::Doubles
    }

    /// The random field rotated through physical [p0, p1] `pairs`, with the study's field and
    /// information mode stamped on.
    pub fn basket(&self, pairs: &[[Pilot; 2]]) -> Vec<Match> {
        let mut m = rotation(field(&self.roster, self.games, self.seed, self.rotate), self.seed_base, self.mode, pairs);
        m.iter_mut().for_each(|g| g.field = self.field);
        apply_info_mode(&mut m, pairs.len(), self.info);
        m
    }

    pub fn run<'m, P: Probe>(&self, matches: &'m [Match], make: impl Fn(&'m Match) -> P + Sync) -> Vec<Result<(Outcome, P::Rec), String>> {
        run(matches, &self.book, self.threads, make)
    }

    pub fn outcomes(&self, matches: &[Match]) -> Vec<Result<Outcome, String>> {
        run_plain(matches, &self.book, self.threads)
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
/// in the row's `errors`.
pub fn bench(st: &Study, cand: Pilot, opp: Pilot) -> BenchRow {
    let matches = st.basket(&[[opp, cand], [cand, opp]]);
    let mut row = BenchRow { opponent: opp.name, drafts: 0, wins: 0, losses: 0, draws: 0, errors: Vec::new() };
    for (i, o) in st.outcomes(&matches).iter().enumerate() {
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

/// Mean and standard error of the mean of `d` (sample variance). Empty gives (0, 0); a single
/// value has no spread estimate, so its error is 0.
pub fn mean_se(d: &[f64]) -> (f64, f64) {
    let m = d.iter().sum::<f64>() / d.len().max(1) as f64;
    if d.len() < 2 {
        return (m, 0.0);
    }
    let n = d.len() as f64;
    let var = d.iter().map(|x| (x - m) * (x - m)).sum::<f64>() / (n - 1.0);
    (m, (var / n).sqrt())
}
