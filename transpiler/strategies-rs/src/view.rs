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
/// The observer seat whose virtual side indices are the physical ones (the doubles code's view).
pub(crate) const OBS: Seat = Seat { cpu: 1 };

/// A candidate action (`RevealedMove` in the TS stack).
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Default)]
pub struct Mv {
    pub move_index: u8,
    pub extra_data: u16,
}

impl Mv {
    pub const NO_OP: Mv = Mv { move_index: NO_OP_INDEX, extra_data: 0 };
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

/// Preordain calls (its extraData payload): a move slot 0-3, or one of these.
pub const CALL_SWAP: u16 = 4;
pub const CALL_REST: u16 = 5;

/// Mainnet hit rate of the best single move-slot guess, given the opponent attacks.
const SLOT_HIT: f64 = 0.42;
/// Relative worth of a correct call by what it cancels (every call adds the same boost).
const PRIZE_MOVE: f64 = 1.45;
const PRIZE_SWAP: f64 = 1.05;
const PRIZE_REST: f64 = 1.0;

/// Whether `slot` is Rubikid's Preordain.
pub fn is_preordain(slot: U256) -> bool {
    !MoveSlotLib::isInline(slot) && MoveSlotLib::toIMoveSet(slot) == crate::roster::addr_of("Preordain")
}

/// The Preordain call an opponent action answers to.
pub fn preordain_class(m: Mv) -> u16 {
    match m.move_index {
        SWITCH_MOVE_INDEX => CALL_SWAP,
        NO_OP_INDEX => CALL_REST,
        i => i as u16,
    }
}

/// Blind prior over the opponent's action class [Move, Swap, Rest] from public state only (mainnet
/// human mix 73/10.5/16.5; Rest dominates at 0-1 stamina; Swap rises right after the caller enters).
pub fn preordain_prior(sim: &mut Sim, seat: Seat, bk: B256, fresh_entry: bool) -> [f64; 3] {
    let (opp_active, _) = active_mon_indices(sim, seat, bk);
    let opp = read_team(sim, bk, seat.phys(VOPP), 0, opp_active)[opp_active];
    if opp.stamina() <= 1 {
        return [0.45, 0.08, 0.47];
    }
    if fresh_entry {
        return [0.54, 0.245, 0.215];
    }
    [0.73, 0.105, 0.165]
}

/// Blind odds of each opposing move slot, given it attacks: [`SLOT_HIT`] on its most damaging
/// affordable move against the CPU's active (lowest slot on ties), the rest split over its other
/// affordable slots.
pub fn preordain_slot_odds(sim: &mut Sim, seat: Seat, bk: B256) -> [f64; 4] {
    let (opp_active, cpu_active) = active_mon_indices(sim, seat, bk);
    let stamina = mon_current_stamina(sim, seat, bk, VOPP, opp_active);
    let mut affordable = [false; 4];
    let mut best: Option<(usize, i64)> = None;
    for lane in 0..4 {
        let Some(w) = move_slot(sim, seat, bk, VOPP, opp_active, lane) else { continue };
        let meta = decode_meta(sim, seat, bk, VOPP, opp_active, w);
        if i64::from(meta.stamina) > stamina {
            continue;
        }
        affordable[lane] = true;
        let mut ctx = crate::shared::build_damage_calc_context(sim, seat, bk, VOPP, opp_active, VCPU, cpu_active);
        let dmg = crate::shared::estimate_damage_meta(&mut ctx, &meta);
        if best.is_none_or(|(_, d)| dmg > d) {
            best = Some((lane, dmg));
        }
    }
    let mut odds = [0.0; 4];
    let Some((top, _)) = best else { return odds };
    let others = affordable.iter().filter(|&&a| a).count() - 1;
    for lane in 0..4 {
        if lane == top {
            odds[lane] = if others == 0 { 1.0 } else { SLOT_HIT };
        } else if affordable[lane] {
            odds[lane] = (1.0 - SLOT_HIT) / others as f64;
        }
    }
    odds
}

/// Preordain's blind call: the prize-weighted likeliest exact action under [`preordain_prior`] and
/// [`preordain_slot_odds`]. Never peeks.
pub fn preordain_call(sim: &mut Sim, seat: Seat, bk: B256, fresh_entry: bool) -> u16 {
    let p = preordain_prior(sim, seat, bk, fresh_entry);
    let odds = preordain_slot_odds(sim, seat, bk);
    let (opp_active, _) = active_mon_indices(sim, seat, bk);
    let ko = ko_bitmap(sim, seat, bk, VOPP);
    let opp_can_swap = (0..team_size(sim, seat, VOPP)).any(|j| j != opp_active && ko & (1u32 << j) == 0);
    let mut best = (CALL_REST, p[2] * PRIZE_REST);
    if opp_can_swap && p[1] * PRIZE_SWAP > best.1 {
        best = (CALL_SWAP, p[1] * PRIZE_SWAP);
    }
    for (lane, q) in odds.iter().enumerate() {
        if p[0] * q * PRIZE_MOVE > best.1 {
            best = (lane as u16, p[0] * q * PRIZE_MOVE);
        }
    }
    best.0
}

/// Blind weight of an opposing action under Preordain's call model (its call's mass).
pub fn preordain_call_mass(prior: &[f64; 3], odds: &[f64; 4], call: u16) -> f64 {
    match call {
        CALL_SWAP => prior[1],
        CALL_REST => prior[2],
        lane => prior[0] * odds.get(lane as usize).copied().unwrap_or(0.0),
    }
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
    Engine::_getTeamMon(sim.world.Engine.battleConfig.get_mut(&sk), seat.phys(vp), U256::from(mon as u64)).stats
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
/// One silent turn on a scratch fork from `bk`: the CPU (virtual side 1) plays `own`, the opponent
/// `theirs` (salts 1 and 2), then `read` looks at the fork, which is disposed. None when the turn
/// reverts (contained, [`Sim::contained`]).
pub fn probe_turn<R>(sim: &mut Sim, seat: Seat, bk: B256, own: Mv, theirs: Mv, read: impl FnOnce(&mut Sim, B256) -> R) -> Option<R> {
    let hypo = |m: Mv, salt: u128| Some(HypoMove { move_index: m.move_index, salt, extra_data: m.extra_data });
    let fork = sim.contained(|sim| apply_hypothetical_from(sim, seat, bk, hypo(theirs, 2), hypo(own, 1)))?;
    let r = read(sim, fork);
    sim.dispose_fork(fork);
    Some(r)
}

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

/// Per-slot snapshot of one mon, read in a single storage lookup per side: HP, KO, base stats and
/// the sentinel-normalised stat deltas (exactly what [`mon_value`] / [`mon_state`] return), the
/// skip flag and the types. Evaluators read these instead of making per-feature engine lookups.
#[derive(Clone, Copy, Debug)]
pub struct MonSnap {
    pub hp: i64,
    pub max_hp: i64,
    pub ko: bool,
    /// Base stats and current deltas, indexed by `MonStateIndexName` (Hp ..= SpecialDefense; the
    /// `I_*` constants).
    pub base: [u32; 7],
    pub delta: [i32; 7],
    pub skip: bool,
    pub types: (Type, Type),
    pub crit_bonus: u8,
}

/// [`MonSnap::base`] / [`MonSnap::delta`] lanes.
pub const I_HP: usize = 0;
pub const I_STAMINA: usize = 1;
pub const I_SPEED: usize = 2;
pub const I_ATTACK: usize = 3;
pub const I_DEFENSE: usize = 4;
pub const I_SP_ATTACK: usize = 5;
pub const I_SP_DEFENSE: usize = 6;

const SNAP_NONE: MonSnap =
    MonSnap { hp: 0, max_hp: 0, ko: false, base: [0; 7], delta: [0; 7], skip: false, types: (Type::None, Type::None), crit_bonus: 0 };

impl MonSnap {
    pub fn stamina(&self) -> i64 {
        self.base[I_STAMINA] as i64 + self.delta[I_STAMINA] as i64
    }

    pub fn speed(&self) -> i64 {
        self.base[I_SPEED] as i64 + self.delta[I_SPEED] as i64
    }

    /// (base, delta) of the five combat stats: attack, defense, sp. attack, sp. defense, speed.
    fn combat(&self) -> [(u32, i32); 5] {
        [I_ATTACK, I_DEFENSE, I_SP_ATTACK, I_SP_DEFENSE, I_SPEED].map(|i| (self.base[i], self.delta[i]))
    }

    /// Σ delta/base over the five combat stats — f64 accumulation in source order.
    pub fn stat_delta_score(&self) -> f64 {
        let mut score = 0.0f64;
        for (base, delta) in self.combat() {
            if base != 0 {
                score += delta as f64 / base as f64;
            }
        }
        score
    }

    /// [`crate::shared::build_damage_calc_context`] for this mon attacking `def`, from the
    /// snapshots.
    pub fn damage_ctx(&self, def: &MonSnap) -> DamageCalcContext {
        let current = |m: &MonSnap, i: usize| (m.base[i] as i32 + m.delta[i]) as u32;
        DamageCalcContext {
            attackerAttack: current(self, I_ATTACK),
            attackerSpAtk: current(self, I_SP_ATTACK),
            defenderDef: current(def, I_DEFENSE),
            defenderSpDef: current(def, I_SP_DEFENSE),
            attackerCritBonus: self.crit_bonus,
            defenderType1: def.types.0,
            defenderType2: def.types.1,
        }
    }

    /// Σ clamp(ln(1 + delta/base), ±ln 4) over the five combat stats.
    pub fn stat_sat_score(&self) -> f64 {
        let cap = 4.0f64.ln();
        let mut score = 0.0f64;
        for (base, delta) in self.combat() {
            if base != 0 {
                let ratio = 1.0 + delta as f64 / base as f64;
                score += ratio.max(1e-3).ln().clamp(-cap, cap);
            }
        }
        score
    }
}

/// One side's team snapshot: a fixed-capacity slice (no heap allocation per capture), plus the
/// raw move words of the side's active mon (zero = empty lane, as [`move_slot`] reads them).
#[derive(Clone, Copy, Debug)]
pub struct Side {
    len: usize,
    mons: [MonSnap; 8],
    pub active_moves: [U256; 4],
}

impl std::ops::Deref for Side {
    type Target = [MonSnap];
    fn deref(&self) -> &[MonSnap] {
        &self.mons[..self.len]
    }
}

/// Every mon of PHYSICAL side `phys` at `bk`, from one storage lookup (`ko` = that side's KO
/// bitmap; `active` = the mon whose move words to keep).
pub fn read_team(sim: &mut Sim, bk: B256, phys: U256, ko: u32, active: usize) -> Side {
    let len = sim.team_size_phys(phys);
    let sk = sim.storage_key(bk);
    let cfg = sim.world.Engine.battleConfig.get_mut(&sk);
    let (team, states) = if phys == U256::ZERO { (&cfg.p0Team, &cfg.p0States) } else { (&cfg.p1Team, &cfg.p1States) };
    let mut side = Side { len, mons: [SNAP_NONE; 8], active_moves: team.get(active).map_or([U256::ZERO; 4], |m| m.moves) };
    for i in 0..len {
        let (s, st) = (&team[i].stats, &states[i]);
        let norm = |d: i32| if d == Constants::CLEARED_MON_STATE_SENTINEL { 0 } else { d };
        let base = [s.hp, s.stamina, s.speed, s.attack, s.defense, s.specialAttack, s.specialDefense];
        let delta = [st.hpDelta, st.staminaDelta, st.speedDelta, st.attackDelta, st.defenceDelta, st.specialAttackDelta, st.specialDefenceDelta]
            .map(norm);
        side.mons[i] = MonSnap {
            hp: base[I_HP] as i64 + delta[I_HP] as i64,
            max_hp: base[I_HP] as i64,
            ko: (ko & (1 << i)) != 0,
            base,
            delta,
            skip: st.shouldSkipTurn,
            types: (s.type1, s.type2),
            crit_bonus: s.critBonus,
        };
    }
    side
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
    pub p0: Side,
    /// Virtual p1 (CPU) side.
    pub p1: Side,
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
        p0: read_team(sim, bk, seat.phys(VOPP), opp_ko, opp_active),
        p1: read_team(sim, bk, seat.phys(VCPU), cpu_ko, cpu_active),
    }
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
    valid_moves_within(sim, seat, bk, rng, usize::MAX)
}

/// [`calculate_valid_moves`] for a caller that keeps only the first `room` of the moves followed
/// by the switches: on a turn with moves, the switches are validated only when fewer than `room`
/// moves are valid (otherwise none would be kept, and `switches` comes back empty). Validating a
/// switch draws nothing from `rng`, so the moves and their targets are unchanged.
pub fn valid_moves_within(sim: &mut Sim, seat: Seat, bk: B256, rng: &mut JsRng, room: usize) -> ValidMoves {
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
    let valid_switches = |sim: &mut Sim| -> Vec<Mv> {
        (0..p1_team_size)
            .filter(|&i| i != active_mon_index && validate(sim, seat, bk, SWITCH_MOVE_INDEX, i as u16))
            .map(|i| Mv { move_index: SWITCH_MOVE_INDEX, extra_data: i as u16 })
            .collect()
    };

    // A forced switch offers only switches. When both actives fall at once, the flag still says that both
    // sides act.
    if switch_flag(sim, seat, bk) == 1 || ko_bitmap(sim, seat, bk, VCPU) & (1 << active_mon_index) != 0 {
        return ValidMoves { no_op: vec![], moves: vec![], switches: valid_switches(sim) };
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
            // Locked after a correct call until switch-out: its self-marker means a recast would do nothing.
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

    let switches = if moves.len() < room { valid_switches(sim) } else { Vec::new() };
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
    status_of(status_lanes(sim, bk), seat.phys(vp), mon)
}

/// The battle's packed status lanes (`monStatusLanes`), for [`status_of`].
pub fn status_lanes(sim: &mut Sim, bk: B256) -> U256 {
    let sk = sim.storage_key(bk);
    U256::from(sim.world.Engine.battleConfig.read(&sk, |c| c.monStatusLanes))
}

/// Physical side `phys`'s mon `mon`'s status class in the packed `lanes`.
pub fn status_of(lanes: U256, phys: U256, mon: usize) -> u8 {
    let shift = Engine::_statusLaneShift(phys, U256::from(mon as u64));
    ((lanes >> shift.to::<usize>()) & U256::from(15u64)).to::<u8>()
}

/// An affliction (burn, frostbite, sleep, panic, zap): not none, not Blessed.
pub fn is_statused(class: u8) -> bool {
    (STATUS_BURN..=STATUS_ZAP).contains(&class)
}

/// The mon skips its next action: asleep or zapped (status `class`), or the engine's skip flag.
pub fn skips_turn(class: u8, mon: &MonSnap) -> bool {
    class == STATUS_SLEEP || class == STATUS_ZAP || mon.skip
}

/// The opposing mon that will be in front when moves land: the peeked switch target when the
/// opponent is switching, else its active.
pub fn front_of(view: &BattleView, peek: Option<Mv>) -> usize {
    match peek {
        Some(m) if m.move_index == SWITCH_MOVE_INDEX && (m.extra_data as usize) < view.p0.len() => m.extra_data as usize,
        _ => view.opp_active,
    }
}
