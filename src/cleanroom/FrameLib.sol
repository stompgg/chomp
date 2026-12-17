// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {TeamDescLib} from "./TeamDescLib.sol";

/// @title FrameLib
/// @notice Fixed layout of the clean-room battle frame (docs/cleanroom-engine/ARCHITECTURE.md
///         section 2), plus pure word decoders shared by the kernel (memory frame) and the kits
///         (the same words, read from calldata). Every field sits inside one 64-bit limb.
/// @dev One frame serves singles and the 2-slot modes: eight mon lanes (lane = side * 4 + mon) and
///      four absolute slots (slot = side * 2 + slot index; singles uses slots 0 and 2).
///
///      Frame words (word offsets from the frame pointer):
///        0  CORE      volatile state: eight 24-bit mon lanes + turnId / elapsed / flags / counts
///        1  P0        p0 address 160 | generation 16 | mode 2 | start timestamp 40
///        2  P1        p1 address 160 | actives 16 (four 4-bit slot lanes) | end-hook rule bit @176
///                     | implied-debuff-off 8 @184
///                     | bucket word counts 18 @208
///        3  MOVES     one 64-bit limb per absolute slot (singles: slots 0 and 2)
///        4-5 EFFSTAT  effective (boosted) stats of each side's actives (slot index 0 low, 1 high)
///        6  RNG       the turn rng
///        7  TMP       kernel scratch, memory only (layout in the TMP table below)
///        8  DIRTY     dirty bit per frame word (0-68) | STATIC_S + STATIC_M loaded per lane @128
///                     | STATIC_S-only loaded per lane @136 | bucket loaded per bucket @144
///        9  REGION    storage slot of the battle region (PvP shell), 0 in the CPU shell
///        10-17 STATIC_S, 18-25 STATIC_M
///        26-52 EFFECT: nine per-target buckets of three words (12 instances, 4 per word): lanes 0-7,
///              then global (which also holds the side-marker targets). A bucket is one legacy
///              per-mon (or global) list; its word count lives in P1 so a PvP turn loads only the
///              buckets it touches.
///        53-68 BOOST (2 sources/word, 31 sources)
///      Kits receive [CALL word | the 69 frame words] as raw calldata (CALL_LEN bytes).
library FrameLib {
    // ---- word indices ----
    uint256 internal constant W_CORE = 0;
    uint256 internal constant W_P0 = 1;
    uint256 internal constant W_P1 = 2;
    uint256 internal constant W_MOVES = 3;
    uint256 internal constant W_EFFSTAT = 4;
    uint256 internal constant W_RNG = 6;
    uint256 internal constant W_TMP = 7;
    uint256 internal constant W_DIRTY = 8;
    uint256 internal constant W_REGION = 9;
    uint256 internal constant W_STATIC_S = 10;
    uint256 internal constant W_STATIC_M = 18;
    uint256 internal constant W_EFFECT = 26;
    uint256 internal constant W_BOOST = 53;
    uint256 internal constant FRAME_WORDS = 69;
    uint256 internal constant FRAME_BYTES = FRAME_WORDS * 32; // 2208
    uint256 internal constant BUCKETS = 9;
    uint256 internal constant BUCKET_SLOTS = 12; // three words
    uint256 internal constant GLOBAL_BUCKET = 8;
    /// @dev P1 bits holding each bucket's live word count (2 bits per bucket).
    uint256 internal constant BUCKET_WORDS_SHIFT = 208;
    uint256 internal constant MAX_BOOSTS = 31;

    // ---- memory around the frame (byte offsets from the frame pointer f) ----
    //   f - 32    CALL word: a kit's calldata starts here, [CALL | frame] is CALL_LEN bytes
    //   f + 0     the frame words (FRAME_BYTES)
    //   f + 2208  EXTRA word: a hook's extra calldata word (OnComputeOrder's order word); a call
    //             that sends it is CALL_LEN_EXTRA bytes
    //   f + 2240  step index: one word per bucket (IDX_OFFSET)
    //   f + 2528  kit address cache: one word per kit id (KIT_CACHE_OFFSET)
    //   f + 3552  match descriptor (PvP shell: the region's R_DESC word; DESC_OFFSET)
    //   f + 3584  roster address (PvP shell: the battle's roster version; ROSTER_OFFSET)
    //   f + 3616  the region's STATE and P1 words as loaded (PvP shell; LOADED_HDR_OFFSET), so the
    //             commit writes only what changed
    //   f + 3680  end of the frame allocation (FRAME_ALLOC)
    uint256 internal constant CALL_LEN = 32 + FRAME_BYTES;
    uint256 internal constant EXTRA_OFFSET = FRAME_BYTES;
    uint256 internal constant CALL_LEN_EXTRA = CALL_LEN + 32;
    uint256 internal constant IDX_OFFSET = EXTRA_OFFSET + 32;
    uint256 internal constant KIT_CACHE_OFFSET = IDX_OFFSET + BUCKETS * 32;
    uint256 internal constant KIT_CACHE_WORDS = 32;
    uint256 internal constant DESC_OFFSET = KIT_CACHE_OFFSET + KIT_CACHE_WORDS * 32;
    uint256 internal constant ROSTER_OFFSET = DESC_OFFSET + 32;
    uint256 internal constant LOADED_HDR_OFFSET = ROSTER_OFFSET + 32;
    uint256 internal constant FRAME_ALLOC = LOADED_HDR_OFFSET + 64;

    // ---- PvP storage region (slot offsets from the region's first slot) ----
    //   0 HDR (what a battle fixes at start, HDR_* below) | 2 STATE (every per-turn field, ST_* below)
    //   | 3 end hook | 4 match descriptor (TeamDescLib) | 40-66 EFFECT (bucket b at 40 + 3b)
    //   | 80-95 BOOST | 96-111 staged-turn ring (1, 5-39, 67-79 and 112+ unused). A turn reads three
    //   header slots (HDR, STATE, descriptor). The STATIC words are not stored: the PvP shell decodes
    //   them from the descriptor and the battle's roster table on demand.
    uint256 internal constant R_HDR = 0;
    uint256 internal constant R_STATE = 2;
    uint256 internal constant R_HOOK = 3;
    uint256 internal constant R_DESC = 4;
    uint256 internal constant R_EFFECT = 40;
    uint256 internal constant R_BOOST = 80;
    uint256 internal constant R_RING = 96;

    // ---- PvP storage HDR word: the battle's fixed fields and P1's rarely changing bits ----
    //   0-159    pair hash: the low 160 bits of keccak256(abi.encode(p0, p1)). Turns check the
    //            committer (msg.sender) and the recovered revealer against it in turn order, so the
    //            two addresses need no slot of their own.
    //   160-233  generation 16 | mode 2 | start timestamp 40 | roster version 16 (frame P0 bits)
    //   234      end hook rule bit (frame P1 bit 176)
    //   235-242  implied-debuff-off bits (frame P1 184-191)
    //   243-248  turns staged in the ring and not yet run (frame P1 250-255, the shell's field)
    //   249-255  spare
    uint256 internal constant HDR_P0_MASK = (uint256(1) << 234) - 1;
    uint256 internal constant HDR_PAIR_MASK = (uint256(1) << 160) - 1;
    uint256 internal constant HDR_HOOK_SHIFT = 234;
    uint256 internal constant HDR_DEBUFF_SHIFT = 235;
    uint256 internal constant HDR_BUFFERED_SHIFT = 243;
    /// @dev Frame P1 bits 250-255: the shell's staged-turn count (HDR_BUFFERED_SHIFT in storage).
    uint256 internal constant P1_BUFFERED_SHIFT = 250;

    // ---- PvP storage STATE word: what a turn changes, in one slot ----
    //   The frame's CORE and the per-turn half of its P1 (actives, bucket word counts) are unpacked
    //   from it on load and packed back on commit, so a turn writes one header slot, switch turns
    //   included. The mon lanes, turnId and boost count keep their CORE bits (ST_KEEP), so the
    //   transform moves only the small fields, which fill the top 16 bits of each limb:
    //     48-63    turnId (as CORE)
    //     112-127  bucket word counts, buckets 0-7 (P1 208-223); CORE's elapsed field is not stored
    //              (the turn's block timestamp carries it)
    //     176-180  flag (2 and below as is; 0x80 | mask as 0x10 | mask)
    //     181-182  winner + 1
    //     183-190  spare
    //     191      global bucket word count, bit 0 (P1 224)
    //     240-244  boost source count (as CORE)
    //     245-254  actives: per side slot 0 * 5 + slot 1 (5 bits each; EMPTY_SLOT as 4)
    //     255      global bucket word count, bit 1 (P1 225)
    uint256 internal constant ST_KEEP = 0x001FFFFFFFFFFFFF0000FFFFFFFFFFFF0000FFFFFFFFFFFFFFFFFFFFFFFFFFFF;
    uint256 internal constant ST_WINNER_SHIFT = 181;
    uint256 internal constant BUCKET_WORDS_MASK = (uint256(1) << 18) - 1;
    /// @dev The frame P1 bits a STATE word carries (actives and bucket word counts).
    uint256 internal constant P1_VOLATILE_MASK =
        (uint256(0xFFFF) << ACTIVES_SHIFT) | (BUCKET_WORDS_MASK << BUCKET_WORDS_SHIFT);

    // ---- TMP word: kernel scratch, memory only (a PvP turn never stores it) ----
    //   bit  0        a KO happened since the last KO check              TMP_KO_BIT
    //   bits 1-3      free
    //   bits 4-7      2-slot: slots whose active's speed changed         TMP_SPEED_DIRTY_SHIFT
    //   bit  8        2-slot: the effect-pass scan is stale              TMP_SCAN_DIRTY_BIT
    //   bit  9        a removal left a tombstone in a long bucket        TMP_TOMB_BIT
    //   bits 10-15    free
    //   bits 16-111   per-lane step unions, 8 x 12                       TMP_UNION_SHIFT
    //   bits 112-123  global-bucket step union                           TMP_GLOBAL_UNION_SHIFT
    //   bits 124-127  free
    //   bits 128-163  bucket live lengths, 9 x 4                         TMP_LEN_SHIFT
    //   bits 164-171  effect passes (and OnRemove dispatches) running    TMP_DEPTH_SHIFT
    //   bits 172-179  lanes holding at least one boost source            TMP_SRC_LANES_SHIFT
    //   bit  180      bits 172-179 are current                           TMP_SRC_LANES_VALID
    //   bits 181-191  free
    //   bits 192-223  in-flight PreDamage value (int32)                  TMP_INFLIGHT_SHIFT
    //   bits 224-255  free
    uint256 internal constant TMP_KO_BIT = 1;
    /// @dev Legacy _speedDirtySlots: the scheduler re-reads these slots' speeds at its next pick.
    uint256 internal constant TMP_SPEED_DIRTY_SHIFT = 4;
    /// @dev Legacy _effectScanDirty: a switch, KO or active speed change since the last slot
    ///      effect-pass scan.
    uint256 internal constant TMP_SCAN_DIRTY_BIT = 1 << 8;
    /// @dev Set by a removal from a bucket past COMPACT_AT slots; cleared by end-of-turn compaction.
    uint256 internal constant TMP_TOMB_BIT = 1 << 9;
    uint256 internal constant TMP_UNION_SHIFT = 16;
    uint256 internal constant TMP_GLOBAL_UNION_SHIFT = 112;
    /// @dev The stored word counts are in P1; these are the live slot counts (one past the last live).
    uint256 internal constant TMP_LEN_SHIFT = 128;
    /// @dev Passes hold bucket indices, so a full bucket is compacted only at depth 0.
    uint256 internal constant TMP_DEPTH_SHIFT = 164;
    /// @dev Adds keep the lane set current; removals clear TMP_SRC_LANES_VALID and the next fold
    ///      rebuilds it.
    uint256 internal constant TMP_SRC_LANES_SHIFT = 172;
    uint256 internal constant TMP_SRC_LANES_VALID = uint256(1) << 180;
    uint256 internal constant TMP_INFLIGHT_SHIFT = 192;

    // ---- CORE ----
    // Mon lane (24 bits): hpDelta 15 (signed: damage negative, overheal positive) | stamina 4
    //                     | status 3 | ko 1 | skip 1.
    uint256 internal constant LANE_MASK = 0xFFFFFF;
    uint256 internal constant HP_MASK = 0x7FFF;
    int256 internal constant HP_MIN = -16384;
    int256 internal constant HP_MAX = 16383;
    uint256 internal constant STAMINA_SHIFT = 15;
    uint256 internal constant STATUS_SHIFT = 19;
    uint256 internal constant STATUS_MASK = 0x7;
    uint256 internal constant KO_BIT = 1 << 22;
    uint256 internal constant SKIP_BIT = 1 << 23;
    uint256 internal constant TURN_SHIFT = 48; // limb 0
    uint256 internal constant ELAPSED_SHIFT = 112; // limb 1
    uint256 internal constant FLAG_SHIFT = 176; // limb 2: switch flag 8
    uint256 internal constant WINNER_SHIFT = 184; // limb 2: winner+1 (0 = none)
    uint256 internal constant BCOUNT_SHIFT = 240; // limb 3: boost sources 5 (250-255: the PvP shell's staged turns)

    // ---- P0 / P1 ----
    uint256 internal constant GEN_SHIFT = 160;
    /// @dev P0 bits 176-177: battle mode (0 singles, 1 doubles). Doubles uses all four slot lanes.
    uint256 internal constant MODE_SHIFT = 176;
    uint256 internal constant START_SHIFT = 178;
    /// @dev P0 bits 218-233: the roster version the battle was started under (PvP shell).
    uint256 internal constant ROSTER_SHIFT = 218;
    /// @dev An empty active slot lane (a doubles slot before its turn-0 send-in).
    uint256 internal constant EMPTY_SLOT = 0xF;
    uint256 internal constant NO_SLOT = 0xFF;
    uint256 internal constant ACTIVES_SHIFT = 160;
    /// @dev P1 actives at battle start, every mode: each side's slot 0 holds mon 0, slot 1 is empty
    ///      (in singles for good, so a slot-1 lane never aliases mon 0).
    uint256 internal constant START_ACTIVES = uint256(0xF0F0) << ACTIVES_SHIFT;
    /// @dev P1 bit per lane: the lane's Burn / Frostbite stat debuff (implied by the status nibble) has
    ///      been dropped by clearAllStatBoosts, as legacy dropped the status's boost source. A fresh
    ///      status application clears it.
    uint256 internal constant DEBUFF_OFF_SHIFT = 184;

    // ---- STATIC_S ----
    uint256 internal constant S_SPEED_SHIFT = 64;
    uint256 internal constant S_BASE_STAMINA_SHIFT = 76;
    uint256 internal constant S_TYPE1_SHIFT = 80;
    uint256 internal constant S_TYPE2_SHIFT = 84;
    uint256 internal constant S_MON_ID_SHIFT = 88;
    uint256 internal constant S_ABILITY_SHIFT = 128;

    // ---- move / ability record (64 bits) ----
    uint256 internal constant REC_MASK = 0xFFFFFFFFFFFFFFFF;
    uint256 internal constant KIND_INLANE = 0;
    uint256 internal constant KIND_MECHANIC = 1;
    uint256 internal constant KIND_EMPTY = 2;
    // Ability records: kind 0 = self-registering mon-local effect (steps in params, no call),
    // kind 1 = kit call at AbilityOnSwitchIn, kind 2 = none.
    uint256 internal constant DYNAMIC_PRIORITY = 7;
    uint256 internal constant DYNAMIC_STAMINA = 7;
    /// @dev MOVES limb bit set once that slot has acted (or is acting) this turn.
    uint256 internal constant ACTED_BIT = 44;
    /// @dev Kind-1 move or ability capability: the kit reads arbitrary party members' STATIC_S words
    ///      (max HP, stats, types, base stamina), so the PvP shell loads all eight before the HOOK_MOVE /
    ///      HOOK_ABILITY call. Params bit 11.
    uint256 internal constant CAP_ALL_STATICS = 1 << 11;

    // ---- effect instance (64 bits): id 16 | steps 12 @16 | target 5 @28 | data 30 @34 ----
    /// @dev Tombstone marker: the spare top step bit, set when an instance is removed (its id is
    ///      cleared too), so a stored EFFECT word never returns to zero.
    uint256 internal constant TOMB_BIT = 1 << 27;
    /// @dev The (id, target) key an instance is looked up by.
    uint256 internal constant INST_KEY_MASK = 0xFFFF | (0x1F << 28);
    uint256 internal constant TARGET_GLOBAL = 16;
    uint256 internal constant TARGET_SIDE0 = 17; // side markers: 17 + side
    uint256 internal constant DATA_SHIFT = 34;
    uint256 internal constant DATA_MASK = (1 << 30) - 1;

    // ---- dirty / loaded ----
    uint256 internal constant LOADED_S_SHIFT = 128;
    /// @dev PvP shell: the lane's STATIC_S word alone is loaded (ensureStaticS), STATIC_M not yet.
    uint256 internal constant LOADED_S_ONLY_SHIFT = 136;
    uint256 internal constant LOADED_E_SHIFT = 144;

    // =========================================================================================
    // Pure decoders (shared with kits)
    // =========================================================================================

    /// @custom:solar-inline always
    function laneShift(uint256 lane) internal pure returns (uint256) {
        unchecked {
            // Shifts 0, 24, 64, 88, 128, 152, 192, 216 as a byte table (lane < 8).
            uint256 r;
            assembly ("memory-safe") {
                r := byte(lane, 0x001840588098c0d8000000000000000000000000000000000000000000000000)
            }
            return r;
        }
    }

    /// @custom:solar-inline always
    function laneOf(uint256 core, uint256 lane) internal pure returns (uint256) {
        unchecked {
            return (core >> laneShift(lane)) & LANE_MASK;
        }
    }

    /// @notice Signed HP delta from base (legacy MonState.hpDelta), saturated to 15 bits.
    /// @custom:solar-inline always
    function hpDeltaOf(uint256 ln) internal pure returns (int256 d) {
        unchecked {
            d = int256(ln & HP_MASK);
            if (d > HP_MAX) {
                d -= 0x8000;
            }
        }
    }

    /// @custom:solar-inline always
    function withHpDelta(uint256 ln, int256 d) internal pure returns (uint256) {
        unchecked {
            if (d < HP_MIN) {
                d = HP_MIN;
            } else if (d > HP_MAX) {
                d = HP_MAX;
            }
            return (ln & ~HP_MASK) | (uint256(d) & HP_MASK);
        }
    }

    /// @custom:solar-inline always
    function staminaOf(uint256 ln) internal pure returns (uint256) {
        unchecked {
            return (ln >> STAMINA_SHIFT) & 0xF;
        }
    }

    /// @custom:solar-inline always
    function statusOf(uint256 ln) internal pure returns (uint256) {
        unchecked {
            return (ln >> STATUS_SHIFT) & STATUS_MASK;
        }
    }

    /// @custom:solar-inline always
    function isKo(uint256 ln) internal pure returns (bool) {
        unchecked {
            return ln & KO_BIT != 0;
        }
    }

    /// @custom:solar-inline always
    function turnIdOf(uint256 core) internal pure returns (uint256) {
        unchecked {
            return (core >> TURN_SHIFT) & 0xFFFF;
        }
    }

    /// @custom:solar-inline always
    function flagOf(uint256 core) internal pure returns (uint256) {
        unchecked {
            return (core >> FLAG_SHIFT) & 0xFF;
        }
    }

    /// @custom:solar-inline always
    function winnerOf(uint256 core) internal pure returns (uint256) {
        unchecked {
            return (core >> WINNER_SHIFT) & 0x3;
        }
    }

    /// @custom:solar-inline always
    function boostCountOf(uint256 core) internal pure returns (uint256) {
        unchecked {
            return (core >> BCOUNT_SHIFT) & 0x1F;
        }
    }

    /// @custom:solar-inline always
    function activeOf(uint256 p1Word, uint256 side) internal pure returns (uint256) {
        unchecked {
            return (p1Word >> (ACTIVES_SHIFT + (side << 3))) & 0xF;
        }
    }

    /// @custom:solar-inline always
    function maxHpOf(uint256 s) internal pure returns (uint256) {
        unchecked {
            return s & 0x3FFF;
        }
    }

    /// @dev k: 0 attack, 1 defense, 2 spAtk, 3 spDef, 4 speed (StatBoostLib lane order).
    /// @custom:solar-inline always
    function baseStatOf(uint256 s, uint256 k) internal pure returns (uint256) {
        unchecked {
            return k == 4 ? (s >> S_SPEED_SHIFT) & 0xFFF : (s >> (14 + 12 * k)) & 0xFFF;
        }
    }

    /// @custom:solar-inline always
    function baseStaminaOf(uint256 s) internal pure returns (uint256) {
        unchecked {
            return (s >> S_BASE_STAMINA_SHIFT) & 0xF;
        }
    }

    /// @custom:solar-inline always
    function type1Of(uint256 s) internal pure returns (uint256) {
        unchecked {
            return (s >> S_TYPE1_SHIFT) & 0xF;
        }
    }

    /// @custom:solar-inline always
    function type2Of(uint256 s) internal pure returns (uint256) {
        unchecked {
            return (s >> S_TYPE2_SHIFT) & 0xF;
        }
    }

    /// @custom:solar-inline always
    function abilityOf(uint256 s) internal pure returns (uint256) {
        unchecked {
            return (s >> S_ABILITY_SHIFT) & REC_MASK;
        }
    }

    /// @custom:solar-inline always
    function recordAt(uint256 m, uint256 moveIndex) internal pure returns (uint256) {
        unchecked {
            return (m >> (moveIndex << 6)) & REC_MASK;
        }
    }

    /// @custom:solar-inline always
    function recKind(uint256 r) internal pure returns (uint256) {
        unchecked {
            return r & 0x3;
        }
    }

    /// @custom:solar-inline always
    function recId(uint256 r) internal pure returns (uint256) {
        unchecked {
            return (r >> 2) & 0xFFFF;
        }
    }

    /// @custom:solar-inline always
    function recPower(uint256 r) internal pure returns (uint256) {
        unchecked {
            return (r >> 18) & 0xFF;
        }
    }

    /// @custom:solar-inline always
    function recStamina(uint256 r) internal pure returns (uint256) {
        unchecked {
            return (r >> 26) & 0x7;
        }
    }

    /// @custom:solar-inline always
    function recType(uint256 r) internal pure returns (uint256) {
        unchecked {
            return (r >> 29) & 0xF;
        }
    }

    /// @custom:solar-inline always
    function recClass(uint256 r) internal pure returns (uint256) {
        unchecked {
            return (r >> 33) & 0x3;
        }
    }

    /// @custom:solar-inline always
    function recPriority(uint256 r) internal pure returns (uint256) {
        unchecked {
            return (r >> 35) & 0x7;
        }
    }

    /// @custom:solar-inline always
    function recAccuracy(uint256 r) internal pure returns (uint256) {
        unchecked {
            return (r >> 38) & 0x7F;
        }
    }

    /// @custom:solar-inline always
    function recEffectChance(uint256 r) internal pure returns (uint256) {
        unchecked {
            return (r >> 45) & 0x7F;
        }
    }

    /// @custom:solar-inline always
    function recParams(uint256 r) internal pure returns (uint256) {
        unchecked {
            return (r >> 52) & 0xFFF;
        }
    }

    /// @custom:solar-inline always
    function packRecord(
        uint256 kind,
        uint256 id,
        uint256 power,
        uint256 stamina,
        uint256 moveType,
        uint256 moveClass,
        uint256 priority,
        uint256 accuracy,
        uint256 effectChance,
        uint256 params
    ) internal pure returns (uint256) {
        unchecked {
            return kind | (id << 2) | (power << 18) | (stamina << 26) | (moveType << 29) | (moveClass << 33)
                | (priority << 35) | (accuracy << 38) | (effectChance << 45) | (params << 52);
        }
    }

    /// @custom:solar-inline always
    function instId(uint256 inst) internal pure returns (uint256) {
        unchecked {
            return inst & 0xFFFF;
        }
    }

    /// @custom:solar-inline always
    function instSteps(uint256 inst) internal pure returns (uint256) {
        unchecked {
            return (inst >> 16) & 0xFFF;
        }
    }

    /// @custom:solar-inline always
    function instTarget(uint256 inst) internal pure returns (uint256) {
        unchecked {
            return (inst >> 28) & 0x1F;
        }
    }

    /// @custom:solar-inline always
    function instData(uint256 inst) internal pure returns (uint256) {
        unchecked {
            return (inst >> DATA_SHIFT) & DATA_MASK;
        }
    }

    /// @custom:solar-inline always
    function packInstance(uint256 id, uint256 steps, uint256 target, uint256 data) internal pure returns (uint256) {
        unchecked {
            return id | (steps << 16) | (target << 28) | ((data & DATA_MASK) << DATA_SHIFT);
        }
    }

    /// @dev EFFSTAT: one 24-bit lane per stat k (attack, defense, spAtk, spDef, speed), 120 bits per
    ///      slot (a side word holds slot index 0 in its low 128 bits, slot index 1 in the high 128).
    uint256 internal constant EFFSTAT_BITS = 24;
    uint256 internal constant EFFSTAT_MAX = 0xFFFFFF;

    /// @custom:solar-inline always
    function effStatOf(uint256 effStatWord, uint256 k) internal pure returns (uint256) {
        unchecked {
            return (effStatWord >> (k * EFFSTAT_BITS)) & EFFSTAT_MAX;
        }
    }

    // =========================================================================================
    // Memory frame accessors
    // =========================================================================================

    /// @custom:solar-inline always
    function word(uint256 f, uint256 i) internal pure returns (uint256 v) {
        unchecked {
            assembly ("memory-safe") {
                v := mload(add(f, shl(5, i)))
            }
        }
    }

    /// @dev Raw write, no dirty tracking (scratch words and the CPU shell's build).
    /// @custom:solar-inline always
    function setWordRaw(uint256 f, uint256 i, uint256 v) internal pure {
        unchecked {
            assembly ("memory-safe") {
                mstore(add(f, shl(5, i)), v)
            }
        }
    }

    /// @dev Write a storage-backed word and mark it dirty for the PvP commit.
    /// @custom:solar-inline always
    function setWord(uint256 f, uint256 i, uint256 v) internal pure {
        unchecked {
            assembly ("memory-safe") {
                mstore(add(f, shl(5, i)), v)
                let d := add(f, DIRTY_BYTE_OFFSET)
                mstore(d, or(mload(d), shl(i, 1)))
            }
        }
    }

    uint256 internal constant DIRTY_BYTE_OFFSET = W_DIRTY * 32;

    /// @custom:solar-inline always
    function core(uint256 f) internal pure returns (uint256 v) {
        unchecked {
            assembly ("memory-safe") {
                v := mload(f)
            }
        }
    }

    /// @custom:solar-inline always
    function setCore(uint256 f, uint256 v) internal pure {
        unchecked {
            assembly ("memory-safe") {
                mstore(f, v)
                let d := add(f, DIRTY_BYTE_OFFSET)
                mstore(d, or(mload(d), 1))
            }
        }
    }

    /// @custom:solar-inline always
    function lane(uint256 f, uint256 l) internal pure returns (uint256) {
        unchecked {
            return laneOf(core(f), l);
        }
    }

    /// @custom:solar-inline always
    function setLane(uint256 f, uint256 l, uint256 ln) internal pure {
        unchecked {
            uint256 sh = laneShift(l);
            setCore(f, (core(f) & ~(LANE_MASK << sh)) | (ln << sh));
        }
    }

    /// @custom:solar-inline always
    function turnId(uint256 f) internal pure returns (uint256) {
        unchecked {
            return turnIdOf(core(f));
        }
    }

    /// @custom:solar-inline always
    function storedFlag(uint256 f) internal pure returns (uint256) {
        unchecked {
            return flagOf(core(f));
        }
    }

    /// @custom:solar-inline always
    function setStoredFlag(uint256 f, uint256 flag) internal pure {
        unchecked {
            setCore(f, (core(f) & ~(uint256(0xFF) << FLAG_SHIFT)) | (flag << FLAG_SHIFT));
        }
    }

    /// @custom:solar-inline always
    function winner(uint256 f) internal pure returns (uint256) {
        unchecked {
            return winnerOf(core(f));
        }
    }

    /// @custom:solar-inline always
    function setWinner(uint256 f, uint256 winnerPlusOne) internal pure {
        unchecked {
            setCore(f, (core(f) & ~(uint256(0x3) << WINNER_SHIFT)) | (winnerPlusOne << WINNER_SHIFT));
        }
    }

    /// @custom:solar-inline always
    function boostCount(uint256 f) internal pure returns (uint256) {
        unchecked {
            return boostCountOf(core(f));
        }
    }

    /// @custom:solar-inline always
    function setBoostCount(uint256 f, uint256 n) internal pure {
        unchecked {
            setCore(f, (core(f) & ~(uint256(0x1F) << BCOUNT_SHIFT)) | (n << BCOUNT_SHIFT));
        }
    }

    /// @custom:solar-inline always
    function active(uint256 f, uint256 side) internal pure returns (uint256) {
        unchecked {
            return activeOf(word(f, W_P1), side);
        }
    }

    /// @custom:solar-inline always
    function twoSlot(uint256 f) internal pure returns (bool) {
        unchecked {
            return (word(f, W_P0) >> MODE_SHIFT) & 3 != 0;
        }
    }

    /// @notice The active mon of an absolute slot (side * 2 + slot index), EMPTY_SLOT when vacant.
    /// @custom:solar-inline always
    function activeAt(uint256 f, uint256 slot) internal pure returns (uint256) {
        unchecked {
            return (word(f, W_P1) >> (ACTIVES_SHIFT + (slot << 2))) & 0xF;
        }
    }

    /// @custom:solar-inline always
    function setActiveAt(uint256 f, uint256 slot, uint256 mon) internal pure {
        unchecked {
            uint256 sh = ACTIVES_SHIFT + (slot << 2);
            setWord(f, W_P1, (word(f, W_P1) & ~(uint256(0xF) << sh)) | (mon << sh));
        }
    }

    /// @notice The absolute slot lane `l` (side * 4 + mon) is active in, or NO_SLOT. An empty slot lane
    ///         (EMPTY_SLOT, also singles' slot 1 for good) never matches a mon.
    function slotOfLane(uint256 f, uint256 l) internal pure returns (uint256) {
        unchecked {
            uint256 side = l >> 2;
            uint256 mon = l & 3;
            uint256 p1 = word(f, W_P1) >> (ACTIVES_SHIFT + (side << 3));
            if (p1 & 0xF == mon) {
                return side << 1;
            }
            if ((p1 >> 4) & 0xF == mon) {
                return (side << 1) | 1;
            }
            return NO_SLOT;
        }
    }

    /// @custom:solar-inline always
    function rng(uint256 f) internal pure returns (uint256) {
        unchecked {
            return word(f, W_RNG);
        }
    }

    /// @custom:solar-inline always
    function koOccurred(uint256 f) internal pure returns (bool) {
        unchecked {
            return word(f, W_TMP) & TMP_KO_BIT != 0;
        }
    }

    /// @custom:solar-inline always
    function setKoOccurred(uint256 f, bool v) internal pure {
        unchecked {
            setWordRaw(f, W_TMP, (word(f, W_TMP) & ~TMP_KO_BIT) | (v ? TMP_KO_BIT : 0));
        }
    }

    /// @dev MOVES limb of an absolute slot: index 8 | extraData 16.
    /// @custom:solar-inline always
    function moveLimb(uint256 f, uint256 slot) internal pure returns (uint256) {
        unchecked {
            return (word(f, W_MOVES) >> (slot << 6)) & 0xFFFFFF;
        }
    }

    /// @notice Storage slot `region + off` of a PvP region (`off` an R_* offset, plus an index).
    /// @custom:solar-inline always
    function rload(uint256 region, uint256 off) internal view returns (uint256 v) {
        assembly ("memory-safe") {
            v := sload(add(region, off))
        }
    }

    /// @custom:solar-inline always
    function rstore(uint256 region, uint256 off, uint256 v) internal {
        assembly ("memory-safe") {
            sstore(add(region, off), v)
        }
    }

    /// @dev STATIC words are read without a loaded check: the CPU shell loads every lane. The PvP shell
    ///      loads both of a lane's words (ensureStatic) when it becomes active, and its STATIC_S word
    ///      alone (ensureStaticS) when its bucket loads, a lane-target attack or a bench fold reaches it,
    ///      or a CAP_ALL_STATICS kit is called.
    /// @custom:solar-inline always
    function staticS(uint256 f, uint256 l) internal pure returns (uint256) {
        return word(f, W_STATIC_S + l);
    }

    /// @custom:solar-inline always
    function staticM(uint256 f, uint256 l) internal pure returns (uint256) {
        return word(f, W_STATIC_M + l);
    }

    /// @dev Lazy STATIC load for the PvP shell (the CPU shell marks every lane loaded): both words, or
    ///      only STATIC_M when ensureStaticS already loaded STATIC_S. Decoded from the lane's descriptor
    ///      in the frame's match descriptor word (DESC_OFFSET) and the battle's roster (ROSTER_OFFSET).
    function ensureStatic(uint256 f, uint256 l) internal view {
        uint256 d = word(f, W_DIRTY);
        if ((d >> (LOADED_S_SHIFT + l)) & 1 != 0) {
            return;
        }
        uint256 mon = TeamDescLib.monAt(_desc(f), l);
        address roster = _roster(f);
        if ((d >> (LOADED_S_ONLY_SHIFT + l)) & 1 == 0) {
            setWordRaw(f, W_STATIC_S + l, TeamDescLib.decodeS(roster, mon));
        }
        setWordRaw(f, W_STATIC_M + l, TeamDescLib.decodeM(roster, mon));
        setWordRaw(f, W_DIRTY, d | (uint256(1) << (LOADED_S_SHIFT + l)));
    }

    /// @dev Lazy load of a lane's STATIC_S word only (max HP, base stats and stamina, types): what a
    ///      bench mon needs to take damage or be an OnUpdateMonState subject. Its moves (STATIC_M) load
    ///      with ensureStatic when it switches in.
    function ensureStaticS(uint256 f, uint256 l) internal view {
        uint256 d = word(f, W_DIRTY);
        if ((d >> (LOADED_S_SHIFT + l)) & 0x101 != 0) {
            return;
        }
        setWordRaw(f, W_STATIC_S + l, TeamDescLib.decodeS(_roster(f), TeamDescLib.monAt(_desc(f), l)));
        setWordRaw(f, W_DIRTY, d | (uint256(1) << (LOADED_S_ONLY_SHIFT + l)));
    }

    /// @custom:solar-inline always
    function _desc(uint256 f) private pure returns (uint256 v) {
        assembly ("memory-safe") {
            v := mload(add(f, DESC_OFFSET))
        }
    }

    /// @custom:solar-inline always
    function setDesc(uint256 f, uint256 v) internal pure {
        assembly ("memory-safe") {
            mstore(add(f, DESC_OFFSET), v)
        }
    }

    /// @custom:solar-inline always
    function _roster(uint256 f) private pure returns (address a) {
        assembly ("memory-safe") {
            a := mload(add(f, ROSTER_OFFSET))
        }
    }

    /// @custom:solar-inline always
    function setRoster(uint256 f, address a) internal pure {
        assembly ("memory-safe") {
            mstore(add(f, ROSTER_OFFSET), a)
        }
    }

    /// @notice Effect bucket of a target: lanes 0-7 map to themselves; global (16) and the side
    ///         markers (17, 18) share bucket 8.
    /// @custom:solar-inline always
    function bucketOf(uint256 target) internal pure returns (uint256) {
        unchecked {
            return target < 8 ? target : GLOBAL_BUCKET;
        }
    }

    /// @custom:solar-inline always
    function bucketWordsOf(uint256 p1Word, uint256 b) internal pure returns (uint256) {
        unchecked {
            return (p1Word >> (BUCKET_WORDS_SHIFT + (b << 1))) & 3;
        }
    }

    /// @custom:solar-inline always
    function effectAt(uint256 f, uint256 i) internal pure returns (uint256) {
        unchecked {
            return (word(f, W_EFFECT + (i >> 2)) >> ((i & 3) << 6)) & REC_MASK;
        }
    }

    /// @custom:solar-inline always
    function setEffectAt(uint256 f, uint256 i, uint256 inst) internal pure {
        unchecked {
            uint256 w = W_EFFECT + (i >> 2);
            uint256 sh = (i & 3) << 6;
            setWord(f, w, (word(f, w) & ~(REC_MASK << sh)) | (inst << sh));
        }
    }

    /// @dev Boost source j as its two limbs packed in the low 128 bits.
    /// @custom:solar-inline always
    function boostAt(uint256 f, uint256 j) internal pure returns (uint256) {
        unchecked {
            return (word(f, W_BOOST + (j >> 1)) >> ((j & 1) << 7)) & type(uint128).max;
        }
    }

    /// @custom:solar-inline always
    function setBoostAt(uint256 f, uint256 j, uint256 src) internal pure {
        unchecked {
            uint256 w = W_BOOST + (j >> 1);
            uint256 sh = (j & 1) << 7;
            setWord(f, w, (word(f, w) & ~(uint256(type(uint128).max) << sh)) | (src << sh));
        }
    }

    // =========================================================================================
    // Shell helpers: battle start and settlement words
    // =========================================================================================

    /// @dev CORE switch flag: both sides choose a move this turn (0 / 1: only that side switches).
    ///      Forced-switch turns take no rng.
    uint256 internal constant FLAG_BOTH_ACT = 2;

    /// @notice CORE at battle start from the match's STATIC words [p0 S x4 | p0 M x4 | p1 S x4 | p1 M x4]:
    ///         every lane at its base stamina, both sides to act.
    function initialCore(uint256[16] memory w) internal pure returns (uint256 c) {
        unchecked {
            // Lane shifts 0, 24, 64, 88 (side 0) and 128, 152, 192, 216 (side 1), as laneShift.
            c = (FLAG_BOTH_ACT << FLAG_SHIFT) | (baseStaminaOf(w[0]) << STAMINA_SHIFT)
                | (baseStaminaOf(w[1]) << (24 + STAMINA_SHIFT)) | (baseStaminaOf(w[2]) << (64 + STAMINA_SHIFT))
                | (baseStaminaOf(w[3]) << (88 + STAMINA_SHIFT)) | (baseStaminaOf(w[8]) << (128 + STAMINA_SHIFT))
                | (baseStaminaOf(w[9]) << (152 + STAMINA_SHIFT)) | (baseStaminaOf(w[10]) << (192 + STAMINA_SHIFT))
                | (baseStaminaOf(w[11]) << (216 + STAMINA_SHIFT));
        }
    }

    /// @notice One bit per KO'd lane (lane = side * 4 + mon).
    function koMask(uint256 c) internal pure returns (uint256 ko) {
        unchecked {
            for (uint256 l; l < 8; ++l) {
                if (isKo(laneOf(c, l))) {
                    ko |= uint256(1) << l;
                }
            }
        }
    }

    // =========================================================================================
    // PvP storage STATE word (ST_*)
    // =========================================================================================

    /// @custom:solar-inline always
    function stTurnId(uint256 st) internal pure returns (uint256) {
        unchecked {
            return (st >> TURN_SHIFT) & 0xFFFF;
        }
    }

    /// @custom:solar-inline always
    function stWinner(uint256 st) internal pure returns (uint256) {
        unchecked {
            return (st >> ST_WINNER_SHIFT) & 3;
        }
    }

    /// @custom:solar-inline always
    function stWithWinner(uint256 st, uint256 winnerPlusOne) internal pure returns (uint256) {
        unchecked {
            return (st & ~(uint256(3) << ST_WINNER_SHIFT)) | (winnerPlusOne << ST_WINNER_SHIFT);
        }
    }

    /// @notice Frame P0 and the stable P1 bits (rule bit, debuff bits, staged count) from a HDR word.
    /// @custom:solar-inline always
    function hdrFrameWords(uint256 h) internal pure returns (uint256 p0Word, uint256 p1Stable) {
        unchecked {
            p0Word = h & HDR_P0_MASK;
            p1Stable = (((h >> HDR_HOOK_SHIFT) & 1) << 176) | (((h >> HDR_DEBUFF_SHIFT) & 0xFF) << DEBUFF_OFF_SHIFT)
                | ((h >> HDR_BUFFERED_SHIFT) & 0x3F) << P1_BUFFERED_SHIFT;
        }
    }

    /// @notice The HDR word of frame P0 and P1 (inverse of hdrFrameWords).
    /// @custom:solar-inline always
    function hdrOf(uint256 p0Word, uint256 p1Word) internal pure returns (uint256) {
        unchecked {
            return (p0Word & HDR_P0_MASK) | (((p1Word >> 176) & 1) << HDR_HOOK_SHIFT)
                | (((p1Word >> DEBUFF_OFF_SHIFT) & 0xFF) << HDR_DEBUFF_SHIFT)
                | (((p1Word >> P1_BUFFERED_SHIFT) & 0x3F) << HDR_BUFFERED_SHIFT);
        }
    }

    /// @notice A battle's pair hash (HDR bits 0-159).
    function pairHash(address p0, address p1) internal pure returns (uint256 h) {
        assembly ("memory-safe") {
            mstore(0x00, p0)
            mstore(0x20, p1)
            h := and(keccak256(0x00, 0x40), HDR_PAIR_MASK)
        }
    }

    /// @notice Frame CORE and the per-turn P1 bits (P1_VOLATILE_MASK) from a STATE word.
    function unpackState(uint256 st) internal pure returns (uint256 c, uint256 p1Vol) {
        assembly ("memory-safe") {
            let fl := and(shr(176, st), 0x1f)
            c := or(
                and(st, ST_KEEP),
                or(shl(176, add(fl, mul(gt(fl, 0xf), 0x70))), shl(184, and(shr(ST_WINNER_SHIFT, st), 3)))
            )
            let a0 := and(shr(245, st), 0x1f)
            let a1 := and(shr(250, st), 0x1f)
            // A base-5 digit back to a slot lane: 4 (empty) -> 0xF.
            let s0 := div(a0, 5)
            let s1 := mod(a0, 5)
            let s2 := div(a1, 5)
            let s3 := mod(a1, 5)
            s0 := or(s0, mul(eq(s0, 4), 0xb))
            s1 := or(s1, mul(eq(s1, 4), 0xb))
            s2 := or(s2, mul(eq(s2, 4), 0xb))
            s3 := or(s3, mul(eq(s3, 4), 0xb))
            p1Vol := or(
                shl(160, or(or(s0, shl(4, s1)), or(shl(8, s2), shl(12, s3)))),
                shl(208, or(and(shr(112, st), 0xffff), or(shl(16, and(shr(191, st), 1)), shl(17, shr(255, st)))))
            )
        }
    }

    /// @notice The STATE word of a frame CORE and P1 (inverse of unpackState).
    function packState(uint256 c, uint256 p1Word) internal pure returns (uint256 st) {
        assembly ("memory-safe") {
            let fl := and(shr(176, c), 0xff)
            let b := shr(208, p1Word)
            let a := shr(160, p1Word)
            // A slot lane (0-3 or 0xF) as a base-5 digit: 0xF -> 4.
            let s0 := and(a, 0xf)
            let s1 := and(shr(4, a), 0xf)
            let s2 := and(shr(8, a), 0xf)
            let s3 := and(shr(12, a), 0xf)
            s0 := xor(s0, mul(eq(s0, 0xf), 0xb))
            s1 := xor(s1, mul(eq(s1, 0xf), 0xb))
            s2 := xor(s2, mul(eq(s2, 0xf), 0xb))
            s3 := xor(s3, mul(eq(s3, 0xf), 0xb))
            st := or(
                or(and(c, ST_KEEP), or(shl(176, sub(fl, mul(gt(fl, 0x7f), 0x70))), shl(ST_WINNER_SHIFT, and(shr(184, c), 3)))),
                or(
                    or(shl(112, and(b, 0xffff)), or(shl(191, and(shr(16, b), 1)), shl(255, and(shr(17, b), 1)))),
                    or(shl(245, add(mul(s0, 5), s1)), shl(250, add(mul(s2, 5), s3)))
                )
            )
        }
    }

    /// @notice A STATIC_S word: hp 14 | atk 12 @14 | def 12 @26 | spAtk 12 @38 | spDef 12 @50
    ///         | speed 12 @64 | base stamina 4 @76 | type1 4 @80 | type2 4 @84 | mon id 8 @88
    ///         | ability record 64 @128. Fields are not masked: callers pass in-range values.
    function packStaticS(
        uint256 hp,
        uint256 attack,
        uint256 defense,
        uint256 spAtk,
        uint256 spDef,
        uint256 speed,
        uint256 stamina,
        uint256 type1,
        uint256 type2,
        uint256 monId,
        uint256 ability
    ) internal pure returns (uint256) {
        unchecked {
            return hp | (attack << 14) | (defense << 26) | (spAtk << 38) | (spDef << 50) | (speed << S_SPEED_SHIFT)
                | (stamina << S_BASE_STAMINA_SHIFT) | (type1 << S_TYPE1_SHIFT) | (type2 << S_TYPE2_SHIFT)
                | (monId << S_MON_ID_SHIFT) | (ability << S_ABILITY_SHIFT);
        }
    }
}
