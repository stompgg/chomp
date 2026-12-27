//! Piloting Sloddite: the parts of its kit `getMeta()` can't quote.
//!
//! Beyond The Pale reports 0 power because its damage depends on the last fed mon, and feeding
//! looks like a pure loss (a dead teammate) to an evaluator that can't see what it unlocks.

use chomp_engine::moves::MoveSlotLib;
use chomp_engine::mons::sloddite::{BeyondThePale, CreepingVines, ImpendingDoom, SlodditeLib, ThornsAndShrapnel};
use chomp_engine::Engine;
use chomp_engine::Enums::{MoveClass, Type};
use chomp_engine::Structs::{DamageCalcContext, Mon};
use chomp_rt::{B256, U256};

use crate::evaluator::{F_KO, HELL_WEIGHTS};
use crate::shared::{build_damage_calc_context, deterministic_damage};
use crate::sim::Sim;
use crate::view::{decode_meta, move_slot, BattleView, MonSnap, Seat, VCPU, VOPP};

/// Beyond The Pale's own hit.
const PALE_POWER: u32 = BeyondThePale::BASE_POWER;
/// Creeping Vines' power before (its constructor's, no constant to read) and after the side has fed.
const VINES_POWER: [u32; 2] = [100, CreepingVines::FED_BASE_POWER];
/// Hazard damage in percent of max HP, before and after the side has fed.
const HAZARD_PCT: [f64; 2] =
    [100.0 / ThornsAndShrapnel::HAZARD_DENOM as f64, 100.0 / ThornsAndShrapnel::FED_HAZARD_DENOM as f64];

/// The copied move and Creeping Vines' extra power each count as one future cast, and each benched
/// opponent as one future entry. Forcing more feeds, by weight or by rule, never scored better
/// (singles, 2,000 drafts per setting).
const COPIED_CASTS: f64 = 1.0;
const ENTRIES_PER_BENCHED: f64 = 1.0;
/// A doomed mon counts as this much of a KO: it can still act until then.
const DOOMED: f64 = 0.8;

pub fn is_pale(slot: U256) -> bool {
    !MoveSlotLib::isInline(slot) && MoveSlotLib::toIMoveSet(slot) == crate::roster::addr_of("BeyondThePale")
}

/// Whether any mon holds a move that [`kit_value`] scores, so every other battle can skip it.
pub fn in_teams(teams: &[Vec<Mon>; 2]) -> bool {
    let kit = ["FeedTheMachine", "ThornsAndShrapnel", "ImpendingDoom"].map(crate::roster::addr_of);
    let scored = |&slot: &U256| !MoveSlotLib::isInline(slot) && kit.contains(&MoveSlotLib::toIMoveSet(slot));
    teams.iter().flatten().any(|m| m.moves.iter().any(scored))
}

/// Slot 0 of the mon `vp`'s side fed last.
fn fed_slot(sim: &mut Sim, seat: Seat, bk: B256, vp: u8) -> Option<U256> {
    let engine = sim.engine_addr;
    let (fed, mon) = SlodditeLib::lastFed(&mut sim.world, engine, bk, seat.phys(vp));
    if fed { move_slot(sim, seat, bk, vp, mon.to::<usize>(), 0) } else { None }
}

/// Damage of the copied move alone, quoted with `atk`'s stats.
fn copied_damage(sim: &mut Sim, seat: Seat, bk: B256, ctx: &mut DamageCalcContext, vp: u8, atk: usize) -> i64 {
    let Some(slot) = fed_slot(sim, seat, bk, vp) else { return 0 };
    if is_pale(slot) {
        return 0;
    }
    let meta = decode_meta(sim, seat, bk, vp, atk, slot);
    if meta.basePower == 0 { 0 } else { deterministic_damage(ctx, meta.basePower, meta.moveType, meta.moveClass) }
}

/// Beyond The Pale's whole damage: the copied move plus its own hit.
pub fn pale_damage(sim: &mut Sim, seat: Seat, bk: B256, ctx: &mut DamageCalcContext, vp: u8, atk: usize) -> i64 {
    copied_damage(sim, seat, bk, ctx, vp, atk) + deterministic_damage(ctx, PALE_POWER, Type::Cosmic, MoveClass::Special)
}

/// Beyond The Pale's power for ranking candidate moves.
pub fn pale_power(sim: &mut Sim, seat: Seat, bk: B256, vp: u8, atk: usize) -> i64 {
    let copied = match fed_slot(sim, seat, bk, vp) {
        Some(slot) if !is_pale(slot) => decode_meta(sim, seat, bk, vp, atk, slot).basePower,
        _ => 0,
    };
    (copied + PALE_POWER) as i64
}

/// What `side`'s pending Impending Doom on one of `foe` is worth, a KO being `ko` plus the HP percent it takes.
pub fn doom_value(sim: &mut Sim, bk: B256, side: U256, foe: &[MonSnap], ko: f64) -> f64 {
    if !sim.has_sloddite {
        return 0.0;
    }
    let mark = Engine::getGlobalKV(&mut sim.world, bk, ImpendingDoom::doomKey(side)).to::<u64>();
    if mark == 0 || mark == ImpendingDoom::SPENT.to::<u64>() {
        return 0.0;
    }
    let target = foe.get(mark as usize - 1).filter(|m| !m.ko && m.max_hp > 0);
    target.map_or(0.0, |m| DOOMED * (ko + 100.0 * m.hp.max(0) as f64 / m.max_hp as f64))
}

/// What `vp`'s kit still has coming, in HP-percent points: the average hit of what a feed unlocked
/// on the live opposing mons while Sloddite lives, and the hazard on each benched opponent's next entry.
fn side_value(sim: &mut Sim, seat: Seat, view: &BattleView, vp: u8) -> f64 {
    let bk = view.bk;
    let (own, foe, foe_active): (&[MonSnap], &[MonSnap], usize) =
        if vp == VCPU { (&view.p1, &view.p0, view.opp_active) } else { (&view.p0, &view.p1, view.cpu_active) };
    let mut v = 0.0;
    let fed = fed_slot(sim, seat, bk, vp).is_some();

    v += doom_value(sim, bk, seat.phys(vp), foe, HELL_WEIGHTS[F_KO]);

    let haz = crate::roster::addr_of("ThornsAndShrapnel");
    let (up, _, sides) = Engine::getEffectData(&mut sim.world, bk, U256::from(2u64), U256::from(2u64), haz);
    if up && sides[31] >> seat.phys(vp).to::<u8>() & 1 == 1 {
        let bench = foe.iter().enumerate().filter(|(i, m)| *i != foe_active && !m.ko).count();
        v += ENTRIES_PER_BENCHED * bench as f64 * HAZARD_PCT[fed as usize];
    }
    if fed {
        let sloddite = (0..own.len())
            .find(|&i| !own[i].ko && (0..4).any(|s| move_slot(sim, seat, bk, vp, i, s).is_some_and(is_pale)));
        if let Some(atk) = sloddite {
            let (mut sum, mut n) = (0.0, 0u32);
            let foe_vp = if vp == VCPU { VOPP } else { VCPU };
            for (j, m) in foe.iter().enumerate().filter(|(_, m)| !m.ko && m.max_hp > 0) {
                let mut ctx = build_damage_calc_context(sim, seat, bk, vp, atk, foe_vp, j);
                let pct = |damage: i64| (damage as f64 * 100.0 / m.max_hp as f64).min(100.0);
                sum += pct(copied_damage(sim, seat, bk, &mut ctx, vp, atk));
                let [plain, fed] = VINES_POWER.map(|p| pct(deterministic_damage(&mut ctx, p, Type::Nature, MoveClass::Special)));
                sum += fed - plain;
                n += 1;
            }
            if n > 0 {
                v += COPIED_CASTS * sum / n as f64;
            }
        }
    }
    v
}

/// The kit's outstanding value, CPU minus opponent. 0 whenever neither side has Sloddite's marks.
pub fn kit_value(sim: &mut Sim, seat: Seat, view: &BattleView) -> f64 {
    if !sim.has_sloddite {
        return 0.0;
    }
    side_value(sim, seat, view, VCPU) - side_value(sim, seat, view, VOPP)
}
