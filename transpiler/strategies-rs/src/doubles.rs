//! Greedy doubles CPU — parameterizable into easy / medium / hard.
//!
//! Doubles differs from singles in three ways this module handles: two active mons per side at absolute slots 0-3 (side = absSlot>>1), a move
//! targets a SLOT via extraData's target nibble (bits 12-15), and `playerSwitchForTurnFlag` is a
//! bitmask of which absolute slots must forced-switch (not the singles 0/1/2).
//!
//! Core is greedy: for each acting slot, the affordable damaging move × live-opponent-slot with the
//! highest estimated immediate damage. The difficulty knob is an epsilon over that greedy pick —
//! with probability `opt_prob` it takes the best option, otherwise a random legal one — so easy
//! throws away most of its optimization and hard always plays the max.


use chomp_engine::moves::MoveSlotLib;
use chomp_engine::Enums::{MonStateIndexName, MoveClass};
use chomp_engine::Engine;
use chomp_engine::Structs::MoveMeta;
use chomp_rt::{B256, U256};

use crate::view::OBS;
use crate::jsrng::JsRng;
use crate::heuristic::better_cpu_config;
use crate::persona::{budget_fallback, deepen_prologue, Band, ForkBudget};
use std::ops::Range;

use crate::roster::{input_type_of, target_spec_of, InputType, TargetSpec};
use crate::shared::{estimate_damage_meta, CONFIG_SETUP_MOVE};
use crate::sim::{pack_side, Sim};
use crate::view::{
    decode_meta, mon_current_hp, mon_current_stamina, mon_max_hp, mon_state, move_slot, read_team, turn_id, MonSnap, Mv,
};

const SWITCH: u8 = 125;
const NO_OP: u8 = 126;
pub const EMPTY_LANE: u32 = 0xFF; // Constants::EMPTY_ACTIVE_LANE
const NO_OP_MOVE: SlotMove = SlotMove { move_index: NO_OP, extra_data: 0 };

/// Non-flipped observer seat: the view helpers' `vp` argument then maps directly to the physical
/// side (0 → p0, 1 → p1), which is all doubles needs (no commit-reveal peek/transposition).

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Difficulty {
    Easy,
    Medium,
    Hard,
}

impl Difficulty {
    /// Probability of taking the greedy-best option instead of a random legal one.
    fn opt_prob(self) -> f64 {
        match self {
            Difficulty::Easy => 0.15,
            Difficulty::Medium => 0.5,
            Difficulty::Hard => 1.0,
        }
    }
}

/// One slot's submission — the singles [`Mv`], aimed by extraData's target nibble.
pub type SlotMove = Mv;

/// The two absolute slots owned by a side (0 → [0,1], 1 → [2,3]).
pub fn side_slots(side: u8) -> [usize; 2] {
    if side == 0 { [0, 1] } else { [2, 3] }
}

/// Encode a target absolute slot as extraData's target nibble — a BITMASK with bit `abs_slot` set
/// (bits 12-15), which the engine decodes via `TargetLib::lowestSlot`.
fn target_bits(abs_slot: usize) -> u16 {
    1u16 << (12 + abs_slot)
}

/// Active mon index per absolute slot (0-3), or EMPTY_LANE for an empty lane.
pub fn active_slots(sim: &mut Sim, bk: B256) -> [u32; 4] {
    let raw = Engine::getActiveSlots(&mut sim.world, bk);
    core::array::from_fn(|i| u64::try_from(raw[i]).unwrap_or(0xFF) as u32)
}

pub fn side_ko_bitmap(sim: &mut Sim, bk: B256, side: u8) -> u32 {
    u64::try_from(Engine::getKOBitmap(&mut sim.world, bk, U256::from(side))).unwrap_or(0) as u32
}

/// First legal switch-in for a slot: lowest standing mon of its roster held by neither of the side's slots
/// (a "switch" to the slot's own mon burns the action for nothing).
fn first_legal_bench(roster: Range<usize>, cpu_ko: u32, slots: &[u32; 4], abs_slot: usize) -> i32 {
    first_legal_bench_except(roster, cpu_ko, slots, abs_slot, -1)
}

/// First legal switch-in for a slot other than `taken`, the mon its partner slot is switching in
/// this turn (both slots sending in one mon wastes the second switch). -1 when none is left.
fn first_legal_bench_except(roster: Range<usize>, cpu_ko: u32, slots: &[u32; 4], abs_slot: usize, taken: i32) -> i32 {
    roster
        .map(|i| i as u32)
        .find(|&i| cpu_ko & (1 << i) == 0 && i != slots[abs_slot] && i != slots[abs_slot ^ 1] && i as i32 != taken)
        .map_or(-1, |i| i as i32)
}

/// Every affordable damaging (move, target-slot) for `my_mon` on `cpu_side`, with estimated
/// damage — shared by the epsilon-greedy pilot and the search's candidate enumeration.
fn damaging_options(sim: &mut Sim, bk: B256, cpu_side: u8, my_mon: u32) -> Vec<(SlotMove, i64)> {
    let opp_side = 1 - cpu_side;
    let opp_abs = side_slots(opp_side);
    let slots = active_slots(sim, bk);
    let opp_ko = side_ko_bitmap(sim, bk, opp_side);

    // Live opponent slots (non-empty, non-KO): (absolute slot, mon index).
    let targets: Vec<(usize, usize)> = opp_abs
        .iter()
        .filter_map(|&t_abs| {
            let mon = slots[t_abs];
            if mon == EMPTY_LANE || (opp_ko & (1 << mon)) != 0 {
                None
            } else {
                Some((t_abs, mon as usize))
            }
        })
        .collect();
    if targets.is_empty() {
        return Vec::new();
    }

    let me = read_team(sim, bk, U256::from(cpu_side), 0, my_mon as usize);
    let them = read_team(sim, bk, U256::from(opp_side), 0, 8);
    let stamina = me[my_mon as usize].stamina();
    // Decode my active mon's up-to-4 move metas once.
    let metas: Vec<(u8, MoveMeta)> = (0..4)
        .filter(|&mi| me.active_moves[mi] != U256::ZERO)
        .map(|mi| (mi as u8, decode_meta(sim, OBS, bk, cpu_side, my_mon as usize, me.active_moves[mi])))
        .collect();

    let mut options: Vec<(SlotMove, i64)> = Vec::new();
    for &(t_abs, t_mon) in &targets {
        let mut ctx = me[my_mon as usize].damage_ctx(&them[t_mon]);
        for (mi, meta) in &metas {
            if meta.stamina as i64 > stamina {
                continue; // unaffordable
            }
            if meta.moveClass != MoveClass::Physical && meta.moveClass != MoveClass::Special {
                continue; // only weigh damaging moves
            }
            let mv = SlotMove { move_index: *mi, extra_data: target_bits(t_abs) };
            // A hand-written getMeta() may quote 0 for a move that does deal damage, so 0 means
            // "unknown", not "harmless" — dropping it here empties the option set and leaves the slot
            // resting all game. Simulate instead of trusting a declared number: nominal power is not
            // damage-this-turn for delayed (Q5), multi-hit (Bubble Bop), or spent (Sneak Attack) moves.
            let dmg = if meta.basePower != 0 {
                estimate_damage_meta(&mut ctx, meta)
            } else {
                probe_damage(sim, bk, cpu_side, my_mon, mv, opp_side, t_mon)
            };
            options.push((mv, dmg));
        }
    }
    options
}

/// Exact damage for one (move, target), by simulating it: fork a turn where only `my_mon`'s slot
/// acts and read how much HP the target actually lost. Used for moves whose power the static quote
/// can't know; costs one fork, so it runs only on moves whose `getMeta()` quotes no power.
fn probe_damage(
    sim: &mut Sim,
    bk: B256,
    cpu_side: u8,
    my_mon: u32,
    mv: SlotMove,
    opp_side: u8,
    t_mon: usize,
) -> i64 {
    let slots = active_slots(sim, bk);
    let [a0, a1] = side_slots(cpu_side);
    // Place the probed action on whichever of my slots holds the acting mon; everything else rests,
    // so the observed HP change is attributable to this move alone.
    let (m0, m1) = if slots[a0] == my_mon {
        (mv, NO_OP_MOVE)
    } else if slots[a1] == my_mon {
        (NO_OP_MOVE, mv)
    } else {
        return 0; // not an active slot this turn
    };
    let mine = pack_side(m0.move_index, m0.extra_data, m1.move_index, m1.extra_data, 0);
    let theirs = pack_side(NO_OP, 0, NO_OP, 0, 0);
    let (side0, side1) = if cpu_side == 0 { (mine, theirs) } else { (theirs, mine) };

    let before = mon_state(sim, OBS, bk, opp_side, t_mon, MonStateIndexName::Hp);
    let fork = sim.apply_hypothetical_slot(bk, side0, side1);
    let after = mon_state(sim, OBS, fork, opp_side, t_mon, MonStateIndexName::Hp);
    sim.dispose_fork(fork);
    (before - after).max(0) // hp deltas run negative; damage is how much further it fell
}

/// Greedy attack for one acting mon: the affordable damaging (move, target-slot) with the highest
/// estimated damage, softened by `difficulty` (epsilon-greedy). None when nothing damaging is
/// affordable (caller rests).
fn greedy_attack(
    sim: &mut Sim,
    bk: B256,
    cpu_side: u8,
    my_mon: u32,
    difficulty: Difficulty,
    rng: &mut JsRng,
) -> Option<SlotMove> {
    let options = damaging_options(sim, bk, cpu_side, my_mon);
    if options.is_empty() {
        return None;
    }
    // Epsilon-greedy: the best option, or (with 1 - opt_prob) a random legal one.
    if rng.next() < difficulty.opt_prob() {
        Some(options.iter().max_by_key(|(_, d)| *d).unwrap().0)
    } else {
        let i = ((rng.next() * options.len() as f64) as usize).min(options.len() - 1);
        Some(options[i].0)
    }
}

/// Pick both of `cpu_side`'s active-slot moves for the current doubles turn.
pub fn pick_side_moves(
    sim: &mut Sim,
    bk: B256,
    cpu_side: u8,
    difficulty: Difficulty,
    rng: &mut JsRng,
) -> Joint {
    let [a0, a1] = side_slots(cpu_side);

    if let Some(sent_in) = sent_in_joint(sim, bk, cpu_side) {
        return sent_in;
    }
    let slots = active_slots(sim, bk);
    let mut attack = |abs: usize| match slots[abs] {
        EMPTY_LANE => NO_OP_MOVE,
        my_mon => greedy_attack(sim, bk, cpu_side, my_mon, difficulty, rng).unwrap_or(NO_OP_MOVE),
    };
    (attack(a0), attack(a1))
}

/// The turns that only send mons in, in roster order: the leads (slot 1 takes the second mon of a shared
/// roster), then a bench for each forced slot. None on a turn both sides act.
fn sent_in_joint(sim: &mut Sim, bk: B256, side: u8) -> Option<Joint> {
    if turn_id(sim, bk) == 0 {
        let [a0, a1] = side_slots(side);
        let lead = |abs: usize| SlotMove { move_index: SWITCH, extra_data: sim.lane_roster(abs).start.max(abs & 1) as u16 };
        return Some((lead(a0), lead(a1)));
    }
    let flag = Engine::getBattleContext(&mut sim.world, bk).playerSwitchForTurnFlag as u32;
    if flag == 2 {
        return None;
    }
    let slots = active_slots(sim, bk);
    Some(forced_joint_model(sim, bk, side, flag & 0x0f, &slots))
}

/// The game's low doubles tiers: with probability `commit` the pair of attacks that KOs most, then lands
/// most damage without overkill, else a random pair. Aiming the slots together is what
/// [`pick_side_moves`] lacks.
pub fn pick_joint_attack(sim: &mut Sim, bk: B256, side: u8, commit: f64, rng: &mut JsRng) -> Joint {
    if let Some(sent_in) = sent_in_joint(sim, bk, side) {
        return sent_in;
    }
    let slots = active_slots(sim, bk);
    let [mine, theirs] = [side_slots(side), side_slots(1 - side)];
    let ko = side_ko_bitmap(sim, bk, 1 - side);
    let hp = theirs.map(|abs| match slots[abs] {
        EMPTY_LANE => 0,
        mon if ko & (1 << mon) != 0 => 0,
        mon => mon_current_hp(sim, OBS, bk, 1 - side, mon as usize),
    });
    if hp == [0, 0] {
        return (NO_OP_MOVE, NO_OP_MOVE);
    }
    let options = mine.map(|abs| {
        let mut out = if slots[abs] == EMPTY_LANE { vec![] } else { damaging_options(sim, bk, side, slots[abs]) };
        out.retain(|(_, damage)| *damage > 0);
        out.sort_by_key(|(m, _)| (m.move_index, m.extra_data));
        if out.is_empty() {
            out.push((NO_OP_MOVE, 0));
        }
        out
    });
    let pairs: Vec<_> = options[0].iter().flat_map(|a| options[1].iter().map(move |b| (*a, *b))).collect();
    if rng.next() >= commit {
        let ((a, _), (b, _)) = pairs[(rng.next() * pairs.len() as f64) as usize];
        return (a, b);
    }
    // (KOs, damage that counts, least overkill), the first pair winning a tie.
    let worth = |pair: &[(SlotMove, i64)]| {
        let (mut kos, mut landed, mut overkill) = (0, 0, 0);
        for (abs, hp) in theirs.into_iter().zip(hp).filter(|(_, hp)| *hp > 0) {
            let dealt: i64 = pair.iter().filter(|(m, _)| m.extra_data == target_bits(abs)).map(|(_, d)| d).sum();
            kos += (dealt >= hp) as i64;
            landed += dealt.min(hp);
            overkill += (dealt - hp).max(0);
        }
        (kos, landed, -overkill)
    };
    let ((a, _), (b, _)) = *pairs.iter().rev().max_by_key(|(a, b)| worth(&[*a, *b])).unwrap();
    (a, b)
}

// ── Doubles maximin search (Phase 3 substrate) ──────────────────────────────
//
// Depth-limited joint-action maximin over the slot-turn forward model, leaves scored by a small
// linear 2-slot evaluator — replaces the myopic epsilon-greedy with forward-model + opponent
// modelling. No-peek, deterministic (fixed salt, earliest-candidate tie-break, forks disposed).

const MAX_DAMAGING: usize = 3; // top damaging (move,target) options per slot, by estimated damage
const MAX_STATUS: usize = 2; // non-damaging (status/setup) move options per slot
const MAX_SLOT_ACTIONS: usize = MAX_DAMAGING + MAX_STATUS + 2; // + pivot switch + rest — never truncated
const MAX_JOINTS: usize = MAX_SLOT_ACTIONS * MAX_SLOT_ACTIONS; // no truncation bias
const WIN: f64 = 1e9;
const LOSS: f64 = -1e9;
/// The doubles evaluator: roster HP%, KOs, live actives' stamina, and their
/// stat boosts at 0.4 per % (40 per delta/base unit). A KO'd active holds its lane until the forced
/// switch, but its stamina and boosts count for nothing.
const W_HP: f64 = 1.0;
const W_KO: f64 = 150.0;
const W_STAMINA: f64 = 2.0;
const W_BOOST: f64 = 40.0;

fn team_size_of(sim: &Sim, side: u8) -> usize {
    sim.team_size_phys(U256::from(side))
}

/// Σ hp% over a side's whole roster.
fn side_roster_hp(team: &[MonSnap]) -> f64 {
    let mut sum = 0.0f64;
    for m in team.iter().filter(|m| m.max_hp > 0) {
        sum += (m.hp.max(0) * 100) as f64 / m.max_hp as f64;
    }
    sum
}

/// Stamina and Σ delta/base boost over a side's live active slots.
fn side_active_terms(side: u8, team: &[MonSnap], slots: &[u32; 4], ko: u32) -> (f64, f64) {
    let (mut stam, mut boost) = (0.0f64, 0.0f64);
    for &abs in &side_slots(side) {
        let mon = slots[abs];
        if mon == EMPTY_LANE || ko & (1 << mon) != 0 {
            continue;
        }
        let m = &team[mon as usize];
        stam += m.stamina() as f64;
        boost += m.stat_delta_score();
    }
    (stam, boost)
}

/// Linear 2-slot position value, `cpu_side`-perspective (higher = better).
fn doubles_eval(sim: &mut Sim, bk: B256, cpu_side: u8) -> f64 {
    let opp_side = 1 - cpu_side;
    let my_ko = side_ko_bitmap(sim, bk, cpu_side);
    let op_ko = side_ko_bitmap(sim, bk, opp_side);
    let (mine, theirs) = (read_team(sim, bk, U256::from(cpu_side), my_ko, 8), read_team(sim, bk, U256::from(opp_side), op_ko, 8));
    let hp = side_roster_hp(&mine) - side_roster_hp(&theirs);
    let ko = (op_ko.count_ones() as i64 - my_ko.count_ones() as i64) as f64;
    let slots = active_slots(sim, bk);
    let (my_stam, my_boost) = side_active_terms(cpu_side, &mine, &slots, my_ko);
    let (op_stam, op_boost) = side_active_terms(opp_side, &theirs, &slots, op_ko);
    let doom = crate::sloddite::doom_value(sim, bk, U256::from(cpu_side), &theirs, W_KO)
        - crate::sloddite::doom_value(sim, bk, U256::from(opp_side), &mine, W_KO);
    W_HP * hp + W_KO * ko + W_STAMINA * (my_stam - op_stam) + W_BOOST * (my_boost - op_boost) + doom
}

/// A doubles value persona's leaf evaluator (`values.rs`); None = the shipped [`doubles_eval`].
pub type DEv = Option<&'static crate::evaluator::DoublesSpec>;

fn leaf_eval(sim: &mut Sim, bk: B256, cpu_side: u8, ev: DEv) -> f64 {
    match ev {
        None => doubles_eval(sim, bk, cpu_side),
        Some(spec) => {
            let opp_side = 1 - cpu_side;
            let my_ko = side_ko_bitmap(sim, bk, cpu_side);
            let op_ko = side_ko_bitmap(sim, bk, opp_side);
            let (mine, theirs) = (read_team(sim, bk, U256::from(cpu_side), my_ko, 8), read_team(sim, bk, U256::from(opp_side), op_ko, 8));
            let slots = active_slots(sim, bk);
            crate::evaluator::doubles_value(spec, cpu_side, &mine, &theirs, my_ko, op_ko, &slots)
        }
    }
}

/// Terminal value once the battle is decided, else None. Mate-distance discounted:
/// more remaining depth = reached sooner, so faster wins / later losses score better.
fn terminal(sim: &mut Sim, bk: B256, cpu_side: u8, depth: u32) -> Option<f64> {
    // The Engine's winner, not a KO count: a revive can clear a KO after the win is locked.
    match sim.world.Engine.battleData.get(&bk).winnerIndex {
        2 => None,
        w if w == cpu_side => Some(WIN + depth as f64),
        _ => Some(LOSS - depth as f64),
    }
}

/// All legal bench targets for a slot: its roster's standing mons not held by either of the side's slots.
fn legal_benches(roster: Range<usize>, ko: u32, slots: &[u32; 4], abs_slot: usize) -> Vec<u16> {
    let side = abs_slot >> 1;
    let ally_abs = side * 2 + (1 - (abs_slot & 1));
    let (ally_mon, own_mon) = (slots[ally_abs], slots[abs_slot]);
    roster
        .map(|i| i as u32)
        .filter(|&i| ko & (1 << i) == 0 && i != ally_mon && i != own_mon)
        .map(|i| i as u16)
        .collect()
}

/// TS `clearMoveUsedBitsOnSwitchIn` with the doubles `side` param: clear the incoming mon's
/// config lane bit; its setup lane bit only clears when it re-enters above half HP.
fn clear_used_bits_on_switch_in(sim: &mut Sim, bk: B256, side: u8, used_bitmap: u32, mon: usize) -> u32 {
    let setup_bit = 1u32 << (mon + SETUP_LANE_BIT_OFFSET);
    let mut b = used_bitmap & !(1u32 << mon);
    if used_bitmap & setup_bit != 0 {
        let mhp = mon_max_hp(sim, OBS, bk, side, mon);
        let hp = mhp + mon_state(sim, OBS, bk, side, mon, MonStateIndexName::Hp);
        if hp * 2 > mhp {
            b &= !setup_bit;
        }
    }
    b
}

const SETUP_LANE_BIT_OFFSET: usize = 8;

/// Candidate actions for one active slot on a normal turn: the TOP-damage (move,target) options
/// (with per-target diversity — the best option against EACH live enemy slot is always included,
/// so focus-fire vs spread are both searchable), non-damaging status/setup moves whose targeting
/// needs no nibble (self-only / none), a pivot switch, and rest. Bench and rest are always kept
/// (never truncated behind damaging options — the singles rest-bug lesson). Empty lane → rest only.
/// `move_used_bitmap` excludes a one-shot setup whose lane bit is set (the engine blocks re-use
/// until the mon switches out, so it would search as a guaranteed no-op).
/// `max_dmg`/`max_status` cap the two option groups (the sparse search's interior nodes run leaner).
#[allow(clippy::too_many_arguments)]
fn slot_candidates_capped(
    sim: &mut Sim,
    bk: B256,
    side: u8,
    abs_slot: usize,
    slots: &[u32; 4],
    max_dmg: usize,
    max_status: usize,
    move_used_bitmap: u32,
) -> Vec<SlotMove> {
    let my_mon = slots[abs_slot];
    if my_mon == EMPTY_LANE {
        return vec![NO_OP_MOVE];
    }
    let setup_locked = move_used_bitmap & (1u32 << (my_mon as usize + SETUP_LANE_BIT_OFFSET)) != 0;
    let mon_id = sim.mon_id_phys(U256::from(side), my_mon as usize) as usize;
    let mut dmg = damaging_options(sim, bk, side, my_mon);
    dmg.sort_by_key(|&(_, d)| -d); // best damage first
    // Best option per distinct target first (≤2 live slots), then next-best overall.
    let mut out: Vec<SlotMove> = Vec::new();
    let mut seen_targets: Vec<u16> = Vec::new();
    for &(sm, _) in &dmg {
        if !seen_targets.contains(&sm.extra_data) {
            seen_targets.push(sm.extra_data);
            out.push(sm);
        }
    }
    for &(sm, _) in &dmg {
        if out.len() >= max_dmg {
            break;
        }
        if !out.contains(&sm) {
            out.push(sm);
        }
    }
    out.truncate(max_dmg);

    // Status/setup moves (non-damaging class, affordable, nibble-free targeting): extraData 0.
    let stamina = mon_current_stamina(sim, OBS, bk, side, my_mon as usize);
    let mut n_status = 0usize;
    for mi in 0..4usize {
        if n_status >= max_status {
            break;
        }
        let Some(slot_w) = move_slot(sim, OBS, bk, side, my_mon as usize, mi) else { break };
        if MoveSlotLib::isInline(slot_w) {
            continue; // inline words are standard attacks (already in damaging options)
        }
        let meta = decode_meta(sim, OBS, bk, side, my_mon as usize, slot_w);
        if meta.moveClass == MoveClass::Physical || meta.moveClass == MoveClass::Special {
            continue;
        }
        if meta.stamina as i64 > stamina {
            continue;
        }
        if setup_locked && better_cpu_config(mon_id, CONFIG_SETUP_MOVE) as usize == mi + 1 {
            continue;
        }
        let addr = MoveSlotLib::toIMoveSet(slot_w);
        let nibble_free = matches!(target_spec_of(addr), TargetSpec::SelfOnly | TargetSpec::NoTarget);
        if nibble_free && input_type_of(addr) == InputType::None {
            out.push(SlotMove { move_index: mi as u8, extra_data: 0 });
            n_status += 1;
        }
    }

    let bench = first_legal_bench(sim.lane_roster(abs_slot), side_ko_bitmap(sim, bk, side), slots, abs_slot);
    if bench >= 0 {
        out.push(SlotMove { move_index: SWITCH, extra_data: bench as u16 });
    }
    out.push(NO_OP_MOVE);
    out
}

/// Every submission `side`'s slot `abs_slot` may make on a normal turn, beyond the search's capped
/// candidates: each move lane the mon can afford, aimed at every slot its target spec allows (each
/// live opposing slot, plus a live ally for any-other-slot moves; no nibble for self-only and
/// untargeted moves; a team-index payload naming each standing own mon for self-mon moves, each
/// standing opposing mon for opponent-mon ones), every legal bench switch, and rest. A configured
/// setup the bitmap has locked is left out. An empty lane rests.
pub fn slot_options(sim: &mut Sim, bk: B256, side: u8, abs_slot: usize, move_used_bitmap: u32) -> Vec<SlotMove> {
    let slots = active_slots(sim, bk);
    let my_mon = slots[abs_slot];
    if my_mon == EMPTY_LANE {
        return vec![NO_OP_MOVE];
    }
    let ko = [side_ko_bitmap(sim, bk, 0), side_ko_bitmap(sim, bk, 1)];
    let live = |abs: usize| slots[abs] != EMPTY_LANE && ko[abs >> 1] & (1 << slots[abs]) == 0;
    let opp_targets: Vec<usize> = side_slots(1 - side).into_iter().filter(|&a| live(a)).collect();
    let ally = side_slots(side).into_iter().find(|&a| a != abs_slot).filter(|&a| live(a));
    let setup_locked = move_used_bitmap & (1u32 << (my_mon as usize + SETUP_LANE_BIT_OFFSET)) != 0;
    let mon_id = sim.mon_id_phys(U256::from(side), my_mon as usize) as usize;
    let stamina = mon_current_stamina(sim, OBS, bk, side, my_mon as usize);
    let mut out = Vec::new();
    for mi in 0..4usize {
        let Some(slot_w) = move_slot(sim, OBS, bk, side, my_mon as usize, mi) else { break };
        let meta = decode_meta(sim, OBS, bk, side, my_mon as usize, slot_w);
        if meta.stamina as i64 > stamina || (setup_locked && better_cpu_config(mon_id, CONFIG_SETUP_MOVE) as usize == mi + 1) {
            continue;
        }
        let (spec, input) = if MoveSlotLib::isInline(slot_w) {
            (TargetSpec::OpponentSlot, InputType::None)
        } else {
            let addr = MoveSlotLib::toIMoveSet(slot_w);
            (target_spec_of(addr), input_type_of(addr))
        };
        let at = |abs: usize| SlotMove { move_index: mi as u8, extra_data: target_bits(abs) };
        let named = |s: usize, mons: Range<usize>| mons.map(|i| i as u16).filter(move |&i| ko[s] & (1 << i) == 0);
        match input {
            InputType::SelfMon => {
                out.extend(named(side as usize, sim.lane_roster(abs_slot)).map(|i| SlotMove { move_index: mi as u8, extra_data: i }));
                continue;
            }
            InputType::OpponentMon => {
                out.extend(named(1 - side as usize, 0..team_size_of(sim, 1 - side)).map(|i| SlotMove { move_index: mi as u8, extra_data: i }));
                continue;
            }
            InputType::None => {}
        }
        match spec {
            TargetSpec::SelfOnly | TargetSpec::NoTarget => out.push(SlotMove { move_index: mi as u8, extra_data: 0 }),
            TargetSpec::OpponentSlot => out.extend(opp_targets.iter().map(|&a| at(a))),
            TargetSpec::AnyOtherSlot => out.extend(opp_targets.iter().chain(ally.iter()).map(|&a| at(a))),
        }
    }
    out.extend(legal_benches(sim.lane_roster(abs_slot), ko[side as usize], &slots, abs_slot).into_iter().map(|b| SlotMove { move_index: SWITCH, extra_data: b }));
    out.push(NO_OP_MOVE);
    out
}

/// Joint (slot0, slot1) actions for a side on a normal turn, capped at MAX_JOINTS.
/// `move_used_bitmap` gates the side's OWN configured setups (0 for opponent/interior models).
pub(crate) fn side_joint(sim: &mut Sim, bk: B256, side: u8, move_used_bitmap: u32) -> Vec<Joint> {
    side_joint_capped(sim, bk, side, MAX_DAMAGING, MAX_STATUS, move_used_bitmap)
}

fn side_joint_capped(
    sim: &mut Sim, bk: B256, side: u8, max_dmg: usize, max_status: usize, move_used_bitmap: u32,
) -> Vec<Joint> {
    let [a0, a1] = side_slots(side);
    let slots = active_slots(sim, bk);
    let c0 = slot_candidates_capped(sim, bk, side, a0, &slots, max_dmg, max_status, move_used_bitmap);
    let c1 = slot_candidates_capped(sim, bk, side, a1, &slots, max_dmg, max_status, move_used_bitmap);
    let cap = (max_dmg + max_status + 2).pow(2);
    // Both slots' pivot is the side's first legal bench, so their two switches name one mon: the
    // double switch sends slot 1 to the next legal bench instead, or is dropped when none is left.
    let other_bench = match (c0.iter().find(|m| m.move_index == SWITCH), c1.iter().find(|m| m.move_index == SWITCH)) {
        (Some(&m0), Some(&m1)) if twin_switch(m0, m1) => {
            first_legal_bench_except(sim.lane_roster(a1), side_ko_bitmap(sim, bk, side), &slots, a1, m0.extra_data as i32)
        }
        _ => -1,
    };
    let mut out = Vec::with_capacity(c0.len() * c1.len());
    for &m0 in &c0 {
        for &m1 in &c1 {
            if !twin_switch(m0, m1) {
                out.push((m0, m1));
            } else if other_bench >= 0 {
                out.push((m0, SlotMove { move_index: SWITCH, extra_data: other_bench as u16 }));
            }
        }
    }
    out.truncate(cap.min(MAX_JOINTS));
    out
}

/// Fork one slot-turn from `bk`: `mine` = cpu_side's joint, `theirs` = the opponent's.
fn fork_joint(sim: &mut Sim, bk: B256, cpu_side: u8, mine: Joint, theirs: Joint) -> B256 {
    let my_word = pack_side(mine.0.move_index, mine.0.extra_data, mine.1.move_index, mine.1.extra_data, 0);
    let th_word = pack_side(theirs.0.move_index, theirs.0.extra_data, theirs.1.move_index, theirs.1.extra_data, 0);
    let (side0, side1) = if cpu_side == 0 { (my_word, th_word) } else { (th_word, my_word) };
    sim.apply_hypothetical_slot(bk, side0, side1)
}

/// A side's deterministic forced-switch resolution (first-legal bench per masked slot, distinct) — the
/// interior-node opponent/self model for forced half-turns (matches the epsilon-greedy baseline).
fn forced_joint_model(sim: &mut Sim, bk: B256, side: u8, mask: u32, slots: &[u32; 4]) -> Joint {
    let ko = side_ko_bitmap(sim, bk, side);
    let [a0, a1] = side_slots(side);
    let pick = |abs: usize, taken: i32| -> SlotMove {
        if mask & (1 << abs) == 0 {
            return NO_OP_MOVE;
        }
        let b = first_legal_bench_except(sim.lane_roster(abs), ko, slots, abs, taken);
        if b >= 0 { SlotMove { move_index: SWITCH, extra_data: b as u16 } } else { NO_OP_MOVE }
    };
    // Two masked slots take two different benches: one mon cannot fill both.
    let m0 = pick(a0, -1);
    (m0, pick(a1, if m0.move_index == SWITCH { m0.extra_data as i32 } else { -1 }))
}

/// Recursive maximin value at `bk`, cpu_side-perspective. Forced half-turns are resolved
/// deterministically and recursed WITHOUT consuming depth (they don't burn horizon; the chain is
/// bounded by roster size / the terminal check).
/// Fail-soft alpha-beta: a value outside `(alpha, beta)` is only a bound on the side it fell.
#[allow(clippy::too_many_arguments)]
fn search_value(
    sim: &mut Sim, bk: B256, cpu_side: u8, depth: u32, alpha: f64, beta: f64, k: &mut Killers, ev: DEv,
) -> f64 {
    search_value_capped(sim, bk, cpu_side, depth, MAX_DAMAGING, MAX_STATUS, alpha, beta, k, ev)
}

pub type Joint = (SlotMove, SlotMove);

/// Per-remaining-depth move-ordering hints shared by sibling nodes: the joint that last won a node
/// and the opponent joint that last refuted a row. Ordering never changes a node's value.
type Killers = [[Option<Joint>; 2]; 8];

const NO_KILLERS: Killers = [[None; 2]; 8];

/// Move `hint` to the front of `list` if present, keeping the others in order.
fn hint_first(list: &mut [Joint], hint: Option<Joint>) {
    let Some(h) = hint else { return };
    if let Some(p) = list.iter().position(|m| *m == h) {
        list[..=p].rotate_right(1);
    }
}

/// The depth-1 joint matrix's top `k_rows` rows by (value desc, index asc), every cell it forked
/// (`INFINITY` = never forked) and each row's value. A row is abandoned once its running minimum
/// ranks at or below the k-th completed row, so the selection is exactly the full matrix's, and a
/// row's value is exact unless it was abandoned (then it is an upper bound).
struct Guide {
    cells: Vec<Vec<f64>>,
    top: Vec<(f64, usize)>,
    rows: Vec<f64>,
}

fn guide_matrix(sim: &mut Sim, bk: B256, cpu_side: u8, my: &[Joint], opp: &[Joint], k_rows: usize, ev: DEv) -> Guide {
    let k_rows = k_rows.max(1);
    let mut k = NO_KILLERS;
    let mut cells = vec![vec![f64::INFINITY; opp.len()]; my.len()];
    let mut col_order: Vec<usize> = (0..opp.len()).collect();
    let mut rows: Vec<usize> = (0..my.len()).collect();
    let mut top: Vec<(f64, usize)> = Vec::with_capacity(k_rows + 1);
    let mut values = vec![f64::INFINITY; my.len()];
    for r in 0..rows.len() {
        let i = rows[r];
        let mut row_val = f64::INFINITY;
        let mut abandoned = false;
        for &j in &col_order {
            if cells[i][j] == f64::INFINITY {
                let child = fork_joint(sim, bk, cpu_side, my[i], opp[j]);
                cells[i][j] = search_value(sim, child, cpu_side, 0, f64::NEG_INFINITY, f64::INFINITY, &mut k, ev);
                sim.dispose_fork(child);
            }
            row_val = row_val.min(cells[i][j]);
            if top.len() >= k_rows {
                let (bv, bi) = top[k_rows - 1];
                if row_val < bv || (row_val == bv && i > bi) {
                    abandoned = true;
                    break;
                }
            }
        }
        if r == 0 {
            // Replies scan in the first row's threat order; the other rows then scan best-first by
            // their cell against the top threat, a cell each of them forks first anyway.
            col_order.sort_by(|&a, &b| cells[i][a].total_cmp(&cells[i][b]));
            let c0 = col_order[0];
            for &i2 in &rows[1..] {
                let child = fork_joint(sim, bk, cpu_side, my[i2], opp[c0]);
                cells[i2][c0] = search_value(sim, child, cpu_side, 0, f64::NEG_INFINITY, f64::INFINITY, &mut k, ev);
                sim.dispose_fork(child);
            }
            rows[1..].sort_by(|&a, &b| cells[b][c0].total_cmp(&cells[a][c0]));
        }
        values[i] = row_val;
        if !abandoned {
            top.push((row_val, i));
            top.sort_by(|a, b| b.0.total_cmp(&a.0).then(a.1.cmp(&b.1)));
            top.truncate(k_rows);
        }
    }
    Guide { cells, top, rows: values }
}

#[allow(clippy::too_many_arguments)]
fn search_value_capped(
    sim: &mut Sim,
    bk: B256,
    cpu_side: u8,
    depth: u32,
    max_dmg: usize,
    max_status: usize,
    alpha: f64,
    beta: f64,
    k: &mut Killers,
    ev: DEv,
) -> f64 {
    if let Some(v) = terminal(sim, bk, cpu_side, depth) {
        return v;
    }
    if depth == 0 {
        return leaf_eval(sim, bk, cpu_side, ev);
    }
    let flag = Engine::getBattleContext(&mut sim.world, bk).playerSwitchForTurnFlag as u32;
    if flag != 2 {
        let mask = flag & 0x0f;
        let slots = active_slots(sim, bk);
        let mine = forced_joint_model(sim, bk, cpu_side, mask, &slots);
        let theirs = forced_joint_model(sim, bk, 1 - cpu_side, mask, &slots);
        if mine == (NO_OP_MOVE, NO_OP_MOVE) && theirs == (NO_OP_MOVE, NO_OP_MOVE) {
            return leaf_eval(sim, bk, cpu_side, ev); // no legal resolution — don't loop
        }
        let child = fork_joint(sim, bk, cpu_side, mine, theirs);
        let v = search_value_capped(sim, child, cpu_side, depth, max_dmg, max_status, alpha, beta, k, ev);
        sim.dispose_fork(child);
        return v;
    }
    let opp_side = 1 - cpu_side;
    let my = side_joint_capped(sim, bk, cpu_side, max_dmg, max_status, 0);
    let opp = side_joint_capped(sim, bk, opp_side, max_dmg, max_status, 0);
    let (mut my, mut opp) = (my, opp);
    let d = (depth as usize).min(k.len() - 1);
    hint_first(&mut my, k[d][0]);
    hint_first(&mut opp, k[d][1]);
    let mut best = f64::NEG_INFINITY;
    for &mine in &my {
        let mut worst = f64::INFINITY;
        let mut refute = 0usize;
        for (j, &theirs) in opp.iter().enumerate() {
            let lo = best.max(alpha);
            let child = fork_joint(sim, bk, cpu_side, mine, theirs);
            let v = search_value_capped(sim, child, cpu_side, depth - 1, max_dmg, max_status, lo, worst.min(beta), k, ev);
            sim.dispose_fork(child);
            if v < worst {
                worst = v;
                refute = j;
            }
            if worst <= lo {
                break; // argmax-invariant row prune (doubles enumeration is rng-free)
            }
        }
        opp[..=refute].rotate_right(1);
        // The reply that refuted this row is tried first against the next.
        k[d][1] = Some(opp[0]);
        if worst > best {
            best = worst;
            k[d][0] = Some(mine);
        }
        if best >= beta {
            break; // the caller already holds a reply at or below this
        }
    }
    best
}

/// Pick `cpu_side`'s two slot moves by depth-1 joint maximin (turn 0: the lead pair; a forced
/// switch: the best legal bench combo; a normal turn: the joint matrix). A reverting hypothetical
/// mid-search is contained to this decision (fall back to resting both slots).
pub fn search_side_moves(sim: &mut Sim, bk: B256, cpu_side: u8, bitmap: &mut u32) -> Joint {
    guarded(sim, bk, cpu_side, bitmap, |sim, bm| search_side_moves_inner(sim, bk, cpu_side, bm, None))
}

/// Run one search decision with a reverting hypothetical contained to it (rest both slots), and
/// book the pick into the side's move-used bitmap.
fn guarded(
    sim: &mut Sim, bk: B256, cpu_side: u8, bitmap: &mut u32, inner: impl FnOnce(&mut Sim, u32) -> Joint,
) -> Joint {
    let bm = *bitmap;
    match sim.contained(|sim| inner(sim, bm)) {
        Some(m) => {
            *bitmap = update_used_bitmap(sim, bk, cpu_side, bm, m);
            m
        }
        None => (NO_OP_MOVE, NO_OP_MOVE),
    }
}

/// TS `finishPick`/`decideSlots` bitmap bookkeeping: a switch clears the incoming mon's
/// bits; playing the configured setup sets its lane bit.
fn update_used_bitmap(sim: &mut Sim, bk: B256, cpu_side: u8, mut bitmap: u32, picked: Joint) -> u32 {
    if turn_id(sim, bk) == 0 {
        bitmap = 0;
    }
    let slots = active_slots(sim, bk);
    let [a0, a1] = side_slots(cpu_side);
    for (abs, m) in [(a0, picked.0), (a1, picked.1)] {
        if m.move_index == SWITCH {
            bitmap = clear_used_bits_on_switch_in(sim, bk, cpu_side, bitmap, m.extra_data as usize);
        } else if m.move_index < 4 {
            let mon = slots[abs];
            if mon == EMPTY_LANE {
                continue;
            }
            let mon_id = sim.mon_id_phys(U256::from(cpu_side), mon as usize) as usize;
            if better_cpu_config(mon_id, CONFIG_SETUP_MOVE) as usize == m.move_index as usize + 1 {
                bitmap |= 1u32 << (mon as usize + SETUP_LANE_BIT_OFFSET);
            }
        }
    }
    bitmap
}

fn search_side_moves_inner(sim: &mut Sim, bk: B256, cpu_side: u8, move_used_bitmap: u32, ev: DEv) -> Joint {
    let [a0, a1] = side_slots(cpu_side);
    let sw = |i: u16| SlotMove { move_index: SWITCH, extra_data: i };

    // Turn 0: SEARCH the lead pair (was hardcoded mons 0/1) — maximin over both sides' send-ins.
    if turn_id(sim, bk) == 0 {
        let my = lead_pairs(sim, cpu_side);
        let mut opp = lead_pairs(sim, 1 - cpu_side);
        return maximin(sim, bk, cpu_side, &my, &mut opp, 0, (sw(0), sw(1)), ev);
    }

    let flag = Engine::getBattleContext(&mut sim.world, bk).playerSwitchForTurnFlag as u32;
    if flag != 2 {
        // Forced-switch turn: ENUMERATE my legal bench combos (was first-legal) and pick the best
        // by search; opponent's forced slots modeled first-legal. Doesn't consume depth.
        let mask = flag & 0x0f;
        let slots = active_slots(sim, bk);
        let cpu_ko = side_ko_bitmap(sim, bk, cpu_side);
        let (m0, m1) = (mask & (1 << a0) != 0, mask & (1 << a1) != 0);
        if !m0 && !m1 {
            return (NO_OP_MOVE, NO_OP_MOVE); // only the opponent is forced
        }
        let b0 = if m0 { legal_benches(sim.lane_roster(a0), cpu_ko, &slots, a0) } else { vec![] };
        let b1 = if m1 { legal_benches(sim.lane_roster(a1), cpu_ko, &slots, a1) } else { vec![] };
        let mut combos: Vec<Joint> = match (m0, m1) {
            (true, true) => switch_pairs(&b0, &b1),
            (true, false) => b0.iter().map(|&x| (sw(x), NO_OP_MOVE)).collect(),
            _ => b1.iter().map(|&y| (NO_OP_MOVE, sw(y))).collect(),
        };
        if combos.is_empty() {
            combos.push((NO_OP_MOVE, NO_OP_MOVE));
        }
        let theirs = forced_joint_model(sim, bk, 1 - cpu_side, mask, &slots);
        let mut k = NO_KILLERS;
        let mut best = combos[0];
        let mut best_val = f64::NEG_INFINITY;
        for &mine in &combos {
            let child = fork_joint(sim, bk, cpu_side, mine, theirs);
            let v = search_value(sim, child, cpu_side, 1, best_val, f64::INFINITY, &mut k, ev);
            sim.dispose_fork(child);
            if v > best_val {
                best_val = v;
                best = mine;
            }
        }
        return best;
    }
    // Normal turn: the depth-1 joint matrix's argmax.
    let my = side_joint(sim, bk, cpu_side, move_used_bitmap);
    let opp = side_joint(sim, bk, 1 - cpu_side, 0);
    let top = guide_matrix(sim, bk, cpu_side, &my, &opp, 1, ev).top;
    my[top[0].1]
}

/// Every lead pair of `cpu_side` with its depth-0 maximin value against every opposing lead pair
/// (the shipped lead search's matrix), exact within `band` of the best (a pair whose worst reply
/// falls below that comes back as an upper bound), in the shipped search's order.
pub fn lead_values(sim: &mut Sim, bk: B256, cpu_side: u8, band: f64) -> Vec<(Joint, f64)> {
    let ev: DEv = None;
    let my = lead_pairs(sim, cpu_side);
    let opp = lead_pairs(sim, 1 - cpu_side);
    let mut k = NO_KILLERS;
    let mut best = f64::NEG_INFINITY;
    let mut out = Vec::with_capacity(my.len());
    for &mine in &my {
        let mut worst = f64::INFINITY;
        for &theirs in &opp {
            let child = fork_joint(sim, bk, cpu_side, mine, theirs);
            let v = search_value(sim, child, cpu_side, 0, best - band, worst, &mut k, ev);
            sim.dispose_fork(child);
            worst = worst.min(v);
            if worst < best - band {
                break;
            }
        }
        best = best.max(worst);
        out.push((mine, worst));
    }
    out
}

/// One read of a doubles position: the absolute-slot actives, each side's KO bitmap and roster.
pub(crate) struct SideBoard {
    pub slots: [u32; 4],
    pub ko: [u32; 2],
    pub teams: [crate::view::Side; 2],
}

impl SideBoard {
    pub(crate) fn read(sim: &mut Sim, bk: B256) -> SideBoard {
        let slots = active_slots(sim, bk);
        let ko = [side_ko_bitmap(sim, bk, 0), side_ko_bitmap(sim, bk, 1)];
        let teams = [0u8, 1].map(|p| read_team(sim, bk, U256::from(p), ko[p as usize], 0));
        SideBoard { slots, ko, teams }
    }

    /// A standing mon in absolute slot `abs`.
    pub(crate) fn live(&self, abs: usize) -> bool {
        self.slots[abs] != EMPTY_LANE && self.ko[abs >> 1] & (1 << self.slots[abs]) == 0
    }
}

/// Every lead pair of `side`: its slots sending in two different mons, in order.
fn lead_pairs(sim: &Sim, side: u8) -> Vec<Joint> {
    let [xs, ys] = side_slots(side).map(|abs| sim.lane_roster(abs).map(|i| i as u16).collect::<Vec<_>>());
    switch_pairs(&xs, &ys)
}

/// Both slots switching: every (x, y) of `xs` × `ys` sending in two different mons, in order.
fn switch_pairs(xs: &[u16], ys: &[u16]) -> Vec<Joint> {
    let sw = |i: u16| SlotMove { move_index: SWITCH, extra_data: i };
    xs.iter().flat_map(|&x| ys.iter().filter(move |&&y| y != x).map(move |&y| (sw(x), sw(y)))).collect()
}

/// Joint maximin argmax of `my` against `opp`, each child searched `depth` more plies. Ties keep
/// the earliest row (`fallback` when `my` is empty). A row stops once its running min cannot beat
/// the best row (argmax-invariant prune), and the reply that refuted it is tried first against the
/// next.
#[allow(clippy::too_many_arguments)]
fn maximin(
    sim: &mut Sim, bk: B256, cpu_side: u8, my: &[Joint], opp: &mut [Joint], depth: u32, fallback: Joint, ev: DEv,
) -> Joint {
    let mut k = NO_KILLERS;
    let (mut best, mut best_val) = (fallback, f64::NEG_INFINITY);
    for &mine in my {
        let mut worst = f64::INFINITY;
        let mut refute = 0usize;
        for (j, &theirs) in opp.iter().enumerate() {
            let child = fork_joint(sim, bk, cpu_side, mine, theirs);
            let v = search_value(sim, child, cpu_side, depth, best_val, worst, &mut k, ev);
            sim.dispose_fork(child);
            if v < worst {
                worst = v;
                refute = j;
            }
            if worst <= best_val {
                break;
            }
        }
        opp[..=refute].rotate_right(1);
        if worst > best_val {
            best_val = worst;
            best = mine;
        }
    }
    best
}

// ── Sparse depth-2 search (guided beam over the joint matrix) ────────────────
//
// Full d2 squares the joint matrix and is unaffordable in the TS client. The sparse search (the
// shape munch ships for doubles Hell) spends d1's budget on a guidance matrix, then deepens only
// the top `SPARSE_ROWS` joints against each one's `SPARSE_REPLIES` most threatening d1 replies,
// with one damaging option and no status move per slot inside interior nodes. Ordering
// worst-reply-first keeps the argmax row prune effective.

const SPARSE_ROWS: usize = 4;
const SPARSE_REPLIES: usize = 2;

/// The shipped sparse search: [`sparse_styled`] keeping the shipped pick (leads and forced switches
/// play the depth-1 paths, d2's edge being in normal turns).
pub fn search_side_moves_sparse(sim: &mut Sim, bk: B256, cpu_side: u8, bitmap: &mut u32) -> Joint {
    sparse_styled(sim, bk, cpu_side, bitmap, &mut |_, v| v.hell)
}

/// [`search_side_moves_sparse`], except that on a normal turn `policy` picks the joint from the
/// root values (its index into `rows`). Leads and forced switches play the shipped search.
pub fn sparse_styled(
    sim: &mut Sim, bk: B256, cpu_side: u8, bitmap: &mut u32,
    policy: &mut dyn FnMut(&mut Sim, &mut JointValues) -> usize,
) -> Joint {
    sparse_styled_with(sim, bk, cpu_side, bitmap, None, policy)
}

/// [`sparse_styled`] under a leaf evaluator (None = the shipped one).
pub fn sparse_styled_with(
    sim: &mut Sim, bk: B256, cpu_side: u8, bitmap: &mut u32, ev: DEv,
    policy: &mut dyn FnMut(&mut Sim, &mut JointValues) -> usize,
) -> Joint {
    guarded(sim, bk, cpu_side, bitmap, |sim, bm| {
        let flag = Engine::getBattleContext(&mut sim.world, bk).playerSwitchForTurnFlag as u32;
        if turn_id(sim, bk) == 0 || flag != 2 {
            return search_side_moves_inner(sim, bk, cpu_side, bm, ev);
        }
        let mut v = sparse_values(sim, bk, cpu_side, bm, ev);
        v.budget.limit = Some(sim.forks() + EXTRA_FORKS);
        let i = policy(sim, &mut v);
        let i = if v.budget.exhausted { v.fallback() } else { i };
        v.rows[i]
    })
}

/// The sparse search's root, valued for a policy that picks among near-best joints (the doubles
/// personas, `persona.rs`): exactly the shipped sparse search's work (the d1 guidance matrix selects
/// the beam, then the top rows are deepened, each against its own worst d1 replies first; its pick
/// is `hell`), kept so a policy pays only for the rows it asks about: [`JointValues::deepen`] forks
/// a row's missing guidance cells and deepens it on demand.
pub struct JointValues {
    cpu_side: u8,
    ev: DEv,
    key: B256,
    opp: Vec<Joint>,
    cells: Vec<Vec<f64>>,
    k: Killers,
    /// The side's joint candidates.
    pub rows: Vec<Joint>,
    /// Guidance (d1) value per row: exact for rows the guidance pass completed or a deepen touched,
    /// else an upper bound.
    pub guide: Vec<f64>,
    /// Deepened value per row and the floor it was searched under (at or below it: an upper bound).
    deep: Vec<Option<(f64, f64)>>,
    /// The row the shipped sparse search picks.
    pub hell: usize,
    /// Rows deepened beyond the shipped beam.
    pub extra: u32,
    /// Rows already checked by [`JointValues::dead`].
    verdicts: crate::fizzle::Verdicts,
    /// A persona's own-work budget for the decision ([`EXTRA_FORKS`]).
    pub(crate) budget: ForkBudget,
}

/// Forks a doubles persona's own work ([`JointValues::deepen`], [`JointValues::add_row`], the dead
/// checks) may spend per decision beyond the shipped root. Work asked for past it is refused and
/// the decision plays [`JointValues::fallback`]; work already under way finishes, so a decision
/// can overshoot by one deepen or check. Count, not time, so the pick is the same on any machine.
/// At 400 it binds on 0.4-1.1% of the promoted personas' normal
/// decisions and changes 0.3-1.0% of picks, capping their own work near 500 forks (from up to
/// 2,700); at 200 it changed 1-5% of picks and cost the Late Bloomer a tenth of its lines and
/// joints novelty (notes/PERSONAS.md, "Fork budgets").
pub const EXTRA_FORKS: u64 = 400;

/// Joints a doubles persona adds to the root per decision for its own preferences (the rows the
/// candidate generator does not offer).
pub const EXTRA_JOINTS: usize = 4;

/// Both slots switching in the same mon (never a legal joint).
pub fn twin_switch(x: SlotMove, y: SlotMove) -> bool {
    x.move_index == SWITCH && y.move_index == SWITCH && x.extra_data == y.extra_data
}

/// [`JointValues`] on a normal turn. The caller has ruled out leads and forced switches.
pub fn sparse_values(sim: &mut Sim, bk: B256, cpu_side: u8, move_used_bitmap: u32, ev: DEv) -> JointValues {
    let my = side_joint(sim, bk, cpu_side, move_used_bitmap);
    let opp = side_joint(sim, bk, 1 - cpu_side, 0);
    let Guide { cells, top, rows: guide } = guide_matrix(sim, bk, cpu_side, &my, &opp, SPARSE_ROWS, ev);
    let n = my.len();
    let mut v = JointValues {
        cpu_side, ev, key: bk, opp, cells, k: NO_KILLERS, rows: my, guide, deep: vec![None; n], hell: top[0].1, extra: 0,
        verdicts: Default::default(), budget: ForkBudget::default(),
    };
    // The d1 argmax survives as the floor.
    let mut best_val = f64::NEG_INFINITY;
    for &(_, i) in &top {
        let floor = best_val;
        let worst = v.deep_row(sim, i, floor);
        v.deep[i] = Some((worst, floor));
        if worst > best_val {
            best_val = worst;
            v.hell = i;
        }
    }
    v
}

impl JointValues {
    /// Row `i` deepened against its `SPARSE_REPLIES` worst d1 replies: exact above `floor`.
    fn deep_row(&mut self, sim: &mut Sim, i: usize, floor: f64) -> f64 {
        let (bk, side, ev) = (self.key, self.cpu_side, self.ev);
        // A row the guidance pass abandoned has unforked replies; fork them first.
        for j in 0..self.opp.len() {
            if self.cells[i][j] == f64::INFINITY {
                let child = fork_joint(sim, bk, side, self.rows[i], self.opp[j]);
                let mut k = NO_KILLERS;
                self.cells[i][j] = search_value(sim, child, side, 0, f64::NEG_INFINITY, f64::INFINITY, &mut k, ev);
                sim.dispose_fork(child);
            }
        }
        self.guide[i] = self.cells[i].iter().copied().fold(f64::INFINITY, f64::min);
        let mut cols: Vec<usize> = (0..self.opp.len()).collect();
        cols.sort_by(|&a, &b| self.cells[i][a].total_cmp(&self.cells[i][b]));
        cols.truncate(SPARSE_REPLIES);
        let mut worst = f64::INFINITY;
        for &j in &cols {
            let child = fork_joint(sim, bk, side, self.rows[i], self.opp[j]);
            let v = search_value_capped(sim, child, side, 1, 1, 0, floor, worst, &mut self.k, ev);
            sim.dispose_fork(child);
            if v < worst {
                worst = v;
            }
            if worst <= floor {
                break; // argmax-invariant row prune
            }
        }
        worst
    }

    /// The opposing joints the dead check holds fixed for this decision (`fizzle.rs`).
    fn replies(&self) -> Vec<Joint> {
        let cells = &self.cells[self.hell];
        let mut cols: Vec<usize> = (0..self.opp.len()).collect();
        cols.sort_by(|&a, &b| cells[a].total_cmp(&cells[b]));
        crate::fizzle::doubles_replies(cols.into_iter().map(|j| self.opp[j]))
    }

    /// The best guidance value.
    pub fn best_guide(&self) -> f64 {
        self.guide.iter().copied().fold(f64::NEG_INFINITY, f64::max)
    }

    /// Add the first `n` of `joints` as rows ([`JointValues::add_row`]), each valued against up to
    /// `replies` replies and abandoned once below the best guidance value (before any is added)
    /// minus `gate`.
    pub fn add_best(&mut self, sim: &mut Sim, joints: impl IntoIterator<Item = Joint>, n: usize, gate: f64, replies: usize) {
        let floor = self.best_guide() - gate;
        for j in joints.into_iter().take(n) {
            self.add_row(sim, j, floor, replies);
        }
    }

    /// Add `joint` (a submission the candidate generator does not offer) as a row valued like the
    /// guidance pass's: its d1 cell against each reply, most threatening first (by the shipped
    /// pick's row), until the running minimum falls to `floor` or below or `replies` cells are
    /// forked (its guidance is then an upper bound; [`JointValues::deepen`] forks the rest).
    /// Returns the row's index, or None when the joint makes the Engine revert.
    pub fn add_row(&mut self, sim: &mut Sim, joint: Joint, floor: f64, replies: usize) -> Option<usize> {
        if let Some(i) = self.rows.iter().position(|r| *r == joint) {
            return Some(i);
        }
        if !self.budget.afford(sim) {
            return None;
        }
        let (bk, side, ev) = (self.key, self.cpu_side, self.ev);
        let hell = self.hell;
        let mut cols: Vec<usize> = (0..self.opp.len()).collect();
        cols.sort_by(|&a, &b| self.cells[hell][a].total_cmp(&self.cells[hell][b]));
        let row = sim.contained(|sim| {
            let mut cells = vec![f64::INFINITY; self.opp.len()];
            let mut val = f64::INFINITY;
            for &j in cols.iter().take(replies) {
                let child = fork_joint(sim, bk, side, joint, self.opp[j]);
                let mut k = NO_KILLERS;
                cells[j] = search_value(sim, child, side, 0, f64::NEG_INFINITY, f64::INFINITY, &mut k, ev);
                sim.dispose_fork(child);
                val = val.min(cells[j]);
                if val <= floor {
                    break;
                }
            }
            (cells, val)
        });
        let (cells, val) = row?;
        self.rows.push(joint);
        self.cells.push(cells);
        self.guide.push(val);
        self.deep.push(None);
        Some(self.rows.len() - 1)
    }
}

impl Band for JointValues {
    fn guide(&self) -> &[f64] {
        &self.guide
    }
    fn hell(&self) -> usize {
        self.hell
    }
    /// Deepened value of the shipped pick (always exact).
    fn hell_value(&self) -> f64 {
        self.deep[self.hell].map_or(f64::NEG_INFINITY, |(v, _)| v)
    }
    fn extra(&self) -> u32 {
        self.extra
    }
    fn fallback(&self) -> usize {
        budget_fallback(self.hell, &self.verdicts, &self.deep)
    }

    /// Deepened value of row `i`, exact above `floor`. A row whose search makes the Engine revert
    /// (only an added row can) is worth nothing.
    fn deepen(&mut self, sim: &mut Sim, i: usize, floor: f64) -> f64 {
        if let Some(v) = deepen_prologue(&self.deep, i, floor, &mut self.budget, sim, &mut self.extra) {
            return v;
        }
        let v = sim.contained(|sim| self.deep_row(sim, i, floor)).unwrap_or(f64::NEG_INFINITY);
        self.deep[i] = Some((v, floor));
        v
    }


    /// Whether joint `i` plays a dead action in either slot (`fizzle.rs`): against the opposing
    /// slots resting, then (for a slot dead there) the opposing joints that switch neither slot,
    /// most threatening to the shipped pick first; a dead move outranks a dead rest. Each row is
    /// checked once per decision.
    fn dead(&mut self, sim: &mut Sim, i: usize) -> crate::fizzle::Dead {
        use crate::fizzle::Dead;
        let (bk, side, joint) = (self.key, self.cpu_side, self.rows[i]);
        let switching = |m: Mv| m.move_index == SWITCH;
        if switching(joint.0) && switching(joint.1) {
            return Dead::Live;
        }
        if let Some(d) = self.verdicts.get(i) {
            return d;
        }
        if !self.budget.afford(sim) {
            return Dead::Move; // unchecked: not known live
        }
        let replies = self.replies();
        self.verdicts.get_or(i, || {
            let dead = crate::fizzle::joint_dead_slots(sim, bk, side, joint, &replies);
            let slot = |s: usize| if s == 0 { joint.0 } else { joint.1 };
            match dead.iter().map(|&s| slot(s).move_index == NO_OP).min() {
                None => Dead::Live,
                Some(true) => Dead::Rest,
                Some(false) => Dead::Move,
            }
        })
    }


    /// Joint `i` with its dead slots resting, if that joint is a row.
    fn rested(&mut self, sim: &mut Sim, i: usize) -> Option<usize> {
        if !self.budget.afford(sim) {
            return None;
        }
        let (bk, side, joint) = (self.key, self.cpu_side, self.rows[i]);
        let replies = self.replies();
        let dead = crate::fizzle::joint_dead_slots(sim, bk, side, joint, &replies);
        let rest = |s: usize, m: Mv| if dead.contains(&s) { NO_OP_MOVE } else { m };
        let want = (rest(0, joint.0), rest(1, joint.1));
        self.rows.iter().position(|r| *r == want)
    }
}

#[cfg(test)]
mod pilot_tests {
    use super::*;
    use crate::bot::BattleMode;
    use crate::config::Pilot;
    use crate::bot::Action;
    use crate::game::{play, Observer, Turn};

    fn field(n: usize) -> (&'static crate::roster::Roster, Vec<crate::game::Match>) {
        let roster = crate::testutil::roster();
        // The difficulty tiers, physical [p0, p1].
        let tiers = [["hard", "hard"], ["medium", "hard"], ["easy", "hard"], ["medium", "medium"], ["easy", "medium"], ["easy", "easy"]];
        let pairs: Vec<[Pilot; 2]> = tiers.iter().map(|p| p.map(|t| Pilot::named(&format!("doubles-{t}")))).collect();
        let m = crate::testutil::basket(BattleMode::Doubles, n, &pairs, true);
        (roster, m)
    }

    /// Moves a tracked `(side, team slot)` submits on the turns it holds a lane.
    struct Track(u8, usize, Vec<u8>);

    impl Observer for Track {
        fn before_execute(&mut self, sim: &mut Sim, turn: &Turn) {
            let slots = active_slots(sim, sim.battle_key);
            let picked = turn.moves[self.0 as usize].map(Action::slots).unwrap_or([NO_OP_MOVE; 2]);
            for (i, abs) in side_slots(self.0).into_iter().enumerate() {
                if slots[abs] == self.1 as u32 {
                    self.2.push(picked[i].move_index);
                }
            }
        }
    }

    /// The stall guard's fallback never plays a row whose deepened value is a revert (−∞): with
    /// only reverting rows to probe it keeps the vetoed pick, and a finite row still wins.
    #[test]
    fn avoid_never_plays_a_reverted_row() {
        let (_, matches) = field(1);
        let m = &matches[0];
        let mut sim = Sim::new(m.mode, m.teams.clone(), m.ids.clone(), crate::testutil::book(), m.field);
        let joint = |i: u8| (SlotMove { move_index: i, extra_data: 0 }, NO_OP_MOVE);
        let revert = Some((f64::NEG_INFINITY, f64::NEG_INFINITY));
        let mut jv = JointValues {
            cpu_side: 0, ev: None, key: sim.battle_key, opp: Vec::new(), cells: vec![Vec::new(); 3], k: NO_KILLERS,
            rows: vec![joint(0), joint(1), joint(2)], guide: vec![3.0, 2.0, 1.0], deep: vec![None, revert, revert], hell: 0, extra: 0, verdicts: Default::default(),
            budget: ForkBudget::default(),
        };
        let vetoed = [jv.rows[0]];
        assert_eq!(crate::persona::avoid_stall(&mut sim, &mut jv, 0, &vetoed), 0, "every probe reverts: keep the pick");
        jv.deep[2] = Some((1.0, f64::NEG_INFINITY));
        assert_eq!(crate::persona::avoid_stall(&mut sim, &mut jv, 0, &vetoed), 2, "a finite row beats a reverting one");
    }

    /// A persona that asks for every row deepened and dead-checked is refused past the budget:
    /// its own work stops within one deepen or check of [`EXTRA_FORKS`], and the decision plays
    /// [`JointValues::fallback`] (the shipped pick unless it is known dead). A decision that
    /// stays within the budget keeps its own pick.
    #[test]
    fn the_fork_budget_caps_a_personas_own_work() {
        let (_, matches) = field(3);
        let book = crate::testutil::book();
        let (mut refused, mut kept) = (0, 0);
        for m in &matches {
            let mut m = m.clone();
            m.max_turns = 12;
            play(&m, book, &mut crate::game::OnExecute(|sim: &mut Sim, turn: &Turn| {
                if turn.t == 0 || turn.flag != 2 {
                    return;
                }
                let bk = sim.battle_key;
                let mut bm = 0;
                let (mut spent, mut fell_back, mut wanted) = (0, false, None);
                let got = sparse_styled(sim, bk, 0, &mut bm, &mut |sim: &mut Sim, jv: &mut JointValues| {
                    let from = sim.forks();
                    let floor = jv.hell_value() - 1e9;
                    for i in (0..jv.rows.len()).rev() {
                        jv.deepen(sim, i, floor);
                        jv.dead(sim, i);
                    }
                    spent = sim.forks() - from;
                    fell_back = jv.budget.exhausted;
                    let last = jv.rows.len() - 1;
                    wanted = Some((jv.rows[last], jv.rows[jv.fallback()]));
                    last
                });
                let (last, fallback) = wanted.expect("a normal turn runs the policy");
                assert!(spent < EXTRA_FORKS + 200, "the persona's work spent {spent} forks");
                if fell_back {
                    assert_eq!(got, fallback, "an exhausted decision plays the fallback");
                    refused += 1;
                } else {
                    assert_eq!(got, last, "a decision within the budget keeps its pick");
                    kept += 1;
                }
            }));
        }
        assert!(refused > 0 && kept + refused > 5, "refused {refused}, kept {kept}");
    }

    /// Every mon must be able to take a real action in doubles. A move whose hand-written
    /// `getMeta()` quotes `basePower: 0` used to be dropped from the option set, which left a mon
    /// with an all-custom kit (Iblivion) with nothing to pick and resting every turn of every game.
    #[test]
    fn first_legal_bench_skips_both_of_the_sides_slots() {
        let slots = [0, 1, 2, 1]; // slot 3 holds mon 1, its ally (slot 2) mon 2
        assert_eq!(first_legal_bench(0..4, 0b0001, &slots, 3), 3, "skips the slot's own mon and the ally's");
        assert_eq!(first_legal_bench(0..4, 0b1101, &slots, 3), -1, "an exhausted bench rests");
        assert_eq!(first_legal_bench(0..4, 0, &[0, 1, 9, 9], 0), 2, "a lead slot never offers itself");
        assert_eq!(first_legal_bench_except(0..4, 0b0001, &slots, 3, 0), 3, "a KO'd mon is never the fallback");
        assert_eq!(first_legal_bench_except(0..4, 0, &slots, 3, 0), 3, "skips the partner's switch-in");
        assert_eq!(first_legal_bench_except(0..4, 0b0001, &slots, 3, 3), -1, "no other bench: rest");
    }

    /// In Multi every CPU that plays it fields each lane from that lane's own seat, to the end of a battle.
    #[test]
    fn multi_lanes_keep_to_their_seat() {
        use crate::game::ask;
        let (roster, book) = (crate::testutil::roster(), crate::testutil::book());
        let ids: Vec<u32> = roster.mons.iter().take(8).map(|m| m.id).collect();
        let team = [&ids[..4], &ids[4..]].map(|seat| crate::draft::team(roster, seat)).concat();
        let duels = [["joint-easy", "joint-medium"], ["doubles-search-d1", "joint-medium"], ["joint-medium", "doubles-sparse-shipped"]];
        for names in duels {
            let mut sim = Sim::new_multi([team.clone(), team.clone()], [ids.clone(), ids.clone()], book, crate::sim::Field::None);
            let mut bots = names.map(|name| crate::config::Pilot::named(name).build());
            let mut rng = JsRng::new(5);
            let mut turns = 0;
            while sim.winner_index() == 2 {
                assert!(turns < 200, "{names:?}: no winner");
                let moves = [0, 1].map(|side| Some(ask(&mut sim, side, &mut *bots[side], None, &mut rng)));
                sim.execute(moves, [turns + 1, turns + 101]);
                turns += 1;
                let bk = sim.battle_key;
                for (abs, mon) in active_slots(&mut sim, bk).into_iter().enumerate() {
                    assert!(mon == EMPTY_LANE || sim.lane_roster(abs).contains(&(mon as usize)), "{names:?}: mon {mon} in lane {abs}");
                }
            }
        }
    }

    #[test]
    fn every_mon_can_act_in_doubles() {
        let (roster, matches) = field(240);
        let book = crate::testutil::book();
        for mon in &roster.mons {
            let appearances: Vec<(&crate::game::Match, usize)> =
                matches.iter().filter_map(|m| m.side_of(mon.id).map(|s| (m, s))).collect();
            assert!(!appearances.is_empty(), "{} never drafted — widen the sample", mon.name);
            let acted = appearances.iter().any(|&(m, side)| {
                let pos = m.ids[side].iter().position(|&x| x == mon.id).unwrap();
                let mut t = Track(side as u8, pos, Vec::new());
                play(m, book, &mut t);
                t.2.iter().any(|&mi| mi != NO_OP && mi != SWITCH)
            });
            assert!(acted, "{} never used a move in {} doubles appearances", mon.name, appearances.len());
        }
    }

    /// The probe must actually price a zero-quote move: Iblivion's kit is entirely hand-written
    /// `IMoveSet`, so every one of its damage options comes from simulation.
    #[test]
    fn probe_prices_a_zero_quote_kit() {
        let (roster, matches) = field(240);
        let book = crate::testutil::book();
        let iblivion = roster.mons.iter().find(|m| m.name == "Iblivion").expect("Iblivion in roster").id;
        let priced = matches.iter().filter_map(|m| m.side_of(iblivion).map(|s| (m, s))).any(|(m, side)| {
            let mut sim = Sim::new(BattleMode::Doubles, m.teams.clone(), m.ids.clone(), book, m.field);
            let bk = sim.battle_key;
            // Turn 0 is the send-in; step once so both sides have live actives to price against.
            sim.execute_slot_turn(pack_side(SWITCH, 0, SWITCH, 1, 0), pack_side(SWITCH, 0, SWITCH, 1, 0));
            let mon = m.ids[side].iter().position(|&x| x == iblivion).unwrap() as u32;
            damaging_options(&mut sim, bk, side as u8, mon).iter().any(|&(_, d)| d > 0)
        });
        assert!(priced, "probe never produced a non-zero damage estimate for Iblivion's all-custom kit");
    }
}
