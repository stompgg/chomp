//! Paired A/B harness for evaluator and opponent-model studies of the singles Hell search.
//!
//! Every draft is played four times on the same teams and seed: candidate and baseline each
//! pilot both seats against the same opponent. Per-draft score differences give a paired
//! interval on the candidate's gain, so team-matchup luck and seat bias cancel.

use crate::bots;
use crate::evaluator::{Weights, DEFAULT_WEIGHTS, HELL_WEIGHTS, N_FEATURES};
use crate::bot::BotConfig;
use crate::game::SeatSpec;
use crate::search::{SearchOpts, MUNCH_SINGLES, MUNCH_SINGLES_DEPTH};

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
    /// deep=N settle=N salts=N rank=0|1 dv=0|1 rt=0|1 rf=0|1 peek blind stall=N stallany fN=X
    /// w=a,b,...` (`dv` = dominance veto, `rt` = root target enumeration, `rf` = root rest tie-break).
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
                "rf" => c.opts.rest_first = v != "0",
                "legacy" => {
                    // The singles Hell as shipped before the saturating eval and stall breaker.
                    c.weights = DEFAULT_WEIGHTS;
                    c.opts.stall_break = 0;
                    c.opts.stall_any = false;
                }
                "peek" => c.peek = true,
                "blind" => c.peek = false,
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

    /// The seat this pilot plays as (the game's peek seat is the caller's to set).
    pub fn seat(&self) -> SeatSpec {
        match self {
            Pilot::Bot(n) => SeatSpec::new(*n),
            Pilot::Hell(h) => SeatSpec {
                strategy: bots::SEARCH,
                cfg: BotConfig {
                    weights: h.weights,
                    search_depth: h.depth,
                    search_peek: h.peek,
                    search_opts: h.opts,
                    ..BotConfig::default()
                },
            },
        }
    }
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
