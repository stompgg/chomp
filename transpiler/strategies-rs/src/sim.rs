//! Native battle harness — the ONE place that knows how to stand up a
//! world, execute turns, and fork hypothetical turns. `chomp-ffi`
//! delegates here for its handle API; the batch game runner drives it
//! directly. Semantics mirror the TS harness exactly:
//!
//!  - transient storage resets at every tx boundary (the TS runtime's
//!    depth-0→1 reset) — before validation/reads AND after execution;
//!  - hypothetical turns replicate a one-turn `Engine.executeBatchedTurns` minus the
//!    moveManager gate: the `_turnP*Packed` transients for acting
//!    sides only, then `_executeInternal` on a
//!    cloned fork of the battle's storage (forward-model.ts semantics);
//!  - the fork's storage key EQUALS the fork key (no redirect), so every
//!    engine reader resolves the fork at `battleConfig[forkKey]`.

use std::collections::HashMap;
use std::panic::{catch_unwind, AssertUnwindSafe};

use chomp_engine::world::{deploy_all, ExternalCalls, World};
use chomp_engine::Structs::{Battle, Mon};
use chomp_engine::lib::SubGameLib;
use chomp_engine::{Constants, Engine};
use chomp_rt::{Address, B256, U256};

use crate::bot::{Action, BattleMode};
use crate::view::Mv;

pub const P0: Address = addr(0x01);
pub const P1: Address = addr(0x02);
/// Multi's second seat on each side.
const P2: Address = addr(0x03);
const P3: Address = addr(0x04);
/// The mons a Multi seat brings; the Engine takes no other number.
const SEAT_MONS: usize = 4;
pub const MATCHMAKER: Address = addr(0xcafe);
pub const MOVE_MANAGER: Address = addr(0xbeef);
pub const TEAM_REGISTRY: Address = addr(0xa55e);
pub const ENGINE_ADDR: Address = addr(0xe7);

const fn addr(low: u16) -> Address {
    let mut b = [0u8; 20];
    b[18] = (low >> 8) as u8;
    b[19] = (low & 0xff) as u8;
    Address::new(b)
}

/// Which battlefield field the battle's ruleset installs. Mirrors the deployed
/// DefaultRuleset pairs from EngineAndPeriphery.s.sol: [regen marker, field].
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Field {
    None,
    Flux,
    Elemental,
    Unstable,
}

impl Field {
    pub fn parse(s: &str) -> Option<Field> {
        match s {
            "none" => Some(Field::None),
            "flux" => Some(Field::Flux),
            "elemental" => Some(Field::Elemental),
            "unstable" => Some(Field::Unstable),
            _ => None,
        }
    }

    fn contract_name(self) -> Option<&'static str> {
        match self {
            Field::None => None,
            Field::Flux => Some("FluxField"),
            Field::Elemental => Some("ElementalField"),
            Field::Unstable => Some("UnstableField"),
        }
    }

    /// Flux owns round-end stamina itself, so its ruleset keeps only the resting regen.
    fn regen_marker(self) -> Address {
        match self {
            Field::Flux => Constants::INLINE_REST_REGEN_MARKER,
            _ => Constants::INLINE_STAMINA_REGEN_RULESET,
        }
    }
}

/// Any non-zero, non-sentinel address routes startBattle down the ruleset path.
const FIELD_RULESET: Address = addr(0x05f0);

struct HarnessExt {
    p0_team: Vec<Mon>,
    p1_team: Vec<Mon>,
    /// The teams hold two seats' mons each, fetched one pair of seats at a time.
    multi: bool,
    /// [regen marker, field] — the DefaultRuleset the engine reads at startBattle.
    ruleset_effects: Vec<Address>,
}

impl ExternalCalls for HarnessExt {
    fn ITeamRegistry_getTeams(&mut self, _t: Address, p0: Address, _i0: U256, _p1: Address, _i1: U256) -> (Vec<Mon>, Vec<Mon>, U256, U256, Address) {
        let seat = |team: &[Mon]| match team.split_at_checked(SEAT_MONS) {
            Some((first, second)) if self.multi => if p0 == P2 { second } else { first }.to_vec(),
            _ => team.to_vec(),
        };
        (seat(&self.p0_team), seat(&self.p1_team), U256::ZERO, U256::ZERO, Address::ZERO)
    }

    fn ITeamRegistry_isWhitelistedOpponent(&mut self, _t: Address, _addr: Address) -> bool {
        false // the arena pits two real teams — no phantom/CPU whitelist path
    }

    fn IRuleset_getInitialGlobalEffects(&mut self, _t: Address) -> (Vec<Address>, Vec<B256>) {
        let data = vec![B256::ZERO; self.ruleset_effects.len()];
        (self.ruleset_effects.clone(), data)
    }

    #[allow(clippy::type_complexity)]
    fn ITeamRegistry_getExpAndLevelsForTeams(&mut self, _t: Address, _p0: Address, _i0: U256, _p1: Address, _i1: U256) -> (Vec<U256>, Vec<U256>, Vec<U256>, Vec<U256>, Vec<U256>, Vec<U256>) {
        panic!("getExpAndLevelsForTeams not on the battle path");
    }

    fn IRunRewards_settleRun(&mut self, _t: Address, _player: Address, _battles_won: U256) {}
}

pub fn book_addr(book: &HashMap<String, Address>, name: &str) -> Address {
    *book.get(name).unwrap_or_else(|| panic!("address book missing `{name}`"))
}

/// A world with the book's contracts deployed and the Engine at its address, before any battle.
fn deployed_world(ext: HarnessExt, book: &HashMap<String, Address>) -> (World, Address) {
    let mut world = World::new(Box::new(ext));
    world.Engine = Engine::construct(Constants::GAME_MOVES_PER_MON);
    let engine_addr = book.get("Engine").copied().unwrap_or(ENGINE_ADDR);
    if !book.is_empty() {
        deploy_all(&mut world, &|name: &str| book_addr(book, name));
    }
    world.env.current_contract = engine_addr;
    world.env.block_timestamp = U256::from(1_800_000_000u64);
    world.env.block_number = U256::from(1u64);
    (world, engine_addr)
}

/// A hypothetical (or real) move submission for one side of a turn.
#[derive(Clone, Copy, Debug)]
pub struct HypoMove {
    pub move_index: u8,
    pub salt: u128,
    pub extra_data: u16,
}

/// One live battle: a world + its battle key. Fork keys created by
/// `apply_hypothetical` stay resident (readable like any battle key)
/// until `dispose_fork`.
pub struct Sim {
    pub world: World,
    pub battle_key: B256,
    pub engine_addr: Address,
    /// (p0, p1) team sizes, immutable after `startBattle` — cached so a size
    /// read doesn't deep-clone BattleConfig; view captures read sizes per fork.
    team_sizes: (usize, usize),
    /// (p0, p1) global mon-ids per team slot — carried from the drafted teams
    /// so the CPU can look up per-mon config by identity (the engine only
    /// tracks slots). Empty when the caller doesn't supply ids (config is inert).
    team_ids: (Vec<u32>, Vec<u32>),
    /// BATTLE_MODE_SINGLES / DOUBLES — which execute path a turn takes.
    battle_mode: BattleMode,
    /// A 2-slot battle of four seats: each lane's mons are its own seat's four ([`Sim::lane_roster`]).
    multi: bool,
    /// Keys of disposed forks, whose entries the next forks overwrite in place, and how many keys were made.
    free_forks: Vec<B256>,
    fork_keys: u64,
    /// Every fork made so far, never restored (the personas' fork budget reads it).
    forks: u64,
    /// [`Sim::forks`] when the decision being asked began (`game::ask`; None outside one).
    decision_from: Option<u64>,
    /// Whether either team holds Sloddite's scored moves ([`crate::sloddite::in_teams`]).
    pub has_sloddite: bool,
}

/// One side's half of an `executeBatchedTurns` entry: `[move 8 | extra 16 | salt 104]`.
fn pack_half(mi: u8, salt: u128, extra: u16) -> U256 {
    U256::from(mi) | (U256::from(extra) << 8) | (U256::from(salt) << 24)
}

/// A side's move as the Engine's current-turn word.
pub fn pack_turn(mi: u8, salt: u128, extra: u16) -> U256 {
    Engine::_packRawTurn(pack_half(mi, salt, extra))
}

/// Build a side's raw slot-turn word for `executeBatchedSlotTurns`: slot-0 = (move `m0`, extraData `e0`)
/// in bits 0-23, slot-1 = (`m1`, `e1`) in bits 24-47, `salt` in bits 48-151. extraData carries the
/// target in bits 12-15 (`TARGET_BITS_SHIFT`). The engine's `_packSideTurn` re-encodes this raw form
/// into its internal `_turnP*Packed` layout (adding the move-index offset + real-turn bit).
pub fn pack_side(m0: u8, e0: u16, m1: u8, e1: u16, salt: u128) -> U256 {
    U256::from(m0)
        | (U256::from(e0) << 8)
        | (U256::from(m1) << 24)
        | (U256::from(e1) << 32)
        | (U256::from(salt) << 48)
}

impl Sim {
    /// Stand up a battle world in `mode`. `book` maps contract names to addresses (the arena's
    /// exported address book); when empty, no contracts are deployed (inline-only battles). The rng
    /// oracle is always zero — the engine's inline keccak(p0Salt, p1Salt) path.
    pub fn new(mode: BattleMode, teams: [Vec<Mon>; 2], ids: [Vec<u32>; 2], book: &HashMap<String, Address>, field: Field) -> Sim {
        Sim::start(mode, false, teams, ids, book, field)
    }

    /// A Multi battle: `teams` are each side's two seats' four mons, one seat after the other.
    pub fn new_multi(teams: [Vec<Mon>; 2], ids: [Vec<u32>; 2], book: &HashMap<String, Address>, field: Field) -> Sim {
        Sim::start(BattleMode::Doubles, true, teams, ids, book, field)
    }

    fn start(mode: BattleMode, multi: bool, teams: [Vec<Mon>; 2], ids: [Vec<u32>; 2], book: &HashMap<String, Address>, field: Field) -> Sim {
        let has_sloddite = crate::sloddite::in_teams(&teams);
        let [p0_team, p1_team] = teams;
        let mode_byte = match mode {
            BattleMode::Singles => Constants::BATTLE_MODE_SINGLES,
            BattleMode::Doubles if multi => Constants::BATTLE_MODE_MULTI,
            BattleMode::Doubles => Constants::BATTLE_MODE_DOUBLES,
        };
        // The field's effect address comes from the same book the engine deploys against, so a
        // field battle installs the very contract the arena dispatches.
        let ruleset_effects = field.contract_name().map_or(Vec::new(), |name| vec![field.regen_marker(), book_addr(book, name)]);
        let (mut world, engine_addr) = deployed_world(HarnessExt { p0_team, p1_team, multi, ruleset_effects }, book);
        let (p2, p3) = if multi { (P2, P3) } else { (Address::ZERO, Address::ZERO) };
        for seat in [P0, P1, p2, p3] {
            world.Engine.isMatchmakerFor.get_mut(&seat).set(MATCHMAKER, true);
        }

        let (battle_key, _) = if multi {
            Engine::computePartyKey(&mut world, P0, P1, P2, P3)
        } else {
            Engine::computeBattleKey(&mut world, P0, P1)
        };
        let mut battle = Battle {
            p0: P0,
            p0TeamIndex: 0,
            p1: P1,
            p1TeamIndex: 0,
            // Only Multi seats these two.
            p2,
            p2TeamIndex: 0,
            p3,
            p3TeamIndex: 0,
            teamRegistry: TEAM_REGISTRY,
            rngOracle: Address::ZERO,
            ruleset: if field == Field::None { Constants::INLINE_STAMINA_REGEN_RULESET } else { FIELD_RULESET },
            moveManager: MOVE_MANAGER,
            matchmaker: MATCHMAKER,
            engineHooks: Vec::new(),
        };
        world.env.msg_sender = MATCHMAKER;
        Engine::startBattleWithMode(&mut world, &mut battle, mode_byte);
        world.reset_transient(); // startBattle's tx is over; reads start boundary-clean
        let sk = Engine::_getStorageKey(&mut world, battle_key);
        let ts = world.Engine.battleConfig.get_mut(&sk).teamSizes;
        let team_sizes = ((ts & 0x0f) as usize, (ts >> 4) as usize);
        let [p0_ids, p1_ids] = ids;
        Sim { world, battle_key, engine_addr, team_sizes, team_ids: (p0_ids, p1_ids), battle_mode: mode, multi, free_forks: Vec::new(), fork_keys: 0, forks: 0, decision_from: None, has_sloddite }
    }

    /// A world for P0's self-play run (`Engine.playSubGame`'s held key), with no battle open yet:
    /// each battle of the run starts with [`Sim::start_sub_game`] on the state the last one left.
    pub fn new_run(book: &HashMap<String, Address>) -> Sim {
        let ext = HarnessExt { p0_team: Vec::new(), p1_team: Vec::new(), multi: false, ruleset_effects: Vec::new() };
        let (world, engine_addr) = deployed_world(ext, book);
        Sim { world, battle_key: B256::ZERO, engine_addr, team_sizes: (0, 0), team_ids: (Vec::new(), Vec::new()), battle_mode: BattleMode::Singles, multi: false, free_forks: Vec::new(), fork_keys: 0, forks: 0, decision_from: None, has_sloddite: false }
    }

    /// Open the run's next sub-game as `Engine._startSubGame` does (boundary rules, then `patch`
    /// up to its late ops), from P0. `teams` and `ids` are the fielded mons as the pilots should know
    /// them (p0 lanes below the header's p0Size, then p1's).
    pub fn start_sub_game(&mut self, header: U256, mut patch: Vec<U256>, teams: &[Vec<Mon>; 2], ids: [Vec<u32>; 2]) {
        let world = &mut self.world;
        world.reset_transient();
        world.env.block_timestamp = world.env.block_timestamp + U256::from(1u64);
        world.env.msg_sender = P0;
        self.battle_key = Engine::_startSubGame(world, header, &mut patch);
        world.reset_transient();
        let (p0, p1) = SubGameLib::sizesOf(header);
        self.team_sizes = (p0.to::<usize>(), p1.to::<usize>());
        self.battle_mode = if SubGameLib::modeOf(header) == Constants::BATTLE_MODE_SINGLES { BattleMode::Singles } else { BattleMode::Doubles };
        let [p0_ids, p1_ids] = ids;
        self.team_ids = (p0_ids, p1_ids);
        self.has_sloddite = crate::sloddite::in_teams(teams);
    }

    /// Apply SubGameLib patch ops to the live battle between turns, as `playSubGame` applies its late
    /// ops after the turn-0 send-in.
    pub fn apply_ops(&mut self, mut ops: Vec<U256>) {
        let key = self.battle_key;
        let sk = Engine::_getStorageKey(&mut self.world, key);
        let world = &mut self.world;
        world.reset_transient();
        world.Engine.storageKeyForWrite = sk;
        world.Engine.battleKeyForWrite = key;
        let len = U256::from(ops.len());
        Engine::_applyPatch(world, sk, key, &mut ops, U256::ZERO, len);
        world.reset_transient();
    }

    pub fn mode(&self) -> BattleMode {
        self.battle_mode
    }

    /// Execute one real turn from each side's submission (None = that side does not act), in
    /// this battle's mode: singles via `executeBatchedTurns`, 2-slot via `executeBatchedSlotTurns`.
    pub fn execute(&mut self, moves: [Option<Action>; 2], salts: [u128; 2]) {
        if self.mode() == BattleMode::Singles {
            let mv = |i: usize| moves[i].map(Action::single).unwrap_or(Mv::NO_OP);
            let (a, b) = (mv(0), mv(1));
            self.execute_turn(a.move_index, salts[0], a.extra_data, b.move_index, salts[1], b.extra_data);
        } else {
            let side = |i: usize| {
                let [a, b] = moves[i].map(Action::slots).unwrap_or([Mv::NO_OP; 2]);
                pack_side(a.move_index, a.extra_data, b.move_index, b.extra_data, salts[i])
            };
            self.execute_slot_turn(side(0), side(1));
        }
    }

    /// winnerIndex off the live battle data (2 = battle still running).
    pub fn winner_index(&mut self) -> u8 {
        self.world.Engine.battleData.get(&self.battle_key).winnerIndex
    }

    /// Team size for a PHYSICAL player index (same on every fork — sizes
    /// never change after battle start).
    pub fn team_size_phys(&self, phys: U256) -> usize {
        if phys == U256::ZERO {
            self.team_sizes.0
        } else {
            self.team_sizes.1
        }
    }

    /// The team slots absolute slot `abs` may field: its side's whole team, or in Multi its seat's four.
    pub fn lane_roster(&self, abs: usize) -> std::ops::Range<usize> {
        if self.multi {
            let from = (abs & 1) * SEAT_MONS;
            from..from + SEAT_MONS
        } else {
            0..self.team_size_phys(U256::from((abs >> 1) as u64))
        }
    }

    /// Global mon-id at `slot` for a PHYSICAL player index (0 when no ids were
    /// supplied — config lookups then fall through to unset, i.e. no per-mon move).
    pub fn mon_id_phys(&self, phys: U256, slot: usize) -> u32 {
        let ids = if phys == U256::ZERO { &self.team_ids.0 } else { &self.team_ids.1 };
        ids.get(slot).copied().unwrap_or(0)
    }

    /// Forks made so far on this Sim: monotonic, so
    /// a decision can count what its own work spends.
    pub fn forks(&self) -> u64 {
        self.forks
    }

    /// Start a decision's fork count, returning the enclosing decision's (a rollout's decisions
    /// nest inside the decision that rolls them out); [`Sim::end_decision`] restores it.
    pub fn begin_decision(&mut self) -> Option<u64> {
        self.decision_from.replace(self.forks)
    }
    pub fn end_decision(&mut self, outer: Option<u64>) {
        self.decision_from = outer;
    }

    /// Run `f` with a reverting hypothetical (an Engine panic) contained: on a panic the world's
    /// transient write gates are reset (the revert escaped mid-execute, so its trailing reset never
    /// ran), the decision's start is restored, and the result is None.
    pub fn contained<R>(&mut self, f: impl FnOnce(&mut Sim) -> R) -> Option<R> {
        let from = self.decision_from;
        match catch_unwind(AssertUnwindSafe(|| f(self))) {
            Ok(r) => Some(r),
            Err(_) => {
                self.world.reset_transient();
                self.decision_from = from;
                None
            }
        }
    }

    /// Forks the current decision has made so far (None outside a decision).
    pub fn decision_forks(&self) -> Option<u64> {
        self.decision_from.map(|f| self.forks - f)
    }

    /// Engine-side legality check at a fresh-tx boundary. Every TS
    /// top-level call resets transient storage; owning that reset here
    /// keeps validate reads boundary-clean for the FFI and the native
    /// game loop alike.
    pub fn validate_move(&mut self, bk: B256, phys_player: U256, move_index: u8, extra_data: u16) -> bool {
        self.world.reset_transient();
        Engine::validatePlayerMoveForBattle(
            &mut self.world,
            bk,
            U256::from(move_index as u64),
            phys_player,
            extra_data,
        )
    }


    /// Execute one real turn (both submissions), like the TS harness's
    /// `executeTurn`: fresh-tx boundary, +1s block time, moveManager sender.
    pub fn execute_turn(
        &mut self,
        p0_mi: u8,
        p0_salt: u128,
        p0_extra: u16,
        p1_mi: u8,
        p1_salt: u128,
        p1_extra: u16,
    ) {
        let key = self.battle_key;
        let sk = self.storage_key(key);
        let world = &mut self.world;
        world.reset_transient();
        world.env.block_timestamp = world.env.block_timestamp + U256::from(1u64);
        world.env.msg_sender = world.Engine.battleConfig.read(&sk, |c| c.moveManager);
        let entry = pack_half(p0_mi, p0_salt, p0_extra) | (pack_half(p1_mi, p1_salt, p1_extra) << 128);
        Engine::executeBatchedTurns(world, key, &mut vec![entry]);
        world.reset_transient(); // tx over; subsequent reads are boundary-clean
    }

    /// Execute one DOUBLES turn from each side's packed slot word (see [`pack_side`]) — the doubles
    /// analogue of `execute_turn`, driving `executeBatchedSlotTurns`.
    pub fn execute_slot_turn(&mut self, side0_packed: U256, side1_packed: U256) {
        let key = self.battle_key;
        let sk = self.storage_key(key);
        let world = &mut self.world;
        world.reset_transient();
        world.env.block_timestamp = world.env.block_timestamp + U256::from(1u64);
        world.env.msg_sender = world.Engine.battleConfig.read(&sk, |c| c.moveManager);
        Engine::executeBatchedSlotTurns(world, key, &mut vec![side0_packed, side1_packed]);
        world.reset_transient();
    }

    /// Fork key: a disposed one, or tag nibbles + counter — can never collide with a real
    /// keccak battle key in practice (mirrors the TS forward-model's scheme).
    fn next_fork_key(&mut self) -> B256 {
        self.forks += 1;
        if let Some(key) = self.free_forks.pop() {
            return key;
        }
        self.fork_keys += 1;
        let mut b = [0u8; 32];
        b[0] = 0xf0;
        b[1] = 0xfc;
        b[24..32].copy_from_slice(&self.fork_keys.to_be_bytes());
        B256::new(b)
    }

    /// Clone the battle state tree at `src` under a fresh fork key (battleData +
    /// battleConfig — which carries per-mon + global effects — + the globalKV
    /// entries holding move locks / once-per-game flags). `src` may be the live
    /// key or another fork (depth search); forks have no storage-key redirect
    /// (`_getStorageKey(fork) == fork`), so this nests correctly.
    fn fork_battle_from(&mut self, src: B256) -> B256 {
        let fork = self.next_fork_key();
        let world = &mut self.world;
        let sk = Engine::_getStorageKey(world, src);
        world.Engine.battleData.clone_entry(&src, fork);
        world.Engine.battleConfig.clone_entry(&sk, fork);
        world.Engine.globalKV.clone_entry(&sk, fork);
        world.Engine.globalKVKeySlots.clone_entry(&sk, fork);
        fork
    }

    /// Fork `src`, run ONE silent hypothetical turn on the fork (either side may
    /// be None on a forced-switch turn), return the fork key. PHYSICAL p0/p1 —
    /// seat translation happens in the caller. `src` = live key (1-ply) or a
    /// fork key (deeper plies in the search tree).
    pub fn apply_hypothetical_from(&mut self, src: B256, p0: Option<HypoMove>, p1: Option<HypoMove>) -> B256 {
        let fork = self.fork_battle_from(src);
        let world = &mut self.world;
        world.reset_transient();
        world.env.msg_sender = world.Engine.battleConfig.get_mut(&fork).moveManager;
        if let Some(m) = p0 {
            world.Engine._turnP0Packed = pack_turn(m.move_index, m.salt, m.extra_data);
        }
        if let Some(m) = p1 {
            world.Engine._turnP1Packed = pack_turn(m.move_index, m.salt, m.extra_data);
        }
        world.Engine.storageKeyForWrite = fork;
        world.Engine.battleKeyForWrite = fork; // write-gates (addEffect etc.) check this transient
        Engine::_executeInternal(world, fork, fork, false, false, false); // slotPacked=false (singles)
        world.reset_transient(); // fork tx over; capture reads boundary-clean
        fork
    }

    /// 1-ply hypothetical from the LIVE battle (the common case).
    pub fn apply_hypothetical(&mut self, p0: Option<HypoMove>, p1: Option<HypoMove>) -> B256 {
        let src = self.battle_key;
        self.apply_hypothetical_from(src, p0, p1)
    }

    /// DOUBLES analogue of [`apply_hypothetical_from`]: fork `src`, run ONE silent slot-turn
    /// from each side's packed word (see [`pack_side`]), return the fork key. Mirrors a one-turn
    /// `executeBatchedSlotTurns` (turns come from `_packSideTurn` + `slotPacked=true`); `src` may be
    /// the live key or a fork (depth search).
    pub fn apply_hypothetical_slot(&mut self, src: B256, side0_packed: U256, side1_packed: U256) -> B256 {
        let fork = self.fork_battle_from(src);
        let world = &mut self.world;
        world.reset_transient();
        world.env.msg_sender = world.Engine.battleConfig.get_mut(&fork).moveManager;
        world.Engine._turnP0Packed = Engine::_packSideTurn(side0_packed);
        world.Engine._turnP1Packed = Engine::_packSideTurn(side1_packed);
        world.Engine.storageKeyForWrite = fork;
        world.Engine.battleKeyForWrite = fork; // write-gates (addEffect etc.) check this transient
        Engine::_executeInternal(world, fork, fork, false, false, true); // slotPacked=true, silent
        world.reset_transient();
        fork
    }

    /// Clone `src`'s state under a fresh key WITHOUT running a turn — a rollback point for
    /// counterfactuals that can only be posed after the real turn has already advanced the battle.
    /// Dispose it like any other fork.
    pub fn snapshot(&mut self, src: B256) -> B256 {
        self.fork_battle_from(src)
    }

    /// Storage key for `bk`, as the engine's getters resolve it, without their per-read map lookup
    /// for a fork: a fork's state lives under its own key, which has no storage-key mapping. The
    /// live battle always resolves through the engine (a real key can share the fork prefix).
    #[inline]
    pub fn storage_key(&mut self, bk: B256) -> B256 {
        if bk != self.battle_key && bk.0[0] == 0xf0 && bk.0[1] == 0xfc {
            bk
        } else {
            Engine::_resolveStorageKey(&mut self.world, bk)
        }
    }

    /// Hand a fork's entries to the next fork. Its state is stale from here on.
    pub fn dispose_fork(&mut self, fork: B256) {
        debug_assert!(!self.free_forks.contains(&fork), "fork disposed twice");
        self.free_forks.push(fork);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::config::Pilot;
    use crate::game::{ask, play, Observer, Turn};
    use crate::jsrng::JsRng;

    /// The live battle's state, as text: everything a fork clones from it (battle data, config with
    /// mon states and effects, globalKV and its key slots). Cloning first drops the maps' read
    /// caches, which are not state.
    fn live_state(sim: &mut Sim) -> String {
        let bk = sim.battle_key;
        let sk = sim.storage_key(bk);
        let e = &sim.world.Engine;
        format!("{:?}\n{:?}\n{:?}\n{:?}", e.battleData.get(&bk), e.battleConfig.get(&sk), e.globalKV.get(&sk), e.globalKVKeySlots.get(&sk))
    }

    /// At mid-game positions, runs `pilot`'s decision for each side and checks it left the live
    /// battle untouched.
    struct Isolation {
        pilot: Pilot,
        checked: u32,
    }

    impl Observer for Isolation {
        fn before_decide(&mut self, sim: &mut Sim, turn: &Turn) {
            if turn.t < 3 || turn.t % 3 != 0 || (sim.mode() == BattleMode::Singles && turn.flag != 2) {
                return;
            }
            for side in 0..2 {
                let before = live_state(sim);
                let mut bot = self.pilot.build();
                ask(sim, side, &mut *bot, None, &mut JsRng::new(7));
                assert!(before == live_state(sim), "{} at turn {} side {side} wrote to the live battle", self.pilot.name, turn.t);
                self.checked += 1;
            }
        }
    }

    /// A revert inside a nested decision (a rollout's) hands the outer decision its own fork count back.
    #[test]
    fn contained_restores_the_outer_decision() {
        let team = vec![Mon::default(); 1];
        let mut sim = Sim::new(BattleMode::Singles, [team.clone(), team], [vec![0], vec![0]], &HashMap::new(), Field::None);
        sim.begin_decision();
        sim.forks += 5;
        let reverted: Option<()> = sim.contained(|sim| {
            sim.begin_decision();
            panic!("revert")
        });
        assert!(reverted.is_none());
        assert_eq!(sim.decision_forks(), Some(5));
    }

    /// A pilot's search runs on forks; none of it may write through to the live battle (the
    /// globalKV class of bug: a fork sharing state with the live key).
    #[test]
    fn decisions_leave_the_live_battle_alone() {
        let book = crate::testutil::book();
        for (name, mode) in [
            ("search-shipped", BattleMode::Singles),
            ("doubles-sparse-shipped", BattleMode::Doubles),
            ("explorer", BattleMode::Singles),
            ("maverick-doubles", BattleMode::Doubles),
        ] {
            let pilot = Pilot::named(name);
            let mut obs = Isolation { pilot, checked: 0 };
            for mut m in crate::testutil::basket(mode, 3, &[[pilot; 2]], false) {
                m.max_turns = 25;
                play(&m, book, &mut obs);
            }
            assert!(obs.checked >= 10, "{name}: only {} decisions checked", obs.checked);
        }
    }
}
