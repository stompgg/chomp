// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

// Move index uses 7 bits (0-127), with upper bit of uint8 reserved for isRealTurn flag
// Special move indices (not shifted):
// 126 = 2^7 - 2, 125 = 2^7 - 3
uint8 constant NO_OP_MOVE_INDEX = 126;
uint8 constant SWITCH_MOVE_INDEX = 125;

// Regular move indices (0-3) are stored +1 to avoid zero-value ambiguity:
// Stored 0 = "no move set", Stored 1 = move 0, Stored 2 = move 1, etc.
// When storing: if moveIndex < SWITCH_MOVE_INDEX, store moveIndex + 1
// When reading: if storedIndex < SWITCH_MOVE_INDEX, return storedIndex - 1
uint8 constant MOVE_INDEX_OFFSET = 1;

// Bit mask and shift for packed move index (lower 7 bits = moveIndex, bit 7 = isRealTurn)
uint8 constant MOVE_INDEX_MASK = 0x7F;
uint8 constant IS_REAL_TURN_BIT = 0x80;

uint256 constant SWITCH_PRIORITY = 6;
uint32 constant DEFAULT_PRIORITY = 3;
uint32 constant DEFAULT_STAMINA = 5;

uint32 constant CRIT_NUM = 3;
uint32 constant CRIT_DENOM = 2;
uint32 constant DEFAULT_CRIT_RATE = 5;

uint32 constant DEFAULT_VOL = 10;
uint32 constant DEFAULT_ACCURACY = 100;

int32 constant CLEARED_MON_STATE_SENTINEL = type(int32).max - 1;

// Packed MonState with all deltas set to CLEARED_MON_STATE_SENTINEL and bools set to false
// Layout (LSB to MSB): hpDelta, staminaDelta, speedDelta, attackDelta, defenceDelta, specialAttackDelta, specialDefenceDelta, isKnockedOut, shouldSkipTurn
// 7 x 0x7FFFFFFE (int32.max - 1) + 2 x 0x00 (false)
uint256 constant PACKED_CLEARED_MON_STATE = 0x00007FFFFFFE7FFFFFFE7FFFFFFE7FFFFFFE7FFFFFFE7FFFFFFE7FFFFFFE;

// Fixed move-lane count for Engine-internal team storage (StoredMon.moves). A compile-time
// constant by necessity (fixed-size array): raising it means an Engine redeploy. Matches
// GAME_MOVES_PER_MON; readers treat a zero lane as "no move here".
uint256 constant MOVE_LANES_PER_MON = 4;

uint8 constant PLAYER_EFFECT_BITS = 6;
uint8 constant MAX_EFFECTS_PER_MON = uint8(2 ** PLAYER_EFFECT_BITS) - 1; // 63
uint256 constant EFFECT_SLOTS_PER_MON = 64; // Stride for per-mon effect storage (2^6)
uint256 constant EFFECT_COUNT_MASK = 0x3F; // 6 bits = max count of 63

address constant TOMBSTONE_ADDRESS = address(0xdead);

// Sentinel ruleset address: when passed as battle.ruleset, the Engine adds
// inline StaminaRegen as a global effect without calling an external contract.
// Also valid as a marker ENTRY in a ruleset's effect array (see INLINE_REST_REGEN_MARKER),
// which is how a ruleset carrying real global effects keeps the inline regen path.
address constant INLINE_STAMINA_REGEN_RULESET = address(0x57A); // "STA"mina

// Marker entry for a ruleset that wants only the resting (NO_OP AfterMove) half of inline regen —
// for global effects that own round-end stamina themselves. Marker entries are folded into
// BattleConfig.inlineRegenFlags at startBattle and are never stored or called.
address constant INLINE_REST_REGEN_MARKER = address(0x57B);

// BattleConfig.inlineRegenFlags bits: which halves of the Engine's inline stamina regen run.
uint8 constant INLINE_REGEN_REST = 0x1; // AfterMove, when the mon rested (NO_OP)
uint8 constant INLINE_REGEN_ROUND_END = 0x2; // RoundEnd, on full two-player turns
uint8 constant INLINE_REGEN_ALL = INLINE_REGEN_REST | INLINE_REGEN_ROUND_END;
uint8 constant RNG_ORACLE_FLAG = 0x4; // Battle uses an external rngOracle; kept here to avoid its cold slot
// Some effect in the battle subscribes to OnComputeOrder; kept here so turns without one skip the pass.
// Set when such an effect is added, cleared by the first turn whose pass finds none.
uint8 constant ORDER_HOOKS_FLAG = 0x8;

// actedSlotsThisTurnMask once both singles actives (absolute slots 0 and 2) have acted.
uint256 constant SINGLES_ALL_SLOTS_ACTED = 0x5;

// Sentinel moveManager address: when a battle's moveManager is set to this, the battle uses the
// Engine's built-in dual-signed buffer flow (submitTurnMoves / executeBuffered) instead of an
// external ICommitManager contract. The built-in submit/drain entrypoints require this sentinel.
address constant BUILTIN_DUAL_SIGNED_MANAGER = address(0x5165); // "SIGS" - built-in dual-signed

// Opponent of a self-play sub-game (Engine.playSubGame): the caller supplies both teams and both sides'
// moves. It can approve no matchmaker, so ordinary battles can't name it.
address constant SELF_PLAY = address(0x5E1F); // "SELF"

// Bit 15 of stepsBitmap: when set, Engine skips the external shouldApply() call
uint16 constant ALWAYS_APPLIES_BIT = 0x8000;

// Bits 10-13 of stepsBitmap: exclusive-status class (0 = not a status; 1-14 = a deployable
// status class; 15 is reserved for test-only mocks and rejected in src/ by the validator).
// Each status declares its own id (an internal STATUS_CLASS constant folded into its
// getStepsBitmap()); validateEffectBitmaps.py asserts uniqueness across src/. The Engine keys
// the per-mon status lane (BattleConfig.monStatusLanes) off these bits — it holds no status list.
uint256 constant STATUS_CLASS_SHIFT = 10;
uint256 constant STATUS_CLASS_MASK = 0xF;

// Bit 14 of stepsBitmap: when set, Engine calls onReapply() on a same-class re-apply
// (escalating statuses, e.g. Burn). Clear = a same-class re-apply is a zero-call no-op.
uint16 constant HAS_REAPPLY_BIT = 0x4000;

// getStepsBitmap metadata: lifecycle steps remain in the low 16 bits; the high 16 bits opt an
// effect into fresh per-step hook context. The EVM selector is unchanged from the legacy uint16
// return, and legacy deployed effects decode as metadata with a zero context half.
uint256 constant EFFECT_CONTEXT_SHIFT = 16;

// OnComputeOrder (EffectStep 10) has no low lifecycle bit: bit 10 is the status class. An effect
// subscribes by requesting the step's context (bit 16 + 10); the order word is the hook's whole input.
uint32 constant ORDER_HOOK_REQUEST = 0x0400_0000;
// Where the Engine records an OnComputeOrder subscriber in a stored stepsBitmap (and so in the per-mon
// step lanes). HAS_REAPPLY_BIT is read only from getStepsBitmap at add time, so its stored position is free.
uint16 constant ORDER_HOOK_STORED_BIT = 0x4000;

uint256 constant MAX_BATTLE_DURATION = 1 hours;

bytes32 constant MOVE_MISS_EVENT_TYPE = sha256(abi.encode("MoveMiss"));
bytes32 constant MOVE_CRIT_EVENT_TYPE = sha256(abi.encode("MoveCrit"));
bytes32 constant MOVE_TYPE_IMMUNITY_EVENT_TYPE = sha256(abi.encode("MoveTypeImmunity"));
bytes32 constant NONE_EVENT_TYPE = bytes32(0);

// Game configuration — shared between deploy scripts and transpiled frontend.
// These are passed as constructor args to Engine and DefaultValidator at deploy time.
// Prefixed with GAME_ to avoid shadowing Engine's immutable fields of the same name.
uint256 constant GAME_MONS_PER_TEAM = 4;
uint256 constant GAME_MOVES_PER_MON = 4;

// Gacha point economy — mirrored in the transpiled frontend so copy/breakdowns
// can key off these values.
uint256 constant GACHA_ROLL_COST = 16;
uint256 constant GACHA_POINTS_PER_WIN = 2;
uint256 constant GACHA_POINTS_PER_LOSS = 1;
// One-shot bonus on a player's first ever battle. Matches ROLL_COST so a brand new
// player can always afford one paid roll after their first game (guaranteeing a 5th mon
// on top of the 4 from the starter + initial rolls).
uint256 constant GACHA_FIRST_GAME_EVER_BONUS = 16;

// Per-mon exp
uint256 constant EXP_PER_SURVIVING_MON = 2;
uint256 constant EXP_PER_KOD_MON = 1;

// Flat per-mon exp multiplier applied to every battle (game-type agnostic).
uint256 constant GAME_EXP_MULT = 2;

// First-game-of-the-day flat bonus that ratchets with a daily-login streak.
// Added to base reward *before* multipliers so it rides the game / quest mults.
// Streak resets to 1 once the gap since the last bonus exceeds STREAK_GRACE_WINDOW.
uint256 constant STREAK_FLAT_BONUS_MAX = 5;
uint256 constant STREAK_GRACE_WINDOW = 36 hours;

// Quest rewards — single multiplier applied to both gacha pts and exp.
uint256 constant QUEST_REWARD_MULT = 2;
uint256 constant MAX_PREDICATES_PER_QUEST = 6;

// --- 2v2 slots & targeting ---

// How a battle ended (reason byte of the Engine's BattleComplete).
uint8 constant END_KO = 0;
uint8 constant END_FORFEIT = 1;
uint8 constant END_TIMEOUT = 2;

// Battle modes (stored in BattleConfig; 0 keeps recycled-storage singles battles valid).
uint8 constant BATTLE_MODE_SINGLES = 0;
uint8 constant BATTLE_MODE_DOUBLES = 1;
uint8 constant BATTLE_MODE_MULTI = 2;

// Deployed-move word with packed static metadata: [address 0-159 | tag bit 160 |
// context capabilities 161+ | stamina 236-239 | priority 244-247]. The nibble value 0xF means "battle/state-dependent —
// staticcall the move live" (Rock Pull's punisher priority, HeatBeacon-boosted casts,
// Unbounded Strike's stamina). Inline move words never set bit 160 (their 160-227 range is
// unused), so the tag cleanly three-ways the discriminator: tagged = deployed+meta,
// untagged with high bits = inline, bare address = deployed without meta (legacy/tests).
uint256 constant MOVE_META_TAG = 1 << 160;
uint256 constant MOVE_CONTEXT_STATUS_LANES = 1 << 161;
uint256 constant MOVE_RESOLVER_TAG = 1 << 162;
uint256 constant MOVE_META_DYNAMIC = 0xF;

// The 16-bit move extraData splits [targetBits 4 | movePayload 12]. The nibble is a bitmask
// over absolute slots (side * 2 + slotIndex); the payload keeps all pre-2v2 uses (largest
// consumers: team indices 0-7, ModalBolt modes 0-2). Singles ignores the nibble.
uint16 constant EXTRA_DATA_PAYLOAD_MASK = 0x0FFF;
uint256 constant TARGET_BITS_SHIFT = 12;

// activesPacked: one 8-bit lane per absolute slot carrying that slot's active roster index.
uint256 constant EMPTY_ACTIVE_LANE = 0xFF;
// TargetLib's "no such slot" answer: empty targetBits, a benched mon, or a vacant opposing
// side. Consumers treat it as fizzle/skip — resolving it as a slot would alias side 2 (the
// global-effect targetIndex).
uint256 constant NO_SLOT = 4;
// Singles actives word: lanes 1 and 3 (each side's slot-1) are always empty.
uint256 constant SINGLES_EMPTY_LANES = 0xFF00FF00;
