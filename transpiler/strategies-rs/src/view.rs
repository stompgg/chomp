//! Seat translation + engine-view readers + candidate enumeration.
//!
//! The seat transposition is folded into a [`Seat`] value rather than a
//! proxy object wrapping the engine.
//!
//! Convention (inherited from the on-chain CPUs): strategy code sees the
//! CPU as p1 and the opponent as p0 — VIRTUAL indices. `Seat` maps a virtual
//! player index to the physical one on every engine read that takes a player
//! index, MoveSlotLib meta/priority calls included (see the move-slot
//! wrappers below), so per-player move state is read for the right side from
//! either seat.

use chomp_engine::moves::MoveSlotLib;
use chomp_engine::types::TypeCalcLib;
use chomp_engine::{Constants, Engine};
use chomp_engine::Enums::{MonStateIndexName, MoveClass, Type};
use chomp_engine::Structs::{DamageCalcContext, MonStats, MoveMeta};
use chomp_rt::{B256, U256};

use crate::jsrng::JsRng;
use crate::roster::{input_type_of, InputType};
use crate::sim::{HypoMove, Sim};

pub use chomp_engine::Constants::SWITCH_MOVE_INDEX;
pub const NO_OP_INDEX: u8 = Constants::NO_OP_MOVE_INDEX;

/// Virtual player index: the CPU is always 1, the opponent always 0.
pub const VCPU: u8 = 1;
pub const VOPP: u8 = 0;

/// A candidate action (`RevealedMove` in the TS stack).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Mv {
    pub move_index: u8,
    pub extra_data: u16,
}

/// Which physical side this strategy instance plays. `cpu == 1` is the
/// identity seat; `cpu == 0` transposes (the TS `transposeEngine` proxy).
#[derive(Clone, Copy, Debug)]
pub struct Seat {
    pub cpu: u8,
}

impl Seat {
    pub fn flipped(self) -> bool {
        self.cpu == 0
    }

    /// Virtual player index (0 = opp, 1 = cpu) -> physical engine index.
    pub fn phys(self, vp: u8) -> U256 {
        let p = if self.flipped() { 1 - vp } else { vp };
        U256::from(p as u64)
    }
}

// ---------------------------------------------------------------------------
// Engine readers (seat-mapped — the proxy-flipped surface)
// ---------------------------------------------------------------------------

pub fn turn_id(sim: &mut Sim, bk: B256) -> u64 {
    u64::try_from(Engine::getTurnIdForBattleState(&mut sim.world, bk)).unwrap()
}

/// playerSwitchForTurnFlag through the seat: 0/1 flip on the transposed
/// seat (2 = both move passes through), like the proxied getBattleContext.
pub fn switch_flag(sim: &mut Sim, seat: Seat, bk: B256) -> u8 {
    let flag = sim.world.Engine.battleData.read(&bk, |d| d.playerSwitchForTurnFlag);
    if seat.flipped() && flag < 2 {
        1 - flag
    } else {
        flag
    }
}

/// Whether a Time Flip is up, so the next full turn runs with the turn order reversed.
pub fn time_flip_active(sim: &mut Sim, bk: B256) -> bool {
    let flip = crate::roster::addr_of("TimeFlip");
    Engine::getEffectData(&mut sim.world, bk, U256::from(2u64), U256::from(2u64), flip).0
}

/// Preordain calls (its extraData payload).
pub const CALL_MOVE: u16 = 0;
pub const CALL_SWAP: u16 = 1;
pub const CALL_REST: u16 = 2;

/// Whether `slot` is Rubikid's Preordain.
pub fn is_preordain(slot: U256) -> bool {
    !MoveSlotLib::isInline(slot) && MoveSlotLib::toIMoveSet(slot) == crate::roster::addr_of("Preordain")
}

/// The Preordain call an opponent action answers to.
pub fn preordain_class(m: Mv) -> u16 {
    match m.move_index {
        SWITCH_MOVE_INDEX => CALL_SWAP,
        NO_OP_INDEX => CALL_REST,
        _ => CALL_MOVE,
    }
}

/// Blind prior over the opponent's action class [Move, Swap, Rest] from public state only (mainnet
/// human mix 72/16/12; Rest dominates at 0-1 stamina; Swap rises right after the caller enters,
/// most when the caller's same-type attacks hit the opponent super-effectively).
pub fn preordain_prior(sim: &mut Sim, seat: Seat, bk: B256, fresh_entry: bool) -> [f64; 3] {
    let (opp_active, cpu_active) = active_mon_indices(sim, seat, bk);
    if mon_current_stamina(sim, seat, bk, VOPP, opp_active) <= 1 {
        return [0.40, 0.08, 0.52];
    }
    if fresh_entry {
        let (a1, a2) = mon_types(sim, seat, bk, VCPU, cpu_active);
        let (d1, d2) = mon_types(sim, seat, bk, VOPP, opp_active);
        let threat = [a1, a2].iter().filter(|t| **t != Type::None).any(|&t| {
            type_effectiveness(t, d1, 10) * if d2 == Type::None { 10 } else { type_effectiveness(t, d2, 10) } > 100
        });
        let swap = if threat { 0.39 } else { 0.26 };
        return [1.0 - swap - 0.12, swap, 0.12];
    }
    [0.72, 0.16, 0.12]
}

/// Preordain's blind call: the prize-weighted best guess under [`preordain_prior`] (a correct call
/// is worth about 1.1 for Move, 1.6 for Swap, 2.0 for Rest in stamina-equivalents). Never peeks.
pub fn preordain_call(sim: &mut Sim, seat: Seat, bk: B256, fresh_entry: bool) -> u16 {
    let p = preordain_prior(sim, seat, bk, fresh_entry);
    let (opp_active, _) = active_mon_indices(sim, seat, bk);
    let ko = ko_bitmap(sim, seat, bk, VOPP);
    let opp_can_swap = (0..team_size(sim, seat, VOPP)).any(|j| j != opp_active && ko & (1u32 << j) == 0);
    let ev = [p[0] * 1.1, if opp_can_swap { p[1] * 1.6 } else { 0.0 }, p[2] * 2.0];
    let mut best = 0usize;
    for i in 1..3 {
        if ev[i] > ev[best] {
            best = i;
        }
    }
    best as u16
}

/// winnerIndex at `key`, seat-mapped (2 = still running). The engine refuses to execute a
/// finished battle, so a search node has to test this before forking one.
pub fn winner_index(sim: &mut Sim, bk: B256, seat: Seat) -> u8 {
    let w = sim.world.Engine.battleData.get(&bk).winnerIndex;
    if seat.flipped() && w < 2 {
        1 - w
    } else {
        w
    }
}

/// Virtual [opp active, cpu active] — active indices off getBattleContext, seat-swapped.
pub fn active_mon_indices(sim: &mut Sim, seat: Seat, bk: B256) -> (usize, usize) {
    let packed = sim.world.Engine.battleData.read(&bk, |d| d.activeMonIndex);
    let p0 = (packed & 255) as usize;
    let p1 = (packed >> 8) as usize;
    if seat.flipped() {
        (p1, p0)
    } else {
        (p0, p1)
    }
}

/// Team size (constant per battle, valid for fork keys too — served from
/// the Sim cache; the transpiled getter deep-clones BattleConfig per call).
pub fn team_size(sim: &Sim, seat: Seat, vp: u8) -> usize {
    sim.team_size_phys(seat.phys(vp))
}

pub fn ko_bitmap(sim: &mut Sim, seat: Seat, bk: B256, vp: u8) -> u32 {
    let sk = sim.storage_key(bk);
    u64::try_from(Engine::_getKOBitmap(sim.world.Engine.battleConfig.get_mut(&sk), seat.phys(vp))).unwrap() as u32
}

pub fn mon_stats(sim: &mut Sim, seat: Seat, bk: B256, vp: u8, mon: usize) -> MonStats {
    let sk = sim.storage_key(bk);
    Engine::_getTeamMon(sim.world.Engine.battleConfig.get_mut(&sk), seat.phys(vp), U256::from(mon as u64)).stats.clone()
}

pub fn mon_value(sim: &mut Sim, seat: Seat, bk: B256, vp: u8, mon: usize, idx: MonStateIndexName) -> i64 {
    // getMonValueForBattle, minus its per-call storage-key resolution.
    let sk = sim.storage_key(bk);
    let s = &Engine::_getTeamMon(sim.world.Engine.battleConfig.get_mut(&sk), seat.phys(vp), U256::from(mon as u64)).stats;
    (match idx {
        MonStateIndexName::Hp => s.hp,
        MonStateIndexName::Stamina => s.stamina,
        MonStateIndexName::Speed => s.speed,
        MonStateIndexName::Attack => s.attack,
        MonStateIndexName::Defense => s.defense,
        MonStateIndexName::SpecialAttack => s.specialAttack,
        MonStateIndexName::SpecialDefense => s.specialDefense,
        MonStateIndexName::Type1 => s.type1 as u8 as u32,
        MonStateIndexName::Type2 => s.type2 as u8 as u32,
        _ => 0,
    }) as i64
}

/// Delta reads come back sentinel-normalized from the getter (0 for a
/// cleared/switched-out mon), exactly like the TS local engine.
pub fn mon_state(sim: &mut Sim, seat: Seat, bk: B256, vp: u8, mon: usize, idx: MonStateIndexName) -> i64 {
    let sk = sim.storage_key(bk);
    Engine::_readMonStateDelta(sim.world.Engine.battleConfig.get_mut(&sk), seat.phys(vp), U256::from(mon as u64), idx) as i64
}

pub fn mon_max_hp(sim: &mut Sim, seat: Seat, bk: B256, vp: u8, mon: usize) -> i64 {
    mon_value(sim, seat, bk, vp, mon, MonStateIndexName::Hp)
}

pub fn mon_current_hp(sim: &mut Sim, seat: Seat, bk: B256, vp: u8, mon: usize) -> i64 {
    mon_max_hp(sim, seat, bk, vp, mon) + mon_state(sim, seat, bk, vp, mon, MonStateIndexName::Hp)
}

pub fn mon_current_stamina(sim: &mut Sim, seat: Seat, bk: B256, vp: u8, mon: usize) -> i64 {
    mon_value(sim, seat, bk, vp, mon, MonStateIndexName::Stamina)
        + mon_state(sim, seat, bk, vp, mon, MonStateIndexName::Stamina)
}

pub fn mon_current_speed(sim: &mut Sim, seat: Seat, bk: B256, vp: u8, mon: usize) -> i64 {
    mon_value(sim, seat, bk, vp, mon, MonStateIndexName::Speed)
        + mon_state(sim, seat, bk, vp, mon, MonStateIndexName::Speed)
}

pub fn mon_types(sim: &mut Sim, seat: Seat, bk: B256, vp: u8, mon: usize) -> (Type, Type) {
    (
        Type::from_u8(mon_value(sim, seat, bk, vp, mon, MonStateIndexName::Type1) as u8),
        Type::from_u8(mon_value(sim, seat, bk, vp, mon, MonStateIndexName::Type2) as u8),
    )
}

pub fn mon_skip_turn(sim: &mut Sim, seat: Seat, bk: B256, vp: u8, mon: usize) -> bool {
    mon_state(sim, seat, bk, vp, mon, MonStateIndexName::ShouldSkipTurn) != 0
}

/// Raw move slot, or None for an empty lane (mirrors the TS adapter:
/// arena mons always carry 4 real moves, so a zero word means "no slot").
pub fn move_slot(sim: &mut Sim, seat: Seat, bk: B256, vp: u8, mon: usize, mi: usize) -> Option<U256> {
    let sk = sim.storage_key(bk);
    let raw = Engine::_getTeamMon(sim.world.Engine.battleConfig.get_mut(&sk), seat.phys(vp), U256::from(mon as u64)).moves[mi];
    if raw == U256::ZERO {
        None
    } else {
        Some(raw)
    }
}

/// Damage context between the two ACTIVE mons (proxied: both player-index
/// args seat-mapped; the engine now takes explicit mon indices, so each
/// side's active is resolved here).
pub fn damage_calc_context(sim: &mut Sim, seat: Seat, bk: B256, atk_vp: u8, def_vp: u8) -> DamageCalcContext {
    let (opp_active, cpu_active) = active_mon_indices(sim, seat, bk);
    let active_of = |vp: u8| if vp == VCPU { cpu_active } else { opp_active };
    Engine::getDamageCalcContext(
        &mut sim.world,
        bk,
        seat.phys(atk_vp),
        U256::from(active_of(atk_vp) as u64),
        seat.phys(def_vp),
        U256::from(active_of(def_vp) as u64),
    )
}

/// `TYPE_CALC.getTypeEffectiveness` — TypeCalculator delegates straight to
/// TypeCalcLib, so the lib call is the faithful equivalent.
pub fn type_effectiveness(attack: Type, defender: Type, scale: u32) -> i64 {
    TypeCalcLib::getTypeEffectiveness(attack, defender, scale) as i64
}

// ---------------------------------------------------------------------------
// Move-slot wrappers. Meta and priority calls receive the PHYSICAL player index, so a
// move whose meta reads per-player state (stack-scaled power, KV priority
// boosts) quotes the attacker's own state from either seat. Everything else
// about a slot decodes from the packed word or contract immutables.
// ---------------------------------------------------------------------------

pub fn decode_meta(sim: &mut Sim, seat: Seat, bk: B256, vp: u8, mon: usize, slot: U256) -> MoveMeta {
    MoveSlotLib::decodeMeta(
        &mut sim.world,
        slot,
        sim.engine_addr,
        bk,
        seat.phys(vp),
        U256::from(mon as u64),
    )
}

pub fn slot_move_class(sim: &mut Sim, bk: B256, slot: U256) -> MoveClass {
    MoveSlotLib::moveClass(&mut sim.world, slot, sim.engine_addr, bk)
}

/// Physical or Special — the move deals damage (as opposed to Self / Other).
pub fn slot_is_damaging(sim: &mut Sim, bk: B256, slot: U256) -> bool {
    matches!(slot_move_class(sim, bk, slot), MoveClass::Physical | MoveClass::Special)
}

/// The off-chain InputType of a move slot (moves.csv). Inline moves carry no address: None.
pub fn slot_input_type(slot: U256) -> InputType {
    if MoveSlotLib::isInline(slot) { InputType::None } else { input_type_of(MoveSlotLib::toIMoveSet(slot)) }
}

/// Every valid extraData target of a team-slot move for `seat`'s active: validated switch targets
/// for a self-mon move, live opponents for an opponent-mon move. None for a move without one.
pub fn move_targets(sim: &mut Sim, seat: Seat, bk: B256, active: usize, slot: U256) -> Option<Vec<u16>> {
    match slot_input_type(slot) {
        InputType::None => None,
        InputType::SelfMon => Some(
            (0..team_size(sim, seat, VCPU))
                .filter(|&i| i != active && validate(sim, seat, bk, SWITCH_MOVE_INDEX, i as u16))
                .map(|i| i as u16)
                .collect(),
        ),
        InputType::OpponentMon => {
            let ko = ko_bitmap(sim, seat, bk, VOPP);
            Some((0..team_size(sim, seat, VOPP)).filter(|&j| ko & (1u32 << j) == 0).map(|j| j as u16).collect())
        }
    }
}

pub fn slot_move_type(sim: &mut Sim, bk: B256, slot: U256) -> Type {
    MoveSlotLib::moveType(&mut sim.world, slot, sim.engine_addr, bk)
}

/// External move's `accuracy(battleKey)` — duck-typed probe, None when absent.
pub fn slot_external_accuracy(sim: &mut Sim, bk: B256, slot: U256) -> Option<u32> {
    let target = MoveSlotLib::toIMoveSet(slot);
    chomp_engine::dispatch::try_accuracy(&mut sim.world, target, bk)
}

/// Virtual-side hypothetical turn: fork + silent execute with the seat's
/// p0/p1 mapped to physical sides (the transposed `__runHypotheticalFork`
/// arg swap). Returns the fork key.
pub fn apply_hypothetical(sim: &mut Sim, seat: Seat, vp0: Option<HypoMove>, vp1: Option<HypoMove>) -> B256 {
    if seat.flipped() {
        sim.apply_hypothetical(vp1, vp0)
    } else {
        sim.apply_hypothetical(vp0, vp1)
    }
}

/// Seat-mapped hypothetical from an arbitrary source key (depth search forks a child node).
pub fn apply_hypothetical_from(
    sim: &mut Sim,
    seat: Seat,
    src: B256,
    vp0: Option<HypoMove>,
    vp1: Option<HypoMove>,
) -> B256 {
    if seat.flipped() {
        sim.apply_hypothetical_from(src, vp1, vp0)
    } else {
        sim.apply_hypothetical_from(src, vp0, vp1)
    }
}

// ---------------------------------------------------------------------------
// Battle view (battle-view.ts) — read-once snapshot of a position.
// ---------------------------------------------------------------------------

/// Per-slot snapshot: the eager fields every consumer touches. The TS
/// LazyMonView's heavy fields (stamina / types / statDeltaScore / skip)
/// are read on demand from the view's `bk` via the readers above instead
/// of being cached — same values, no cache to keep coherent.
#[derive(Clone, Copy, Debug)]
pub struct MonSnap {
    pub hp: i64,
    pub max_hp: i64,
    pub ko: bool,
}

pub struct BattleView {
    pub bk: B256,
    /// 0 = p0-only, 1 = p1-only (CPU forced switch), 2 = both move —
    /// already seat-flipped (virtual).
    pub switch_flag: u8,
    pub cpu_active: usize,
    pub opp_active: usize,
    /// Global mon-id of the CPU's active mon (for per-mon config lookup, which
    /// keys by identity — distinct from `cpu_active`, the team slot). 0 = unknown.
    pub cpu_active_id: u32,
    pub cpu_ko: u32,
    pub opp_ko: u32,
    /// Virtual p0 (opponent) side, one entry per team slot.
    pub p0: Vec<MonSnap>,
    /// Virtual p1 (CPU) side.
    pub p1: Vec<MonSnap>,
}

fn read_side(sim: &mut Sim, seat: Seat, bk: B256, vp: u8, ko: u32) -> Vec<MonSnap> {
    let size = team_size(sim, seat, vp);
    (0..size)
        .map(|i| {
            let max_hp = mon_max_hp(sim, seat, bk, vp, i);
            let hp = max_hp + mon_state(sim, seat, bk, vp, i, MonStateIndexName::Hp);
            MonSnap { hp, max_hp, ko: (ko & (1 << i)) != 0 }
        })
        .collect()
}

/// Read-once snapshot at `bk` (live key or fork key).
pub fn capture_view(sim: &mut Sim, seat: Seat, bk: B256) -> BattleView {
    let (opp_active, cpu_active) = active_mon_indices(sim, seat, bk);
    let cpu_ko = ko_bitmap(sim, seat, bk, VCPU);
    let opp_ko = ko_bitmap(sim, seat, bk, VOPP);
    let cpu_active_id = sim.mon_id_phys(seat.phys(VCPU), cpu_active);
    BattleView {
        bk,
        switch_flag: switch_flag(sim, seat, bk),
        cpu_active,
        opp_active,
        cpu_active_id,
        cpu_ko,
        opp_ko,
        p0: read_side(sim, seat, bk, VOPP, opp_ko),
        p1: read_side(sim, seat, bk, VCPU, cpu_ko),
    }
}

/// Σ delta/base over the five combat stats (battle-view.ts
/// readStatDeltaScore) — f64 accumulation in source order.
pub fn stat_delta_score(sim: &mut Sim, seat: Seat, bk: B256, vp: u8, mon: usize) -> f64 {
    let stats = mon_stats(sim, seat, bk, vp, mon);
    let mut score = 0.0f64;
    for (base, idx) in [
        (stats.attack, MonStateIndexName::Attack),
        (stats.defense, MonStateIndexName::Defense),
        (stats.specialAttack, MonStateIndexName::SpecialAttack),
        (stats.specialDefense, MonStateIndexName::SpecialDefense),
        (stats.speed, MonStateIndexName::Speed),
    ] {
        if base == 0 {
            continue; // TS: base <= 0 contributes nothing
        }
        score += mon_state(sim, seat, bk, vp, mon, idx) as f64 / base as f64;
    }
    score
}

// ---------------------------------------------------------------------------
// calculateValidMoves — port of CPU._calculateValidMoves (engine-view.ts)
// ---------------------------------------------------------------------------

pub struct ValidMoves {
    pub no_op: Vec<Mv>,
    pub moves: Vec<Mv>,
    pub switches: Vec<Mv>,
}

fn validate(sim: &mut Sim, seat: Seat, bk: B256, move_index: u8, extra_data: u16) -> bool {
    sim.validate_move(bk, seat.phys(VCPU), move_index, extra_data)
}

/// The three candidate buckets. `rng` draws the one team-slot target offered for a move whose
/// off-chain InputType takes one (self-mon / opponent-mon); other moves draw nothing.
pub fn calculate_valid_moves(sim: &mut Sim, seat: Seat, bk: B256, rng: &mut JsRng) -> ValidMoves {
    let t_id = turn_id(sim, bk);
    let p1_team_size = team_size(sim, seat, VCPU);

    // Turn 0: every team slot is an (unvalidated) switch-in choice.
    if t_id == 0 {
        let switches = (0..p1_team_size)
            .map(|i| Mv { move_index: SWITCH_MOVE_INDEX, extra_data: i as u16 })
            .collect();
        return ValidMoves { no_op: vec![], moves: vec![], switches };
    }

    let (_, active_mon_index) = active_mon_indices(sim, seat, bk);

    // Valid switch targets (i != active, validated).
    let mut valid_switch_indices: Vec<usize> = Vec::new();
    for i in 0..p1_team_size {
        if i != active_mon_index && validate(sim, seat, bk, SWITCH_MOVE_INDEX, i as u16) {
            valid_switch_indices.push(i);
        }
    }
    let switches: Vec<Mv> = valid_switch_indices
        .iter()
        .map(|&i| Mv { move_index: SWITCH_MOVE_INDEX, extra_data: i as u16 })
        .collect();

    // A CPU forced-switch turn returns ONLY valid switches.
    if switch_flag(sim, seat, bk) == 1 {
        return ValidMoves { no_op: vec![], moves: vec![], switches };
    }

    // Enumerate valid moves; pick extraData targets like _calculateValidMoves.
    let mut moves: Vec<Mv> = Vec::new();
    for i in 0..4usize {
        let Some(slot) = move_slot(sim, seat, bk, VCPU, active_mon_index, i) else {
            break; // <4-move mon: stop at the real move count
        };

        // extraData target: the engine dropped the on-chain ExtraDataType getter, so consult the
        // off-chain InputType (self-mon → a valid self switch target, opponent-mon → a non-KO
        // opponent), a uniform pick like CPU._calculateValidMoves. Inline moves carry no address and
        // stay 0; a move with no valid target is skipped, matching the Solidity.
        let mut extra_data_to_use: u16 = 0;
        if is_preordain(slot) {
            // Once per switch-in: its self-marker means a recast would do nothing.
            let marker = crate::roster::addr_of("Preordain");
            if Engine::getEffectData(&mut sim.world, bk, seat.phys(VCPU), U256::from(active_mon_index as u64), marker).0 {
                continue;
            }
            extra_data_to_use = preordain_call(sim, seat, bk, false);
        }
        if let Some(targets) = move_targets(sim, seat, bk, active_mon_index, slot) {
            if targets.is_empty() { continue; }
            let r = (rng.next() * targets.len() as f64) as usize;
            extra_data_to_use = targets[r];
        }

        if validate(sim, seat, bk, i as u8, extra_data_to_use) {
            moves.push(Mv { move_index: i as u8, extra_data: extra_data_to_use });
        }
    }

    // A single no-op is always offered on a non-forced-switch turn.
    let no_op = vec![Mv { move_index: NO_OP_INDEX, extra_data: 0 }];
    ValidMoves { no_op, moves, switches }
}

/// Uniform pick (`pickUniform`): None for an empty list.
pub fn pick_uniform(len: usize, rng: &mut JsRng) -> Option<usize> {
    if len == 0 {
        return None;
    }
    Some((rng.next() * len as f64).floor() as usize)
}

/// The stored data word of a named effect on a mon (by physical side), read as an integer level —
/// e.g. Baselight / Angery stacks, or a status's degree under a mask. None if the mon does not carry
/// the effect.
pub fn effect_level(sim: &mut Sim, bk: B256, phys_side: u64, mon: usize, effect_name: &str) -> Option<u64> {
    let a = crate::roster::addr_of(effect_name);
    Engine::getEffects(&mut sim.world, bk, U256::from(phys_side), U256::from(mon as u64))
        .0
        .iter()
        .find(|e| e.effect == a)
        .map(|e| U256::from_be_bytes(e.data.0).to::<u64>())
}

// ---------------------------------------------------------------------------
// Status classes and the mon in front: shared by the persona bots and the measurement labs.

/// `Engine::getMonStatusClass` values.
pub const STATUS_BURN: u8 = 1;
pub const STATUS_FROSTBITE: u8 = 2;
pub const STATUS_SLEEP: u8 = 3;
pub const STATUS_PANIC: u8 = 4;
pub const STATUS_ZAP: u8 = 5;

/// A mon's status class (0 = none, see `STATUS_*`).
pub fn mon_status_class(sim: &mut Sim, seat: Seat, bk: B256, vp: u8, mon: usize) -> u8 {
    // getMonStatusClass, minus its per-call storage-key resolution.
    let sk = sim.storage_key(bk);
    let lanes = sim.world.Engine.battleConfig.read(&sk, |c| c.monStatusLanes);
    let shift = Engine::_statusLaneShift(seat.phys(vp), U256::from(mon as u64));
    ((U256::from(lanes) >> shift.to::<usize>()) & U256::from(15u64)).to::<u8>()
}

/// An affliction (burn, frostbite, sleep, panic, zap): not none, not Blessed.
pub fn is_statused(class: u8) -> bool {
    (STATUS_BURN..=STATUS_ZAP).contains(&class)
}

/// The mon skips its next action: the engine's skip flag, asleep, or zapped.
pub fn skips_turn(sim: &mut Sim, seat: Seat, bk: B256, vp: u8, mon: usize) -> bool {
    let c = mon_status_class(sim, seat, bk, vp, mon);
    c == STATUS_SLEEP || c == STATUS_ZAP || mon_skip_turn(sim, seat, bk, vp, mon)
}

/// The opposing mon that will be in front when moves land: the peeked switch target when the
/// opponent is switching, else its active.
pub fn front_of(view: &BattleView, peek: Option<Mv>) -> usize {
    match peek {
        Some(m) if m.move_index == SWITCH_MOVE_INDEX && (m.extra_data as usize) < view.p0.len() => m.extra_data as usize,
        _ => view.opp_active,
    }
}
