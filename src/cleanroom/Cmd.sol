// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

/// @title Cmd
/// @notice The clean-room command set (ARCHITECTURE.md 3.3), the resolver CALL word and the return
///         header (3.2). Kits build commands with these helpers; the kernel decodes them.
library Cmd {
    // ---- hook ids (CALL word) ----
    uint256 internal constant HOOK_MOVE = 0;
    uint256 internal constant HOOK_ABILITY = 1;
    uint256 internal constant HOOK_MOVE_ORDER = 2;
    uint256 internal constant HOOK_STEP_BASE = 3; // effect step s -> hook 3 + s
    uint256 internal constant HOOK_MOVE_STAMINA = 14; // dynamic stamina cost (record stamina 7)

    // ---- effect steps (bit positions in the 12-bit steps field; legacy EffectStep order) ----
    uint256 internal constant STEP_ON_APPLY = 0;
    uint256 internal constant STEP_ROUND_START = 1;
    uint256 internal constant STEP_ROUND_END = 2;
    uint256 internal constant STEP_ON_REMOVE = 3;
    uint256 internal constant STEP_SWITCH_IN = 4;
    uint256 internal constant STEP_SWITCH_OUT = 5;
    uint256 internal constant STEP_AFTER_DAMAGE = 6;
    uint256 internal constant STEP_AFTER_MOVE = 7;
    uint256 internal constant STEP_UPDATE_STATE = 8;
    uint256 internal constant STEP_PRE_DAMAGE = 9;
    uint256 internal constant STEP_COMPUTE_ORDER = 10;

    // ---- ops ----
    uint256 internal constant OP_ATTACK = 1;
    uint256 internal constant OP_DAMAGE = 2;
    uint256 internal constant OP_HP_DELTA = 3;
    uint256 internal constant OP_STAMINA = 4;
    uint256 internal constant OP_BOOST_ADD = 5;
    uint256 internal constant OP_BOOST_REMOVE = 6;
    uint256 internal constant OP_EFFECT_ADD = 7;
    uint256 internal constant OP_EFFECT_REMOVE = 8;
    uint256 internal constant OP_STATUS_CLEAR = 9;
    uint256 internal constant OP_SWITCH = 10;
    uint256 internal constant OP_EFFECT_EDIT = 11;
    uint256 internal constant OP_SET_MOVE = 12;
    uint256 internal constant OP_SET_SKIP = 13;
    uint256 internal constant OP_SET_KO = 14;
    uint256 internal constant OP_BOOST_CLEAR = 15;

    // ---- OnUpdateMonState state-variable ids (legacy MonStateIndexName), in the CALL payload ----
    uint256 internal constant VAR_HP = 0;
    uint256 internal constant VAR_STAMINA = 1;
    uint256 internal constant VAR_SPEED = 2;
    uint256 internal constant VAR_ATTACK = 3;
    uint256 internal constant VAR_IS_KO = 7;
    uint256 internal constant VAR_SKIP = 8;

    // ---- built-in (kit 0) mechanic ids; status ids equal their status class ----
    uint256 internal constant BURN = 1;
    uint256 internal constant FROSTBITE = 2;
    uint256 internal constant SLEEP = 3;
    uint256 internal constant PANIC = 4;
    uint256 internal constant ZAP = 5;
    uint256 internal constant BLESSED = 6;
    /// @dev Kit-0 marker: the side's current sleeper (target = side marker, data = mon + 1).
    uint256 internal constant SLEEP_MARKER = 16;

    uint256 internal constant MAX_COMMANDS = 7;

    // =========================================================================================
    // CALL word: hook 5 | local id 6 | self lane 4 (side 1, mon 3) | self slot 2 | target bits 4
    //            | payload 12 | instance data 94 | continuation 4 | prior result 32
    //            | effect index 6 | record 64 | (free 13) | kit id 10 @246
    // The kit id is the dispatch key inside a roster bundle (kits/KitBundle.sol): the kernel ORs it in
    // from the mechanic id when it calls (withKit), so packCall and continuations never carry it.
    // =========================================================================================

    uint256 internal constant CALL_KIT_SHIFT = 246;

    /// @notice The kit id a call is dispatched to.
    /// @custom:solar-inline always
    function callKit(uint256 c) internal pure returns (uint256) {
        unchecked {
            return c >> CALL_KIT_SHIFT;
        }
    }

    /// @notice `c` addressed to mechanic `mechId`'s kit (kit id = mechId >> 6).
    /// @custom:solar-inline always
    function withKit(uint256 c, uint256 mechId) internal pure returns (uint256) {
        unchecked {
            return c | ((mechId >> 6) << CALL_KIT_SHIFT);
        }
    }

    /// @custom:solar-inline always
    function callHook(uint256 c) internal pure returns (uint256) {
        unchecked {
            return c & 0x1F;
        }
    }

    /// @custom:solar-inline always
    function callLocalId(uint256 c) internal pure returns (uint256) {
        unchecked {
            return (c >> 5) & 0x3F;
        }
    }

    /// @custom:solar-inline always
    function callSelfLane(uint256 c) internal pure returns (uint256) {
        unchecked {
            return (c >> 11) & 0xF;
        }
    }

    /// @notice Self slot: the self lane's side * 2 (Cmd.sideSlot). 2-slot effect passes: the absolute
    ///         slot the subject (callSelfLane) held when the pass began, as legacy builds one actives
    ///         word per pass; still side * 2 for a subject that was benched then.
    /// @custom:solar-inline always
    function callSelfSlot(uint256 c) internal pure returns (uint256) {
        unchecked {
            return (c >> 15) & 3;
        }
    }

    /// @custom:solar-inline always
    function callTargetBits(uint256 c) internal pure returns (uint256) {
        unchecked {
            return (c >> 17) & 0xF;
        }
    }

    /// @custom:solar-inline always
    function callPayload(uint256 c) internal pure returns (uint256) {
        unchecked {
            return (c >> 21) & 0xFFF;
        }
    }

    /// @custom:solar-inline always
    function callData(uint256 c) internal pure returns (uint256) {
        unchecked {
            return (c >> 33) & ((1 << 94) - 1);
        }
    }

    /// @custom:solar-inline always
    function callContinuation(uint256 c) internal pure returns (uint256) {
        unchecked {
            return (c >> 127) & 0xF;
        }
    }

    /// @custom:solar-inline always
    function callPrior(uint256 c) internal pure returns (uint256) {
        unchecked {
            return (c >> 131) & 0xFFFFFFFF;
        }
    }

    /// @custom:solar-inline always
    function callRecord(uint256 c) internal pure returns (uint256) {
        unchecked {
            return (c >> 169) & 0xFFFFFFFFFFFFFFFF;
        }
    }

    /// @notice AfterDamage hooks: what dealt the damage (legacy `source`), in the record field. An
    ///         in-lane attack passes its move record; a mechanic's commands pass
    ///         `FrameLib.KIND_MECHANIC | id << 2`; the kernel's Burn and Frostbite ticks pass their status id
    ///         the same way.
    /// @custom:solar-inline always
    function callSource(uint256 c) internal pure returns (uint256) {
        unchecked {
            return (c >> 169) & 0xFFFFFFFFFFFFFFFF;
        }
    }

    /// @notice Damage source of a mechanic id: a kind-1 record shape, so it never equals an in-lane
    ///         (kind-0) record.
    /// @custom:solar-inline always
    function mechanicSource(uint256 id) internal pure returns (uint256) {
        unchecked {
            return (id << 2) | 1;
        }
    }

    /// @notice The self slot of a call that tracks none (moves, abilities, singles effect hooks): the
    ///         self lane's side's slot index 0, absolute slot side * 2. 2 for NO_SUBJECT (unused).
    /// @custom:solar-inline always
    function sideSlot(uint256 selfLane) internal pure returns (uint256) {
        unchecked {
            return (selfLane >> 1) & 2;
        }
    }

    /// @param selfSlot An absolute slot (< 4): Cmd.sideSlot(selfLane), or a 2-slot effect pass's
    ///        subject slot (callSelfSlot).
    /// @custom:solar-inline always
    function packCall(
        uint256 hook,
        uint256 localId,
        uint256 selfLane,
        uint256 selfSlot,
        uint256 targetBits,
        uint256 payload,
        uint256 data,
        uint256 record
    ) internal pure returns (uint256) {
        unchecked {
            return hook | (localId << 5) | (selfLane << 11) | (selfSlot << 15) | (targetBits << 17)
                | (payload << 21) | (data << 33) | (record << 169);
        }
    }

    /// @custom:solar-inline always
    function withContinuation(uint256 c, uint256 cont, uint256 prior) internal pure returns (uint256) {
        unchecked {
            c &= ~((uint256(0xF) << 127) | (uint256(0xFFFFFFFF) << 131));
            return c | (cont << 127) | ((prior & 0xFFFFFFFF) << 131);
        }
    }

    // =========================================================================================
    // Return header: count 3 | remove self 1 | has new data 1 | new data 94 | in-flight 32
    //                | in-flight changed 1 | continuation 4
    // =========================================================================================

    /// @custom:solar-inline always
    function hdrCount(uint256 h) internal pure returns (uint256) {
        unchecked {
            return h & 0x7;
        }
    }

    /// @custom:solar-inline always
    function hdrRemove(uint256 h) internal pure returns (bool) {
        unchecked {
            return h & 0x8 != 0;
        }
    }

    /// @custom:solar-inline always
    function hdrHasData(uint256 h) internal pure returns (bool) {
        unchecked {
            return h & 0x10 != 0;
        }
    }

    /// @custom:solar-inline always
    function hdrData(uint256 h) internal pure returns (uint256) {
        unchecked {
            return (h >> 5) & ((1 << 94) - 1);
        }
    }

    /// @custom:solar-inline always
    function hdrInflight(uint256 h) internal pure returns (uint256) {
        unchecked {
            return (h >> 99) & 0xFFFFFFFF;
        }
    }

    /// @custom:solar-inline always
    function hdrContinuation(uint256 h) internal pure returns (uint256) {
        unchecked {
            return (h >> 132) & 0xF;
        }
    }

    uint256 internal constant HDR_REMOVE = 0x8;
    uint256 internal constant HDR_HAS_DATA = 0x10;

    /// @custom:solar-inline always
    function hdrNewData(uint256 data) internal pure returns (uint256) {
        unchecked {
            return HDR_HAS_DATA | (data << 5);
        }
    }

    /// @custom:solar-inline always
    function hdrInflightValue(uint256 v) internal pure returns (uint256) {
        unchecked {
            return (v << 99) | (uint256(1) << 131);
        }
    }

    /// @custom:solar-inline always
    function hdrContinue(uint256 cont) internal pure returns (uint256) {
        unchecked {
            return cont << 132;
        }
    }

    // =========================================================================================
    // Command builders
    // =========================================================================================

    /// @dev ATTACK: attacker lane 4 @8 | target slot 3 @12 (4-7: none) | lane target 1 @15
    ///      (ATTACK_TARGET_LANE) | power 16 @16 | accuracy 8 @32 | volatility 8 @40 | type 4 @48
    ///      | class 2 @52 | crit 8 @56 | effect id 16 @64 | chance 8 @80 | pre-rolled 1 @88
    ///      (ATTACK_ROLLS, with the rolls @96)
    /// @custom:solar-inline always
    function attack(
        uint256 attackerLane,
        uint256 targetSlot,
        uint256 power,
        uint256 accuracy,
        uint256 volatility,
        uint256 moveType,
        uint256 moveClass,
        uint256 crit,
        uint256 effectId,
        uint256 effectChance
    ) internal pure returns (uint256) {
        unchecked {
            return OP_ATTACK | (attackerLane << 8) | ((targetSlot & 7) << 12) | (power << 16) | (accuracy << 32)
                | (volatility << 40) | (moveType << 48) | (moveClass << 52) | (crit << 56) | (effectId << 64)
                | (effectChance << 80);
        }
    }

    /// @dev ATTACK flag @88: the kit supplies the damage hash instead of the kernel deriving it as
    ///      keccak256(abi.encode(attackRng, attackerSide)). For every legacy attack whose hash is not
    ///      that one: a re-derived rng (a second hit, a switch-in strike: keccak(derivedRng, side)), a
    ///      per-slot hash (keccak(keccak(rng, side), slot)), or a hash with no attacker mix
    ///      (keccak(rng)). Fields: accuracy roll 7 @96 | crit roll 7 @103 | scaling roll 64 @110. The
    ///      effect rider rolls on the attack rng, so a pre-rolled attack carries none (effect id 0).
    uint256 internal constant ATTACK_ROLLS = 1 << 88;

    /// @dev ATTACK flag @15, the target field's fourth bit: the field holds a lane (side * 4 + mon)
    ///      instead of an absolute slot, so the attack can reach a benched mon or the attacker itself
    ///      (legacy damage computed over an arbitrary defender, then dealDamage). No vacancy check: the
    ///      lane always holds a mon.
    uint256 internal constant ATTACK_TARGET_LANE = 1 << 15;

    /// @notice Marks an ATTACK as pre-rolled from `h`, the damage hash its accuracy (uint64 % 100),
    ///         volatility (bits 64-127) and crit ((h >> 128) % 100) rolls read.
    /// @custom:solar-inline always
    function withRolls(uint256 attackCmd, uint256 h) internal pure returns (uint256) {
        unchecked {
            return attackCmd | ATTACK_ROLLS | ((uint256(uint64(h)) % 100) << 96) | (((h >> 128) % 100) << 103)
                | (uint256(uint64(h >> 64)) << 110);
        }
    }

    /// @custom:solar-inline always
    function damage(uint256 targetLane, uint256 amount) internal pure returns (uint256) {
        unchecked {
            return OP_DAMAGE | (targetLane << 8) | (amount << 16);
        }
    }

    /// @custom:solar-inline always
    function hpDelta(uint256 targetLane, int256 amount) internal pure returns (uint256) {
        unchecked {
            return OP_HP_DELTA | (targetLane << 8) | (uint256(uint32(int32(amount))) << 16);
        }
    }

    /// @custom:solar-inline always
    function stamina(uint256 targetLane, int256 delta) internal pure returns (uint256) {
        unchecked {
            return OP_STAMINA | (targetLane << 8) | (uint256(uint8(int8(delta))) << 16);
        }
    }

    /// @dev One StatBoostLib lane (count 1): percent 8 | count 7 | multiply 1.
    /// @custom:solar-inline always
    function boostLane(uint256 percent, bool multiply) internal pure returns (uint256) {
        unchecked {
            return (percent << 8) | 2 | (multiply ? uint256(1) : 0);
        }
    }

    /// @dev BOOST_ADD: lane 4 @8 | perm 1 @12 | five 16-bit stat lanes @16 (atk, def, spAtk, spDef, speed)
    /// @custom:solar-inline always
    function boostAdd(uint256 targetLane, bool perm, uint256 lanes) internal pure returns (uint256) {
        unchecked {
            return OP_BOOST_ADD | (targetLane << 8) | ((perm ? uint256(1) : 0) << 12) | (lanes << 16);
        }
    }

    /// @custom:solar-inline always
    function boostRemove(uint256 targetLane, bool perm) internal pure returns (uint256) {
        unchecked {
            return OP_BOOST_REMOVE | (targetLane << 8) | ((perm ? uint256(1) : 0) << 12);
        }
    }

    /// @dev EFFECT_ADD: id 16 @16 | steps 12 @32 | target 5 @44 | upsert 1 @49 | data 30 @64
    /// @custom:solar-inline always
    function effectAdd(uint256 id, uint256 steps, uint256 target, uint256 data) internal pure returns (uint256) {
        unchecked {
            return OP_EFFECT_ADD | (id << 16) | (steps << 32) | (target << 44) | (data << 64);
        }
    }

    /// @custom:solar-inline always
    function effectUpsert(uint256 id, uint256 steps, uint256 target, uint256 data) internal pure returns (uint256) {
        unchecked {
            return effectAdd(id, steps, target, data) | (uint256(1) << 49);
        }
    }

    /// @custom:solar-inline always
    function effectRemove(uint256 id, uint256 target) internal pure returns (uint256) {
        unchecked {
            return OP_EFFECT_REMOVE | (id << 16) | (target << 44);
        }
    }

    /// @custom:solar-inline always
    function effectEdit(uint256 id, uint256 target, uint256 data) internal pure returns (uint256) {
        unchecked {
            return OP_EFFECT_EDIT | (id << 16) | (target << 44) | (data << 64);
        }
    }

    /// @dev STATUS_CLEAR: lane 4 @8 | class 4 @12 (0 = any)
    /// @custom:solar-inline always
    function statusClear(uint256 targetLane, uint256 statusClass) internal pure returns (uint256) {
        unchecked {
            return OP_STATUS_CLEAR | (targetLane << 8) | (statusClass << 12);
        }
    }

    /// @dev SET_MOVE: side 1 @8 | slot index 1 @9 | move limb 24 (index 8 | extraData 16) @16. Rewrites
    ///      the slot's submitted move for the rest of the turn (Sleep turning a move into a rest).
    /// @custom:solar-inline always
    function setMoveSlot(uint256 absSlot, uint256 moveIndex, uint256 extraData) internal pure returns (uint256) {
        unchecked {
            return OP_SET_MOVE | ((absSlot >> 1) << 8) | ((absSlot & 1) << 9) | ((moveIndex | (extraData << 8)) << 16);
        }
    }

    /// @dev SET_SKIP / SET_KO: lane 4 @8 | value 1 @12 (legacy updateMonState(ShouldSkipTurn / IsKnockedOut)).
    function setSkip(uint256 targetLane, bool value) internal pure returns (uint256) {
        return OP_SET_SKIP | (targetLane << 8) | ((value ? uint256(1) : 0) << 12);
    }

    function setKo(uint256 targetLane, bool value) internal pure returns (uint256) {
        return OP_SET_KO | (targetLane << 8) | ((value ? uint256(1) : 0) << 12);
    }

    function boostClear(uint256 targetLane) internal pure returns (uint256) {
        return OP_BOOST_CLEAR | (targetLane << 8);
    }

    /// @dev SWITCH: side 1 @8 | slot 2 @9 | mon 4 @12
    /// @custom:solar-inline always
    function switchMon(uint256 side, uint256 slot, uint256 mon) internal pure returns (uint256) {
        unchecked {
            return OP_SWITCH | (side << 8) | (slot << 9) | (mon << 12);
        }
    }
}
