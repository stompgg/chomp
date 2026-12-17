//! OVERRIDE CPU — a
//! scripted-plan pilot wrapping the hard CPU. For the active mon it
//! consults a per-mon script (ordered rules with `when` / max-uses
//! gates); the first rule whose move is affordable this turn and whose
//! gate passes is played, otherwise the whole decision delegates to hard.
//!
//! Mons are keyed by BASE HP (unique per mon, see drool/mons.csv).
//!
//! Parity notes: on a script-mon turn the candidate enumeration runs
//! HERE and — when no rule fires — AGAIN inside the hard fallback,
//! consuming the rng stream twice, exactly like the TS wrapper.

use std::collections::HashMap;

use crate::evaluator::Weights;
use crate::heuristic::{self, HeuristicState};
use crate::jsrng::JsRng;
use crate::sim::Sim;
use crate::view::{
    calculate_valid_moves, mon_current_hp, mon_current_stamina, mon_max_hp,
    BattleView, Mv, Seat, VCPU,
};

/// Read-only position facts a `when` predicate can gate on.
#[derive(Clone, Copy)]
pub struct OverrideCtx {
    /// CPU active mon current HP / max HP, in [0, 1].
    pub hp_frac: f64,
    /// CPU active mon current stamina.
    pub stamina: i64,
}

pub struct OverrideRule {
    /// Move slot 0-3 to play.
    pub mv: u8,
    /// Optional gate; the rule only fires when this returns true.
    pub when: Option<fn(&OverrideCtx) -> bool>,
    /// Fire at most N times per game (TS `once` == Some(1)).
    pub max_uses: Option<u32>,
    /// Force a specific extraData target; None = the engine-picked target.
    pub extra_data: Option<u16>,
}

const fn rule(mv: u8, when: Option<fn(&OverrideCtx) -> bool>, max_uses: Option<u32>) -> OverrideRule {
    OverrideRule { mv, when, max_uses, extra_data: None }
}

fn aurox_iron_wall(c: &OverrideCtx) -> bool {
    c.hp_frac > 0.9 && c.stamina >= 3
}
fn under_half_hp(c: &OverrideCtx) -> bool {
    c.hp_frac < 0.5
}
fn stamina_ge_3(c: &OverrideCtx) -> bool {
    c.stamina >= 3
}
fn stamina_lt_3(c: &OverrideCtx) -> bool {
    c.stamina < 3
}

/// Scripts keyed by base HP — kept rule-for-rule identical to
/// `OVERRIDE_SCRIPTS` in the TS registry (same ordering and gates).
fn script_for(base_hp: i64) -> Option<&'static [OverrideRule]> {
    // Aurox: the tank line — Iron Wall on a fresh, stamina-flush entry,
    // then Bull Rush as the default so Up Only ramps behind the regen.
    static AUROX: &[OverrideRule] = &[
        rule(2, Some(aurox_iron_wall), Some(1)), // Iron Wall on entry
        rule(3, None, None), // Bull Rush
    ];
    // Iblivion: the turn-1 Loop line — Loop once on entry, Brightback
    // sustain under half HP, Unbounded Strike as the default.
    static IBLIVION: &[OverrideRule] = &[
        rule(1, None, Some(1)), // Loop on entry (+15%)
        rule(2, Some(under_half_hp), None), // Brightback sustain
        rule(0, None, None), // Unbounded Strike
    ];
    // Volthare: prefer Mega Star Blast whenever affordable.
    static VOLTHARE: &[OverrideRule] =
        &[rule(2, Some(stamina_ge_3), None)];
    // Embursa: arm Q5 once on the first action, then fall through to hard.
    static EMBURSA: &[OverrideRule] = &[rule(3, None, Some(1))];
    // Pengym: the committed Frostbite combo — tag, Deep Freeze while
    // affordable, re-tag while saving stamina.
    static PENGYM: &[OverrideRule] = &[
        rule(0, None, Some(1)), // Chill Out tag
        rule(2, Some(stamina_ge_3), Some(2)), // Deep Freeze
        rule(0, Some(stamina_lt_3), Some(2)), // Chill Out while saving
    ];
    // Inutia: arm Chain Expansion once, hard for everything else.
    static INUTIA: &[OverrideRule] = &[rule(0, None, Some(1))];

    match base_hp {
        400 => Some(AUROX),
        277 => Some(IBLIVION),
        310 => Some(VOLTHARE),
        420 => Some(EMBURSA),
        371 => Some(PENGYM),
        351 => Some(INUTIA),
        _ => None,
    }
}

#[derive(Default)]
pub struct OverrideState {
    /// Fire counts keyed by (active mon slot, rule index) — per game.
    pub uses: HashMap<(usize, usize), u32>,
    pub fallback: HeuristicState,
}

fn build_ctx(sim: &mut Sim, seat: Seat, bk: chomp_rt::B256, active_idx: usize) -> OverrideCtx {
    let cur_hp = mon_current_hp(sim, seat, bk, VCPU, active_idx);
    let max_hp = mon_max_hp(sim, seat, bk, VCPU, active_idx);
    OverrideCtx {
        hp_frac: if max_hp > 0 { cur_hp as f64 / max_hp as f64 } else { 0.0 },
        stamina: mon_current_stamina(sim, seat, bk, VCPU, active_idx),
    }
}

pub fn decide(
    sim: &mut Sim,
    seat: Seat,
    view: &BattleView,
    pm: Option<Mv>,
    rng: &mut JsRng,
    st: &mut OverrideState,
    w: &Weights,
) -> Mv {
    let bk = view.bk;
    // Blind: the opponent's most threatening reply stands in for the reveal, for the rule
    // predicates and the heuristic fallback alike.
    let pm = pm.unwrap_or_else(|| crate::nopeek::worst_reply(sim, seat, view, w));

    let active_idx = view.cpu_active;
    if let Some(script) = script_for(mon_max_hp(sim, seat, bk, VCPU, active_idx)) {
        // Affordable slots, each with a valid target (rng draws here AND
        // again in the fallback — the TS double-enumeration).
        let valid = calculate_valid_moves(sim, seat, bk, rng);
        let mut ctx: Option<OverrideCtx> = None;

        for (i, r) in script.iter().enumerate() {
            let key = (active_idx, i);
            let fired = *st.uses.get(&key).unwrap_or(&0);
            if let Some(max) = r.max_uses {
                if fired >= max {
                    continue;
                }
            }
            let Some(affordable) = valid.moves.iter().find(|m| m.move_index == r.mv) else {
                continue; // not castable this turn (stamina / forced-switch / etc.)
            };
            if let Some(pred) = r.when {
                let c = *ctx.get_or_insert_with(|| build_ctx(sim, seat, bk, active_idx));
                if !pred(&c) {
                    continue;
                }
            }
            st.uses.insert(key, fired + 1);
            return Mv {
                move_index: affordable.move_index,
                extra_data: r.extra_data.unwrap_or(affordable.extra_data),
            };
        }
    }

    heuristic::decide(sim, seat, view, Some(pm), rng, &mut st.fallback, w)
}
