//! Named CPU configurations as data, and the one override syntax every tool shares.
//!
//! A config spec is whitespace- or `;`-separated tokens: an optional base (a config name from
//! [`CONFIGS`] or a [`Policy`] name), then `key=value` / flag edits applied left to right:
//!
//! | token | effect |
//! |---|---|
//! | `d=N` | search depth; on a non-search policy, switches to its mode's search policy |
//! | `w=hell\|default\|a,b,…` `fN=X` | singles evaluator weights (all lanes / lane N) |
//! | `legacy` | the pre-saturation singles Hell eval: default weights, no stall breaker |
//! | `shape=munch\|full` | singles search shape (the shipped beam, or full width) |
//! | `beam= int= deep= guide= settle= salts= stall=` `stallany` `rank= dv= rt= rf=` | singles search shape fields |
//! | `peek` `blind` | singles search: peek-at-root (the CPU sees the reveal) or not |
//! | `style=NAME` | singles search: play a persona's style over it (`persona::Style`) |
//! | `tier=easy\|medium\|hard` | doubles epsilon-greedy tier |
//! | `sparse=default\|lean\|shipped` | doubles sparse-beam shape |
//! | `wboost= wbench= wstam= wstatus= wskip= nash= mean= gate=0\|1` `sat` | doubles evaluator |
//! | `bot=NAME` | take NAME's policy and shape, keeping the evaluator edits so far |
//!
//! Resolving happens once per run ([`parse`] → [`Pilot`]); games never look names up.

use crate::bot::{BattleMode, Bot, BotConfig};
use crate::bots::*;
use crate::doubles::{Difficulty, SPARSE_DEFAULT, SPARSE_LEAN, SPARSE_SHIPPED};
use crate::evaluator::{DEFAULT_WEIGHTS, HELL_WEIGHTS, N_FEATURES};
use crate::example_bot::ExampleBot;
use crate::persona::Style;
use crate::search::{SearchOpts, MUNCH_SINGLES};

/// Every named configuration, ladder order (weakest first) within each mode. Adding a CPU that an
/// existing policy can express is one line here.
pub const CONFIGS: &[(&str, &str)] = &[
    ("random", "random"),
    ("example", "example"),
    ("greedy", "greedy"),
    ("heuristic", "heuristic"),
    ("override", "override"),
    ("nopeek", "nopeek"),
    ("nopeek-wc", "nopeek-wc"),
    ("search", "search d=1"),
    ("search-d1", "search d=1"),
    ("search-d2", "search d=2"),
    // The singles Hell CPU exactly as munch ships it: pinned depth AND beam shape, peeking.
    ("search-shipped", "search d=3 w=hell shape=munch peek"),
    // Personas (`persona.rs`): a style played over the peeking shipped search. Role orderings
    // (`archetypes.rs`), then multi-turn plans (`plans.rs`).
    ("brawler", "search-shipped style=brawler"),
    ("sweeper", "search-shipped style=sweeper"),
    ("trickster", "search-shipped style=trickster"),
    ("stormcaller", "search-shipped style=stormcaller"),
    ("clockwork", "search-shipped style=clockwork"),
    ("ramp", "search-shipped style=ramp"),
    ("hexer", "search-shipped style=hexer"),
    ("fortress", "search-shipped style=fortress"),
    ("countdown", "search-shipped style=countdown"),
    ("fieldlord", "search-shipped style=fieldlord"),
    ("doubles-easy", "doubles-greedy tier=easy"),
    ("doubles-medium", "doubles-greedy tier=medium"),
    ("doubles-hard", "doubles-greedy tier=hard"),
    ("doubles-search", "doubles-search d=1"),
    ("doubles-search-d1", "doubles-search d=1"),
    ("doubles-search-d2", "doubles-search d=2"),
    // The narrower sparse beam munch ships for doubles Hell.
    ("doubles-sparse-shipped", "doubles-sparse sparse=shipped"),
    ("doubles-sparse", "doubles-sparse sparse=default"),
    ("doubles-sparse-lean", "doubles-sparse sparse=lean"),
];

/// The policy table: variant, spec name, mode.
macro_rules! policies {
    ($($v:ident = $name:literal, $mode:ident;)*) => {
        /// A decision algorithm. Each implements [`Bot`]; a config picks one and tunes it.
        #[derive(Clone, Copy, Debug, PartialEq, Eq)]
        pub enum Policy { $($v),* }

        impl Policy {
            const ALL: &'static [(&'static str, Policy)] = &[$(($name, Policy::$v)),*];

            pub fn mode(self) -> BattleMode {
                match self { $(Policy::$v => BattleMode::$mode),* }
            }
        }
    };
}

policies! {
    Random = "random", Singles;
    Example = "example", Singles;
    Greedy = "greedy", Singles;
    Heuristic = "heuristic", Singles;
    Override = "override", Singles;
    NoPeek = "nopeek", Singles;
    NoPeekWorst = "nopeek-wc", Singles;
    Search = "search", Singles;
    DoublesGreedy = "doubles-greedy", Doubles;
    DoublesSearch = "doubles-search", Doubles;
    DoublesSparse = "doubles-sparse", Doubles;
}

impl Policy {
    /// A fresh bot for one game.
    pub fn build(self, c: &BotConfig) -> Box<dyn Bot> {
        let w = c.weights;
        match self {
            Policy::Random => Box::new(RandomBot),
            Policy::Example => Box::new(ExampleBot::new(w)),
            Policy::Greedy => Box::new(GreedyBot { weights: w }),
            Policy::Heuristic => Box::new(HeuristicBot { weights: w, state: Default::default() }),
            Policy::Override => Box::new(OverrideBot { weights: w, state: Default::default() }),
            Policy::NoPeek | Policy::NoPeekWorst => Box::new(NoPeekBot { weights: w, worst_case: self == Policy::NoPeekWorst }),
            Policy::Search => {
                let inner = SearchBot::new(w, c.search_depth.max(1), c.search_peek, c.search_opts);
                match c.style {
                    Some(style) => style.build(inner),
                    None => Box::new(inner),
                }
            }
            Policy::DoublesGreedy => Box::new(DoublesGreedyBot { difficulty: c.difficulty }),
            Policy::DoublesSearch => Box::new(DoublesSearchBot { depth: c.search_depth.max(1), eval: c.doubles_eval, move_used_bitmap: 0 }),
            Policy::DoublesSparse => Box::new(DoublesSparseBot { cfg: c.sparse, eval: c.doubles_eval, move_used_bitmap: 0 }),
        }
    }
}
/// A seat's pilot: a label, the policy, and its tuning — resolved once, copied into every game.
#[derive(Clone, Copy, Debug)]
pub struct Pilot {
    pub name: &'static str,
    pub policy: Policy,
    pub cfg: BotConfig,
}

impl Pilot {
    /// A named config (panics on an unknown name — names come from code or validated flags).
    pub fn named(name: &str) -> Pilot {
        parse(name).unwrap_or_else(|e| panic!("{e}"))
    }

    pub fn build(&self) -> Box<dyn Bot> {
        self.policy.build(&self.cfg)
    }

    pub fn mode(&self) -> BattleMode {
        self.policy.mode()
    }
}

/// Every config name for `mode`, ladder order.
pub fn names(mode: BattleMode) -> Vec<&'static str> {
    CONFIGS.iter().filter(|(n, _)| Pilot::named(n).mode() == mode).map(|(n, _)| *n).collect()
}

/// Resolve a spec (see the module docs) to a pilot.
pub fn parse(spec: &str) -> Result<Pilot, String> {
    let spec = spec.trim();
    if let Some(&(name, body)) = CONFIGS.iter().find(|(n, _)| *n == spec) {
        return Ok(Pilot { name, ..parse_body(body)? });
    }
    let mut p = parse_body(spec)?;
    p.name = Box::leak(spec.to_string().into_boxed_str());
    Ok(p)
}

/// `base` edited by the tokens in `edits` (an empty `edits` is `base` itself).
pub fn edit(base: &str, edits: &str) -> Result<Pilot, String> {
    if edits.trim().is_empty() { parse(base) } else { parse(&format!("{base} {edits}")) }
}

fn parse_body(spec: &str) -> Result<Pilot, String> {
    let mut toks = spec.split([' ', ';']).map(str::trim).filter(|t| !t.is_empty()).peekable();
    // A policy name wins over a config of the same name (a config's body starts with its policy).
    let mut p = match toks.peek().copied() {
        Some(t) if Policy::ALL.iter().any(|(n, _)| *n == t) => {
            toks.next();
            let policy = Policy::ALL.iter().find(|(n, _)| *n == t).unwrap().1;
            Pilot { name: "", policy, cfg: BotConfig::default() }
        }
        Some(t) if CONFIGS.iter().any(|(n, _)| *n == t) => {
            toks.next();
            parse(t)?
        }
        _ => return Err(format!("config {spec:?} must start with a config or policy name")),
    };
    for tok in toks {
        apply(&mut p, tok).map_err(|e| format!("{e} (in config {spec:?})"))?;
    }
    Ok(p)
}

fn apply(p: &mut Pilot, tok: &str) -> Result<(), String> {
    let (k, v) = tok.split_once('=').unwrap_or((tok, ""));
    let num = |v: &str| v.parse::<f64>().map_err(|_| format!("{k}= wants a number, got {v:?}"));
    let int = |v: &str| v.parse::<usize>().map_err(|_| format!("{k}= wants an integer, got {v:?}"));
    let c = &mut p.cfg;
    match k {
        "d" => {
            c.search_depth = int(v)? as u32;
            p.policy = match p.policy.mode() {
                BattleMode::Singles => Policy::Search,
                BattleMode::Doubles => Policy::DoublesSearch,
            };
        }
        "w" => {
            c.weights = match v {
                "hell" => HELL_WEIGHTS,
                "default" => DEFAULT_WEIGHTS,
                list => {
                    let vals = list.split(',').map(num).collect::<Result<Vec<f64>, _>>()?;
                    vals.try_into().map_err(|_| format!("w= needs {N_FEATURES} values"))?
                }
            }
        }
        _ if k.len() > 1 && k.starts_with('f') && k[1..].bytes().all(|b| b.is_ascii_digit()) => {
            let i = int(&k[1..])?;
            *c.weights.get_mut(i).ok_or(format!("no feature lane {i}"))? = num(v)?;
        }
        "legacy" => {
            c.weights = DEFAULT_WEIGHTS;
            c.search_opts.stall_break = 0;
            c.search_opts.stall_any = false;
        }
        "shape" => {
            c.search_opts = match v {
                "munch" => MUNCH_SINGLES,
                "full" => SearchOpts::default(),
                _ => return Err(format!("shape= munch | full, got {v:?}")),
            }
        }
        "beam" => c.search_opts.beam_k = int(v)?,
        "int" => c.search_opts.int_actions = int(v)?,
        "deep" => c.search_opts.int_actions_deep = int(v)?,
        "guide" => c.search_opts.guide_actions = int(v)?,
        "settle" => c.search_opts.settle_rounds = int(v)? as u32,
        "salts" => c.search_opts.salt_samples = int(v)? as u32,
        "stall" => c.search_opts.stall_break = int(v)? as u32,
        "stallany" => c.search_opts.stall_any = true,
        "rank" => c.search_opts.rank_capped = v != "0",
        "dv" => c.search_opts.dominance_veto = v != "0",
        "rt" => c.search_opts.root_targets = v != "0",
        "rf" => c.search_opts.rest_first = v != "0",
        "peek" => c.search_peek = true,
        "blind" => c.search_peek = false,
        "style" => c.style = Some(Style::parse(v).ok_or(format!("unknown style {v:?}"))?),
        "tier" => {
            c.difficulty = match v {
                "easy" => Difficulty::Easy,
                "medium" => Difficulty::Medium,
                "hard" => Difficulty::Hard,
                _ => return Err(format!("tier= easy | medium | hard, got {v:?}")),
            }
        }
        "sparse" => {
            c.sparse = match v {
                "default" => SPARSE_DEFAULT,
                "lean" => SPARSE_LEAN,
                "shipped" => SPARSE_SHIPPED,
                _ => return Err(format!("sparse= default | lean | shipped, got {v:?}")),
            }
        }
        "wboost" => c.doubles_eval.w_boost = num(v)?,
        "wbench" => c.doubles_eval.w_bench_stam = num(v)?,
        "wstam" => c.doubles_eval.w_stamina = num(v)?,
        "wstatus" => c.doubles_eval.w_status = num(v)?,
        "wskip" => c.doubles_eval.w_skip = num(v)?,
        "nash" => c.doubles_eval.interior_nash = int(v)? as u32,
        "mean" => c.doubles_eval.opp_mean_w = num(v)?,
        "gate" => c.doubles_eval.gate_ko = v != "0",
        "sat" => c.doubles_eval.boost_sat = true,
        "bot" => {
            let b = parse(v)?;
            p.policy = b.policy;
            (c.search_depth, c.difficulty, c.sparse, c.style) = (b.cfg.search_depth, b.cfg.difficulty, b.cfg.sparse, b.cfg.style);
        }
        _ => return Err(format!("unknown config token {tok:?}")),
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Every named config resolves, and the shipped ones carry the shapes munch ports.
    #[test]
    fn configs_resolve() {
        for (name, _) in CONFIGS {
            assert_eq!(Pilot::named(name).name, *name);
        }
        let s = Pilot::named("search-shipped");
        assert_eq!((s.policy, s.cfg.search_depth, s.cfg.search_peek), (Policy::Search, crate::search::MUNCH_SINGLES_DEPTH, true));
        assert_eq!(s.cfg.weights, HELL_WEIGHTS);
        assert_eq!(Pilot::named("doubles-sparse-shipped").cfg.sparse, SPARSE_SHIPPED);
        let e = edit("doubles-sparse-shipped", "d=2 wboost=20").unwrap();
        assert_eq!((e.policy, e.cfg.search_depth, e.cfg.doubles_eval.w_boost), (Policy::DoublesSearch, 2, 20.0));
        assert!(parse("search-shipped bogus=1").is_err());
    }

    /// Every named config can pilot a full game in its mode — the smoke test an entrant runs first.
    #[test]
    fn every_config_plays() {
        use crate::draft::{team, Draft};
        use crate::game::{play, Match};
        let roster = crate::roster::load_roster(&crate::cli::chomp_root());
        let book = crate::roster::address_book();
        let ids: Vec<u32> = roster.mons.iter().take(4).map(|m| m.id).collect();
        let draft = Draft { ids: [ids.clone(), ids.clone()], teams: [team(&roster, &ids), team(&roster, &ids)] };
        for (name, _) in CONFIGS {
            let p = Pilot::named(name);
            let (seed, opp) = if p.mode() == BattleMode::Singles { (7, "greedy") } else { (11, "doubles-hard") };
            let mut m = Match::new(seed, p.mode(), draft.clone(), [p, Pilot::named(opp)]);
            m.max_turns = 60;
            assert!(play(&m, &book, &mut ()).turns > 0, "{name} produced no turns");
        }
    }
}
