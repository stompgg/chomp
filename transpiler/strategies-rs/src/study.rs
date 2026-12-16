//! Paired A/B harness for evaluator and opponent-model studies of the singles Hell search.
//!
//! Every draft is played four times on the same teams and seed: candidate and baseline each
//! pilot both seats against the same opponent. Per-draft score differences give a paired
//! interval on the candidate's gain, so team-matchup luck and seat bias cancel.

use crate::arena::{build_specs_full, seat_fixed_team, FixedTeam};
use crate::bots;
use crate::evaluator::{Weights, DEFAULT_WEIGHTS, HELL_WEIGHTS, N_FEATURES};
use crate::game::{run_games, GameSpec};
use crate::roster::{self, Roster};
use crate::search::{SearchOpts, MUNCH_SINGLES, MUNCH_SINGLES_DEPTH};
use crate::sim::Field;

/// One singles search configuration.
#[derive(Clone, Copy, Debug)]
pub struct HellCfg {
    pub weights: Weights,
    pub depth: u32,
    pub opts: SearchOpts,
    pub peek: bool,
}

impl HellCfg {
    /// The singles Hell CPU as munch ships it.
    pub fn shipped() -> Self {
        HellCfg { weights: HELL_WEIGHTS, depth: MUNCH_SINGLES_DEPTH, opts: MUNCH_SINGLES, peek: true }
    }

    /// Shipped config edited by space/semicolon-separated tokens: `legacy d=N beam=N int=N
    /// deep=N settle=N salts=N rank=0|1 dv=0|1 rt=0|1 peek blind ip mean=X stall=N stallany fN=X
    /// w=a,b,...` (`dv` = dominance veto, `rt` = root target enumeration).
    pub fn parse(spec: &str) -> Self {
        let mut c = Self::shipped();
        for tok in spec.split(|ch| ch == ';' || ch == ' ').map(str::trim).filter(|t| !t.is_empty()) {
            let (k, v) = tok.split_once('=').unwrap_or((tok, ""));
            match k {
                "d" => c.depth = v.parse().expect("d="),
                "beam" => c.opts.beam_k = v.parse().expect("beam="),
                "int" => c.opts.int_actions = v.parse().expect("int="),
                "deep" => c.opts.int_actions_deep = v.parse().expect("deep="),
                "guide" => c.opts.guide_actions = v.parse().expect("guide="),
                "settle" => c.opts.settle_rounds = v.parse().expect("settle="),
                "stall" => c.opts.stall_break = v.parse().expect("stall="),
                "stallany" => c.opts.stall_any = true,
                "salts" => c.opts.salt_samples = v.parse().expect("salts="),
                "rank" => c.opts.rank_capped = v != "0",
                "dv" => c.opts.dominance_veto = v != "0",
                "rt" => c.opts.root_targets = v != "0",
                "legacy" => {
                    // The singles Hell as shipped before the saturating eval and stall breaker.
                    c.weights = DEFAULT_WEIGHTS;
                    c.opts.stall_break = 0;
                    c.opts.stall_any = false;
                }
                "peek" => c.peek = true,
                "blind" => c.peek = false,
                "ip" => c.opts.interior_peek = true,
                "mean" => c.opts.opp_mean_w = v.parse().expect("mean="),
                "w" => {
                    let vals: Vec<f64> = v.split(',').map(|x| x.parse().expect("w=")).collect();
                    assert_eq!(vals.len(), N_FEATURES, "w= needs {N_FEATURES} values");
                    c.weights.copy_from_slice(&vals);
                }
                _ if k.starts_with('f') => {
                    let i: usize = k[1..].parse().expect("fN=");
                    c.weights[i] = v.parse().expect("fN=X");
                }
                _ => panic!("unknown HellCfg token {tok:?}"),
            }
        }
        c
    }
}

/// A seat's pilot: a registered bot or a search config.
#[derive(Clone, Copy, Debug)]
pub enum Pilot {
    Bot(&'static str),
    Hell(HellCfg),
}

impl Pilot {
    /// `hell-blind` = the shipped search without the reveal; anything else is a registered bot.
    pub fn parse(name: &str) -> Self {
        match name {
            "hell-blind" => Pilot::Hell(HellCfg { peek: false, ..HellCfg::shipped() }),
            "hell" => Pilot::Hell(HellCfg::shipped()),
            "hell-legacy-blind" => Pilot::Hell(HellCfg { peek: false, ..HellCfg::parse("legacy") }),
            n => Pilot::Bot(bots::parse(n).unwrap_or_else(|| panic!("unknown opponent {n}"))),
        }
    }
}

/// Install `p` on `seat` of `spec` (peek flags are set by the caller).
pub fn seat_pilot(spec: &mut GameSpec, seat: u8, p: &Pilot) {
    let (strategy, weights, depth, opts, peek) = match p {
        Pilot::Bot(n) => (*n, DEFAULT_WEIGHTS, 0, SearchOpts::default(), false),
        Pilot::Hell(h) => (bots::SEARCH, h.weights, h.depth, h.opts, h.peek),
    };
    if seat == 0 {
        spec.p0_strategy = strategy;
        spec.p0_weights = weights;
        spec.p0_search_depth = depth;
        spec.p0_search_opts = opts;
        spec.p0_search_peek = peek;
    } else {
        spec.p1_strategy = strategy;
        spec.p1_weights = weights;
        spec.p1_search_depth = depth;
        spec.p1_search_opts = opts;
        spec.p1_search_peek = peek;
    }
}

/// Paired comparison of two configs against one opponent.
#[derive(Clone, Debug, Default)]
pub struct Paired {
    pub drafts: usize,
    /// Per draft: candidate score minus baseline score, over its two seat orientations
    /// (win 1, draw 0.5), halved into win-rate units.
    pub diffs: Vec<f64>,
    /// The same with a draw scored as a loss: production stalls end on the duration timeout,
    /// which awards the human (p0).
    pub diffs_dl: Vec<f64>,
    pub cand_score: f64,
    pub base_score: f64,
    pub cand_draws: u32,
    pub base_draws: u32,
    pub errors: u32,
}

impl Paired {
    pub fn games_per_side(&self) -> f64 {
        (self.drafts * 2) as f64
    }
    pub fn cand_rate(&self) -> f64 {
        self.cand_score / self.games_per_side()
    }
    pub fn base_rate(&self) -> f64 {
        self.base_score / self.games_per_side()
    }
    fn rate_ci(p: f64, n: f64) -> f64 {
        1.96 * (p * (1.0 - p) / n).sqrt()
    }
    pub fn cand_ci(&self) -> f64 {
        Self::rate_ci(self.cand_rate(), self.games_per_side())
    }
    pub fn base_ci(&self) -> f64 {
        Self::rate_ci(self.base_rate(), self.games_per_side())
    }
    pub fn diff(&self) -> f64 {
        self.diffs.iter().sum::<f64>() / self.diffs.len().max(1) as f64
    }
    /// 95% half-width of the paired mean difference.
    pub fn diff_ci(&self) -> f64 {
        Self::ci_of(&self.diffs)
    }
    pub fn diff_dl(&self) -> f64 {
        self.diffs_dl.iter().sum::<f64>() / self.diffs_dl.len().max(1) as f64
    }
    pub fn diff_dl_ci(&self) -> f64 {
        Self::ci_of(&self.diffs_dl)
    }
    fn ci_of(d: &[f64]) -> f64 {
        let n = d.len() as f64;
        if n < 2.0 {
            return 0.0;
        }
        let m = d.iter().sum::<f64>() / n;
        let var = d.iter().map(|x| (x - m) * (x - m)).sum::<f64>() / (n - 1.0);
        1.96 * (var / n).sqrt()
    }
}

/// Seat score for one finished game: 1 win, 0 loss, 0.5 draw or engine error.
fn score(o: &Result<crate::game::GameOutcome, String>, seat: u8) -> (f64, bool, bool) {
    match o {
        Ok(g) => match g.winner_seat {
            Some(s) if s == seat => (1.0, false, false),
            Some(_) => (0.0, false, false),
            None => (0.5, true, false),
        },
        Err(_) => (0.5, false, true),
    }
}

/// Candidate vs baseline against `opp`, each piloting both seats of every draft. The config
/// under test peeks when its own `peek` is set (production: the CPU always sees the reveal).
#[allow(clippy::too_many_arguments)]
pub fn paired_ab(
    roster: &Roster,
    cand: &HellCfg,
    base: &HellCfg,
    opp: &Pilot,
    drafts: usize,
    wseed: u32,
    seed_base: u32,
    threads: usize,
    field: Field,
) -> Paired {
    paired_ab_team(roster, cand, base, opp, drafts, wseed, seed_base, threads, field, None)
}

/// [`paired_ab`] with the configs under test piloting a fixed team against the drafted opponents.
#[allow(clippy::too_many_arguments)]
pub fn paired_ab_team(
    roster: &Roster,
    cand: &HellCfg,
    base: &HellCfg,
    opp: &Pilot,
    drafts: usize,
    wseed: u32,
    seed_base: u32,
    threads: usize,
    field: Field,
    team: Option<&FixedTeam>,
) -> Paired {
    let book = roster::address_book();
    let pairs = [(bots::SEARCH, bots::SEARCH)];
    let (templates, _) = build_specs_full(roster, drafts, wseed, seed_base, &pairs, false, field);
    let mut specs: Vec<GameSpec> = Vec::with_capacity(drafts * 4);
    for t in &templates {
        for cfg in [cand, base] {
            for seat in [1u8, 0u8] {
                let mut s = t.clone();
                if let Some(team) = team {
                    seat_fixed_team(&mut s, seat, team);
                }
                seat_pilot(&mut s, seat, &Pilot::Hell(*cfg));
                seat_pilot(&mut s, 1 - seat, opp);
                // The opponent never peeks; the config under test peeks iff configured to.
                s.peek_seat = if cfg.peek { Some(seat) } else { None };
                specs.push(s);
            }
        }
    }
    let out = run_games(&specs, &book, threads, false);
    let mut r = Paired { drafts, ..Default::default() };
    for d in 0..drafts {
        let base_i = d * 4;
        let (mut c, mut b, mut cd, mut bd) = (0.0, 0.0, 0.0, 0.0);
        for k in 0..4 {
            let seat = if k % 2 == 0 { 1u8 } else { 0u8 };
            let (s, draw, err) = score(&out[base_i + k], seat);
            if err {
                r.errors += 1;
            }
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

/// Direct head-to-head, blind: every draft played with the candidate in each seat.
pub fn h2h_blind(
    roster: &Roster,
    cand: &HellCfg,
    base: &HellCfg,
    drafts: usize,
    wseed: u32,
    seed_base: u32,
    threads: usize,
    field: Field,
) -> Paired {
    let book = roster::address_book();
    let pairs = [(bots::SEARCH, bots::SEARCH)];
    let (templates, _) = build_specs_full(roster, drafts, wseed, seed_base, &pairs, false, field);
    let blind = |c: &HellCfg| HellCfg { peek: false, ..*c };
    let mut specs: Vec<GameSpec> = Vec::with_capacity(drafts * 2);
    for t in &templates {
        for seat in [1u8, 0u8] {
            let mut s = t.clone();
            seat_pilot(&mut s, seat, &Pilot::Hell(blind(cand)));
            seat_pilot(&mut s, 1 - seat, &Pilot::Hell(blind(base)));
            s.peek_seat = None;
            specs.push(s);
        }
    }
    let out = run_games(&specs, &book, threads, false);
    let mut r = Paired { drafts, ..Default::default() };
    for d in 0..drafts {
        let (a, da, ea) = score(&out[d * 2], 1);
        let (b, db, eb) = score(&out[d * 2 + 1], 0);
        r.errors += ea as u32 + eb as u32;
        r.cand_draws += da as u32 + db as u32;
        r.cand_score += a + b;
        r.base_score += 2.0 - a - b;
        // Against 50%: the candidate's per-draft share minus the even split.
        r.diffs.push((a + b) / 2.0 - 0.5);
    }
    r
}
