//! Plan-committed persona CPU (prototype): the shipped singles search, steered by an INTENT that
//! the bot commits to until something surprising happens, with human-shaped BLIND SPOTS as the
//! difficulty dial.
//!
//! - **Intents** are evaluator-weight overlays plus an additive root bias (`SearchOpts::root_bias`)
//!   on top of `search-shipped`'s depth/beam shape, so a persona decision costs no more than a
//!   shipped one. `Sweep` = set up once on a fresh entry, then attack and keep the boosts; `Trade`
//!   = value damage and KOs, don't bank stamina or pivot.
//! - **Commitment** (hysteresis): the intent is re-chosen only on a re-plan trigger — either active
//!   changes, the own active loses more than [`SURPRISE_HP_PCT`] of its HP inside one plan, or its
//!   boosts are wiped. Between triggers the plan stands even if the selector would now say otherwise.
//! - **Blind spots** distort the model the search plans with (weights / opponent candidate list),
//!   never the action itself, so the mistakes are consistent and learnable.
//! - Decides BLIND: `ctx.peek` is never read.

use std::cell::Cell;

use crate::bot::{Action, Bot, DecisionCtx};
use crate::bots::SearchBot;
use crate::evaluator::{
    best_affordable_damage, stat_sat_score, Weights, F_BENCH_STAM, F_HP, F_KO, F_MATCHUP, F_RACE, F_SKIP,
    F_SPEED, F_STAM_SAT, F_STAT_SAT, F_THREAT, HELL_WEIGHTS,
};
use crate::search::{SearchOpts, MUNCH_SINGLES, MUNCH_SINGLES_DEPTH};
use crate::shared::CONFIG_SETUP_MOVE;
use crate::view::{move_slot, slot_is_damaging, Mv, VCPU, VOPP};

/// The plan library (the first two intents of the proposal).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Intent {
    Sweep,
    Trade,
}

/// Which intents a persona reaches for.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Prior {
    /// Sweep when the active has an unused setup move and is not under a one-turn KO threat
    /// (or is already boosted); Trade otherwise.
    Mixed,
    /// Sweep whenever the active can (has setup or is boosted), threatened or not.
    Sweep,
    /// Always Trade.
    Trade,
}

/// Blind spots (bit flags). Each one distorts the planning model, not the action.
pub const BS_STATUS: u32 = 1; // forgets skip-turn status (sleep/zap): F_SKIP = 0
pub const BS_TYPES: u32 = 2; // type-blind matchup reading: F_MATCHUP = 0
pub const BS_TUNNEL: u32 = 4; // damage tunnel vision: stamina/race lanes off, KO/HP up
pub const BS_FAVOURITE: u32 = 8; // re-clicks the last move it used with this mon
pub const BS_BENCH: u32 = 16; // bench amnesia: never predicts a switch, ignores bench stamina
pub const BS_IMPATIENT: u32 = 32; // won't sit in a loop or bank stamina

#[derive(Clone, Copy, Debug)]
pub struct PersonaCfg {
    pub prior: Prior,
    pub blind: u32,
}

/// Own-active HP loss (percent of max) inside one plan that counts as a surprise.
pub const SURPRISE_HP_PCT: i64 = 30;
/// Root bias magnitudes, in eval units (F_HP is 1 per hp% point).
const SETUP_BIAS: f64 = 14.0;
const SWEEP_STAY_BIAS: f64 = -8.0;
const TRADE_DAMAGE_BIAS: f64 = 6.0;
const TRADE_SWITCH_BIAS: f64 = -6.0;
const FAVOURITE_BIAS: f64 = 8.0;
/// Own stat_sat above this counts as "boosted".
const BOOSTED: f64 = 0.05;

/// Per-thread behaviour counters, read by the measurement harness (`bin/humanlab.rs`).
#[derive(Clone, Copy, Debug, Default)]
pub struct PersonaStats {
    pub decisions: u64,
    pub plans: u64,
    pub plan_len_sum: u64,
    pub sweep_decisions: u64,
    pub trade_decisions: u64,
    /// Maximal runs of the same intent across consecutive plans.
    pub intent_runs: u64,
    pub intent_run_len_sum: u64,
    pub surprise_replans: u64,
}

thread_local! {
    static STATS: Cell<PersonaStats> = Cell::new(PersonaStats::default());
    static LAST_INTENT: Cell<Option<Intent>> = const { Cell::new(None) };
}

/// The intent behind this thread's most recent persona decision (None: forced turn / no persona).
pub fn last_intent() -> Option<Intent> {
    LAST_INTENT.with(|c| c.get())
}

/// Take (and zero) this thread's counters.
pub fn take_stats() -> PersonaStats {
    STATS.with(|s| s.replace(PersonaStats::default()))
}

fn bump(f: impl FnOnce(&mut PersonaStats)) {
    STATS.with(|s| {
        let mut v = s.get();
        f(&mut v);
        s.set(v);
    });
}

#[derive(Clone, Copy, Debug)]
struct Plan {
    intent: Intent,
    cpu_active: usize,
    opp_active: usize,
    /// Own active HP% when the plan was made.
    hp_pct: i64,
    len: u64,
}

pub struct PersonaBot {
    name: &'static str,
    cfg: PersonaCfg,
    inner: SearchBot,
    plan: Option<Plan>,
    /// Current intent run (same intent across consecutive plans).
    run: Option<(Intent, u64)>,
    /// Per-stint (own active since it came in) memory.
    stint_mon: usize,
    setup_uses: u32,
    boosted: bool,
    last_move: Option<Mv>,
}

impl PersonaBot {
    pub fn new(name: &'static str, cfg: PersonaCfg) -> Self {
        let mut opts = MUNCH_SINGLES;
        if cfg.blind & BS_BENCH != 0 {
            opts.opp_no_switch = true;
        }
        if cfg.blind & BS_IMPATIENT != 0 {
            opts.stall_break = 1;
        }
        PersonaBot {
            name,
            cfg,
            inner: SearchBot::new(HELL_WEIGHTS, MUNCH_SINGLES_DEPTH, false, false, opts),
            plan: None,
            run: None,
            stint_mon: usize::MAX,
            setup_uses: 0,
            boosted: false,
            last_move: None,
        }
    }

    /// HELL_WEIGHTS distorted by the persona's blind spots.
    fn base_weights(&self) -> Weights {
        let mut w = HELL_WEIGHTS;
        let b = self.cfg.blind;
        if b & BS_STATUS != 0 {
            w[F_SKIP] = 0.0;
        }
        if b & BS_TYPES != 0 {
            w[F_MATCHUP] = 0.0;
        }
        if b & BS_TUNNEL != 0 {
            w[F_STAM_SAT] = 0.0;
            w[F_BENCH_STAM] = 0.0;
            w[F_RACE] = 0.0;
            w[F_KO] *= 1.5;
            w[F_HP] *= 1.3;
        }
        if b & BS_BENCH != 0 {
            w[F_BENCH_STAM] = 0.0;
        }
        if b & BS_IMPATIENT != 0 {
            w[F_STAM_SAT] *= 0.3;
        }
        w
    }

    fn finish_run(&mut self) {
        if let Some((_, len)) = self.run.take() {
            bump(|s| {
                s.intent_runs += 1;
                s.intent_run_len_sum += len;
            });
        }
    }

    fn finish_plan(&mut self) {
        if let Some(p) = self.plan.take() {
            bump(|s| {
                s.plans += 1;
                s.plan_len_sum += p.len;
            });
        }
    }
}

impl Drop for PersonaBot {
    fn drop(&mut self) {
        self.finish_plan();
        self.finish_run();
    }
}

/// The curated setup move lane of a mon (the heuristic's `BETTER_CPU_MON_CONFIG`).
fn setup_slot(mon_id: u32) -> Option<usize> {
    match crate::heuristic::better_cpu_config(mon_id as usize, CONFIG_SETUP_MOVE) {
        0 => None,
        v => Some(v as usize - 1),
    }
}

impl Bot for PersonaBot {
    fn name(&self) -> &'static str {
        self.name
    }

    fn reset(&mut self) {
        self.finish_plan();
        self.finish_run();
        self.inner.reset();
        self.stint_mon = usize::MAX;
        self.setup_uses = 0;
        self.boosted = false;
        self.last_move = None;
    }

    fn decide(&mut self, ctx: &mut DecisionCtx<'_>) -> Action {
        ctx.peek = None; // blind by construction, whatever the info mode
        let view = ctx.singles_view();
        let bk = view.bk;
        let base_w = self.base_weights();
        let base_opts = self.inner.opts;

        // Stint memory follows the own active.
        if view.cpu_active != self.stint_mon {
            self.stint_mon = view.cpu_active;
            self.setup_uses = 0;
            self.boosted = false;
            self.last_move = None;
        }

        // Forced replacement / passive turn: no intent, just the (blind-spotted) shipped search.
        if view.switch_flag != 2 {
            LAST_INTENT.with(|c| c.set(None));
            self.inner.weights = base_w;
            let mv = self.inner.decide(ctx).single();
            self.inner.opts = base_opts;
            return Action::Single(mv);
        }

        let me = &view.p1[view.cpu_active];
        let hp_pct = if me.max_hp > 0 { me.hp.max(0) * 100 / me.max_hp } else { 0 };
        let sat = stat_sat_score(ctx.sim, ctx.seat, bk, VCPU, view.cpu_active);
        let boosted_now = sat > BOOSTED;
        let wiped = self.boosted && !boosted_now;
        self.boosted |= boosted_now;
        let setup = setup_slot(view.cpu_active_id);

        // Re-plan triggers.
        let surprise = match self.plan {
            Some(p) => p.hp_pct - hp_pct > SURPRISE_HP_PCT || wiped,
            None => false,
        };
        let stale = match self.plan {
            Some(p) => p.cpu_active != view.cpu_active || p.opp_active != view.opp_active,
            None => true,
        };
        if stale || surprise {
            self.finish_plan();
            let can_setup = setup.is_some() && self.setup_uses == 0;
            let intent = match self.cfg.prior {
                Prior::Trade => Intent::Trade,
                Prior::Sweep => {
                    if can_setup || boosted_now {
                        Intent::Sweep
                    } else {
                        Intent::Trade
                    }
                }
                Prior::Mixed => {
                    let threatened = best_affordable_damage(ctx.sim, ctx.seat, view, VOPP) >= me.hp;
                    if boosted_now || (can_setup && !threatened) {
                        Intent::Sweep
                    } else {
                        Intent::Trade
                    }
                }
            };
            if surprise {
                bump(|s| s.surprise_replans += 1);
            }
            if self.run.map(|(i, _)| i) != Some(intent) {
                self.finish_run();
                self.run = Some((intent, 0));
            }
            self.plan = Some(Plan { intent, cpu_active: view.cpu_active, opp_active: view.opp_active, hp_pct, len: 0 });
        }
        let plan = self.plan.as_mut().expect("plan set above");
        plan.len += 1;
        let intent = plan.intent;
        if let Some((_, len)) = self.run.as_mut() {
            *len += 1;
        }
        LAST_INTENT.with(|c| c.set(Some(intent)));
        bump(|s| {
            s.decisions += 1;
            match intent {
                Intent::Sweep => s.sweep_decisions += 1,
                Intent::Trade => s.trade_decisions += 1,
            }
        });

        // Intent overlay + root bias.
        let mut w = base_w;
        let mut bias = [0.0f64; 6];
        match intent {
            Intent::Sweep => {
                w[F_STAT_SAT] *= 2.0;
                w[F_SPEED] *= 1.5;
                match setup {
                    Some(s) if self.setup_uses == 0 => bias[s] += SETUP_BIAS,
                    _ => bias[4] += SWEEP_STAY_BIAS, // attack phase: keep the boosts in
                }
            }
            Intent::Trade => {
                w[F_KO] *= 1.5;
                w[F_THREAT] *= 1.3;
                w[F_STAM_SAT] *= 0.5;
                w[F_BENCH_STAM] *= 0.5;
                // Favour damage over everything else, rather than penalizing rest: a rest penalty
                // would promote free no-op status moves ("rest in disguise") over resting.
                for (mi, b) in bias.iter_mut().take(4).enumerate() {
                    let dmg = move_slot(ctx.sim, ctx.seat, bk, VCPU, view.cpu_active, mi)
                        .map(|slot| slot_is_damaging(ctx.sim, bk, slot))
                        .unwrap_or(false);
                    if dmg {
                        *b += TRADE_DAMAGE_BIAS;
                    }
                }
                bias[4] += TRADE_SWITCH_BIAS;
            }
        }
        if self.cfg.blind & BS_FAVOURITE != 0 {
            if let Some(m) = self.last_move {
                if m.move_index < 4 {
                    bias[m.move_index as usize] += FAVOURITE_BIAS;
                }
            }
        }

        self.inner.weights = w;
        self.inner.opts = SearchOpts { root_bias: bias, ..base_opts };
        let mv = self.inner.decide(ctx).single();
        self.inner.opts = base_opts;

        // Switching ends the stint (handled next decision); rest keeps the favourite.
        if mv.move_index < 4 {
            if Some(mv.move_index as usize) == setup {
                self.setup_uses += 1;
            }
            self.last_move = Some(mv);
        }
        Action::Single(mv)
    }
}

/// Epsilon-noise baseline: the shipped search, blind, except that with probability `eps` it
/// takes a uniformly random legal action. The "easy tier" construction the persona is compared
/// against at matched strength.
pub struct EpsBot {
    name: &'static str,
    eps: f64,
    inner: SearchBot,
}

impl EpsBot {
    pub fn new(name: &'static str, eps: f64) -> Self {
        EpsBot { name, eps, inner: SearchBot::new(HELL_WEIGHTS, MUNCH_SINGLES_DEPTH, false, false, MUNCH_SINGLES) }
    }
}

impl Bot for EpsBot {
    fn name(&self) -> &'static str {
        self.name
    }
    fn reset(&mut self) {
        self.inner.reset();
    }
    fn decide(&mut self, ctx: &mut DecisionCtx<'_>) -> Action {
        ctx.peek = None;
        if ctx.rng.next() < self.eps {
            let bk = ctx.singles_view().bk;
            let v = crate::view::calculate_valid_moves(ctx.sim, ctx.seat, bk, ctx.rng);
            let all: Vec<Mv> = v.moves.iter().chain(v.switches.iter()).chain(v.no_op.iter()).copied().collect();
            if let Some(i) = crate::view::pick_uniform(all.len(), ctx.rng) {
                return Action::Single(all[i]);
            }
        }
        self.inner.decide(ctx)
    }
}
