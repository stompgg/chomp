//! The bot interface — what a benchmark entrant implements.
//!
//! A bot is handed the live battle and decides one turn. It may fork the
//! engine through `ctx.sim` and play hypotheticals forward: the forward model
//! is the real transpiled engine, not an approximation of it.
//!
//! Two rules matter for comparable results:
//!
//! - **Draw only from `ctx.rng`.** It is this seat's private stream, so how
//!   much a bot draws cannot shift the battle or its opponent.
//! - **Read the opponent's move only through `ctx.peek`.** It is `None` in
//!   blind mode, so a bot cannot accidentally depend on seeing a reveal.

use crate::evaluator::Weights;
use crate::jsrng::JsRng;
use crate::sim::Sim;
use crate::view::{BattleView, Mv, Seat};

/// How much a seat is told about the opponent's move.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum InfoMode {
    /// Genuinely simultaneous: neither seat sees the other's move. Matches
    /// production play, and keeps the seats symmetric.
    Blind,
    /// One seat sees the reveal, alternating per game so that over a batch
    /// each seat peeks equally often.
    RotatePeek,
    /// The pair's FIRST-listed seat peeks in every game — for `bench` that is the
    /// candidate, which is how munch actually ships: the human commits, then the CPU
    /// replies to the revealed move. Deliberately asymmetric; `RotatePeek` halves that
    /// edge away and understates the live CPU.
    CandPeek,
}

impl InfoMode {
    pub fn parse(name: &str) -> Option<InfoMode> {
        match name {
            "blind" => Some(InfoMode::Blind),
            "rotate" | "peek" => Some(InfoMode::RotatePeek),
            "cand" | "shipped" => Some(InfoMode::CandPeek),
            _ => None,
        }
    }

    pub fn label(self) -> &'static str {
        match self {
            InfoMode::Blind => "blind",
            InfoMode::RotatePeek => "rotate-peek",
            InfoMode::CandPeek => "cand-peek",
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum BattleMode {
    Singles,
    Doubles,
}

/// One turn's submission: a single move, or one per active slot in doubles.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Action {
    Single(Mv),
    Slots([Mv; 2]),
}

impl Action {
    /// The singles move, taking slot 0 if a doubles bot answered.
    pub fn single(self) -> Mv {
        match self {
            Action::Single(mv) => mv,
            Action::Slots([mv, _]) => mv,
        }
    }

    /// Both slots' moves, resting slot 1 if a singles bot answered.
    pub fn slots(self) -> [Mv; 2] {
        match self {
            Action::Single(mv) => [mv, Mv::NO_OP],
            Action::Slots(s) => s,
        }
    }
}

/// Everything a bot may look at when deciding.
pub struct DecisionCtx<'a> {
    /// The live battle. Fork it to evaluate hypotheticals.
    pub sim: &'a mut Sim,
    /// Which physical side this bot pilots.
    pub seat: Seat,
    /// Which mode this game is.
    pub mode: BattleMode,
    /// Singles position snapshot. `None` in doubles, where a single active pair
    /// cannot describe the board — doubles bots read `sim` directly.
    pub view: Option<&'a BattleView>,
    /// The opponent's move this turn — `None` in blind mode.
    pub peek: Option<Mv>,
    /// This seat's private stream.
    pub rng: &'a mut JsRng,
}

impl<'a> DecisionCtx<'a> {
    /// The singles snapshot. Panics in doubles, where it does not exist.
    pub fn singles_view(&self) -> &'a BattleView {
        self.view.expect("singles_view() called in doubles; read ctx.sim instead")
    }
}

/// Tuning a built-in policy reads at construction (see [`crate::config`]). Entrants are free to
/// ignore it.
#[derive(Clone, Copy, Debug)]
pub struct BotConfig {
    /// Singles evaluator weights.
    pub weights: Weights,
    /// Doubles search evaluator.
    pub doubles_eval: crate::doubles::DoublesEvalW,
    pub search_depth: u32,
    /// Singles search: best-respond to the revealed move at the root when the match grants one.
    pub search_peek: bool,
    /// Singles search shape (beam, caps, settlement, root vetoes).
    pub search_opts: crate::search::SearchOpts,
    /// Doubles epsilon-greedy tier.
    pub difficulty: crate::doubles::Difficulty,
    /// Doubles sparse-beam shape.
    pub sparse: crate::doubles::SparseCfg,
    /// Singles search: play a persona's style over it (`persona.rs`); None plays the search itself.
    pub style: Option<crate::persona::Style>,
}

impl Default for BotConfig {
    fn default() -> Self {
        BotConfig {
            weights: crate::evaluator::DEFAULT_WEIGHTS,
            doubles_eval: crate::doubles::DoublesEvalW::default(),
            search_depth: 0,
            search_peek: false,
            search_opts: crate::search::SearchOpts::default(),
            difficulty: crate::doubles::Difficulty::Hard,
            sparse: crate::doubles::SPARSE_SHIPPED,
            style: None,
        }
    }
}

/// The policy interface: decide one turn, singles or doubles. Singles bots answer
/// [`Action::Single`]; 2-slot bots answer [`Action::Slots`].
pub trait Bot: Send {
    fn decide(&mut self, ctx: &mut DecisionCtx<'_>) -> Action;

    /// Both seats' submitted moves for the turn about to execute (`None` = didn't act) and its
    /// switch flag. Called after both seats decided, so it is history for the next decision.
    fn observe(&mut self, _own: Option<Mv>, _opp: Option<Mv>, _flag: u8) {}
}
