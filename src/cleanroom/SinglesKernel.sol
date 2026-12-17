// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {Type} from "../Enums.sol";
import {TypeCalcLib} from "../types/TypeCalcLib.sol";
import {Cmd} from "./Cmd.sol";
import {FrameLib} from "./FrameLib.sol";

/// @title SinglesKernel
/// @notice Milestone-1 clean-room singles kernel (ARCHITECTURE.md sections 1, 3 and 6). Pure over an
///         in-memory frame: it never touches battle storage (the PvP shell's lazy STATIC load is the
///         only SLOAD, behind FrameLib.ensureStatic). Mechanics are in-lane attacks, kernel built-ins
///         (Burn, stamina regen) or Tier-1 kit resolvers reached by STATICCALL with the frame as
///         calldata, returning commands the kernel applies.
/// @dev Turn sequencing, hook order, KO timing and every rng derivation mirror the legacy Engine's
///      singles path (_executeInternal / _handleMove / _handleSwitch / _runEffectsCore /
///      _dealDamageInternal / _addEffectInternal), so the two agree on state after every entry.
library SinglesKernel {
    using FrameLib for uint256;

    uint256 internal constant SWITCH = 125;
    uint256 internal constant NO_OP = 126;
    uint256 internal constant NONE = 0xFF; // non-acting lane on a forced-switch turn
    uint256 internal constant SWITCH_PRIORITY = 6;
    uint256 internal constant DEFAULT_PRIORITY = 3;
    uint256 internal constant TYPE_NONE = 14;
    uint256 internal constant NOT_FOUND = type(uint256).max;
    uint256 internal constant NO_SUBJECT = 0xF;
    /// @dev keccak256 of the CREATE3 proxy initcode 0x67363d3d37363d34f03d5260086018f3.
    bytes32 internal constant PROXY_INITCODE_HASH = 0x21c35dbe1b344a2488cf3321d6ce542f8e9f305544ff09e4993a62319a497c1f;

    // TMP word: bit 0 KO occurred | lane step unions 8 x 12 @16 | global union 12 @112
    //           | bucket lengths 9 x 4 @128 (memory only; the stored word counts are in P1)
    //           | effect-pass depth 8 @164
    uint256 internal constant UNION_SHIFT = 16;
    uint256 internal constant GLOBAL_UNION_SHIFT = 112;
    uint256 internal constant LEN_SHIFT = 128;
    uint256 internal constant INFLIGHT_SHIFT = 192; // TMP: in-flight PreDamage value (int32)
    /// @dev TMP bits 4-7 (2-slot): slots whose active's speed changed since the scheduler last read it
    ///      (legacy _speedDirtySlots). Bit 8: a switch, KO or active speed change since the last slot
    ///      effect-pass scan (legacy _effectScanDirty).
    uint256 internal constant SPEED_DIRTY_SHIFT = 4;
    uint256 internal constant SCAN_DIRTY_BIT = 1 << 8;
    /// @dev TMP bit 9: a removal left a tombstone since the last end-of-turn compaction.
    uint256 internal constant TOMB_BIT = 1 << 9;
    /// @dev Step index past the frame: one word per bucket, bit 16 * step + j set while slot j of the
    ///      bucket holds a live instance listening at `step`. Memory only; rebuilt with the bucket.
    uint256 internal constant IDX_OFFSET = 2528;
    /// @dev Kit address cache past the step index: one word per kit id (< 32).
    uint256 internal constant KIT_CACHE_OFFSET = 2816;
    /// @dev Bit 0 of every 16-bit step lane (12 lanes).
    uint256 internal constant IDX_COLUMN = 0x000100010001000100010001000100010001000100010001;
    /// @dev A bucket longer than this (its third word in use) is compacted at the end of the turn.
    uint256 internal constant COMPACT_AT = 8;
    /// @dev TMP: effect passes (and OnRemove dispatches) in progress. They hold bucket indices, so a
    ///      full bucket is compacted only at depth 0.
    uint256 internal constant DEPTH_SHIFT = 164;
    /// @dev TMP: lanes holding at least one boost source (8 bits @172), valid while bit 180 is set.
    ///      Adds keep it current; removals invalidate it and the next fold rebuilds it.
    uint256 internal constant SRC_LANES_SHIFT = 172;
    uint256 internal constant SRC_LANES_VALID = uint256(1) << 180;

    error GameAlreadyOver();
    error KitCallFailed();
    error TooManyEffects();
    error TooManyBoosts();
    error Unsupported(uint256 what);

    // =========================================================================================
    // Turn
    // =========================================================================================

    /// @notice Runs one entry. `p0Limb` / `p1Limb`: move index 8 | extraData 16.
    /// @return winnerPlusOne 0 while the game goes on, else winner side + 1.
    function turn(uint256 f, uint256 p0Limb, uint256 p1Limb, uint256 turnRng) internal returns (uint256) {
        unchecked {
            if (f.winner() != 0) {
                revert GameAlreadyOver();
            }
            uint256 stored = f.storedFlag();
            uint256 flag = 2;
            uint256 tid = f.turnId();
            if (stored < 2) {
                // Forced switch: only the flagged side acts, with no fresh rng (legacy tempRNG = 0).
                f.setWordRaw(FrameLib.W_MOVES, stored == 0 ? (p0Limb | (NONE << 128)) : (NONE | (p1Limb << 128)));
                f.setWordRaw(FrameLib.W_RNG, 0);
                flag = _handleMove(f, stored, 2);
            } else {
                f.setWordRaw(FrameLib.W_MOVES, p0Limb | (p1Limb << 128));
                f.setWordRaw(FrameLib.W_RNG, turnRng);
                uint256 prio = _priorityPlayer(f, p0Limb, p1Limb, turnRng);
                uint256 other = 1 - prio;
                flag = _roundPhase(f, prio, other, Cmd.STEP_ROUND_START, flag);
                // Acted bits (legacy actedSlotsThisTurnMask): the priority slot, then both.
                f.setWordRaw(
                    FrameLib.W_MOVES, f.word(FrameLib.W_MOVES) | (uint256(1) << ((prio << 7) + FrameLib.ACTED_BIT))
                );
                flag = _handleMove(f, prio, flag);
                flag = _afterMovePhase(f, prio, flag);
                f.setWordRaw(
                    FrameLib.W_MOVES, f.word(FrameLib.W_MOVES) | (uint256(1) << ((other << 7) + FrameLib.ACTED_BIT))
                );
                flag = _handleMove(f, other, flag);
                if (tid == 0) {
                    _activateAbility(f, (prio << 2) | f.active(prio));
                    _activateAbility(f, (other << 2) | f.active(other));
                }
                flag = _afterMovePhase(f, other, flag);
                flag = _roundPhase(f, prio, other, Cmd.STEP_ROUND_END, flag);
                // Round-end regen is gated on the STORED flag, which a move-driven switch can rewrite.
                if (f.storedFlag() == 2) {
                    _regen(f, 0);
                    _regen(f, 1);
                    if (f.koOccurred()) {
                        f.setKoOccurred(false);
                        flag = _checkKo(f, 2);
                    }
                }
            }
            uint256 w = f.winner();
            if (w != 0) {
                return w;
            }
            _maybeCompact(f);
            uint256 c = f.core();
            c = (c & ~((uint256(0xFFFF) << FrameLib.TURN_SHIFT) | (uint256(0xFF) << FrameLib.FLAG_SHIFT)))
                | ((tid + 1) << FrameLib.TURN_SHIFT) | (flag << FrameLib.FLAG_SHIFT);
            f.setCore(c);
            return 0;
        }
    }

    // =========================================================================================
    // Turn order
    // =========================================================================================

    /// @custom:solar-inline always
    function _priorityPlayer(uint256 f, uint256 p0Limb, uint256 p1Limb, uint256 turnRng) internal returns (uint256) {
        unchecked {
            uint256 p0 = _movePriority(f, 0, p0Limb);
            uint256 p1 = _movePriority(f, 1, p1Limb);
            uint256 s0 = FrameLib.effStatOf(f.word(FrameLib.W_EFFSTAT), 4);
            uint256 s1 = FrameLib.effStatOf(f.word(FrameLib.W_EFFSTAT + 1), 4);
            if (_orderHooked(f)) {
                return _hookedFirst(f, p0, p1, s0, s1, turnRng);
            }
            if (p0 != p1) {
                return p0 > p1 ? 0 : 1;
            }
            if (s0 != s1) {
                return s0 > s1 ? 0 : 1;
            }
            return turnRng % 2;
        }
    }

    // OnComputeOrder word: one 64-bit lane per absolute slot: speed 32 | priority 16 @32
    // | slower-first @48 | exempt @49 (legacy TargetLib.order*). Singles slots 1 and 3 are empty and exempt.
    uint256 internal constant ORDER_PRIORITY_SHIFT = 32;
    uint256 internal constant ORDER_SLOWER_FIRST_BIT = 48;
    uint256 internal constant ORDER_EXEMPT_BIT = 49;

    /// @dev Any OnComputeOrder subscriber among the global and the active mons' instances.
    function _orderHooked(uint256 f) internal pure returns (bool) {
        uint256 tmp = f.word(FrameLib.W_TMP);
        uint256 bit = uint256(1) << Cmd.STEP_COMPUTE_ORDER;
        return (tmp >> GLOBAL_UNION_SHIFT) & bit != 0 || (tmp >> (UNION_SHIFT + 12 * f.active(0))) & bit != 0
            || (tmp >> (UNION_SHIFT + 12 * (4 | f.active(1)))) & bit != 0;
    }

    function _orderLane(uint256 priority, uint256 speed) internal pure returns (uint256 lane) {
        lane = speed | (priority << ORDER_PRIORITY_SHIFT);
        if (priority >= SWITCH_PRIORITY) {
            lane |= uint256(1) << ORDER_EXEMPT_BIT;
        }
    }

    function _orderKey(uint256 lane) internal pure returns (uint256) {
        uint256 speed = lane & 0xFFFFFFFF;
        if ((lane >> ORDER_SLOWER_FIRST_BIT) & 1 != 0) {
            speed = 0xFFFFFFFF - speed;
        }
        return (((lane >> ORDER_PRIORITY_SHIFT) & 0xFFFF) << 32) | speed;
    }

    /// @dev Legacy _hookedPriorityPlayerIndex: hooks run on the global bucket in list order, then on the
    ///      actives' buckets in slot order, each transforming the previous output. Exempt lanes keep
    ///      their inputs; others take the hooked priority (clamped below switch) and slower-first bit.
    function _hookedFirst(uint256 f, uint256 p0, uint256 p1, uint256 s0, uint256 s1, uint256 turnRng)
        internal
        returns (uint256)
    {
        unchecked {
            uint256 order = _orderLane(p0, s0) | (_orderLane(SWITCH_PRIORITY, 0) << 64) | (_orderLane(p1, s1) << 128)
                | (_orderLane(SWITCH_PRIORITY, 0) << 192);
            uint256 out = _runOrderHooks(f, FrameLib.TARGET_GLOBAL, order);
            out = _runOrderHooks(f, f.active(0), out);
            out = _runOrderHooks(f, 4 | f.active(1), out);
            uint256 k0;
            uint256 k1;
            for (uint256 slot; slot < 4; slot += 2) {
                uint256 lane = (order >> (slot << 6)) & 0xFFFFFFFFFFFFFFFF;
                if ((lane >> ORDER_EXEMPT_BIT) & 1 == 0) {
                    uint256 hooked = out >> (slot << 6);
                    uint256 pr = (hooked >> ORDER_PRIORITY_SHIFT) & 0xFFFF;
                    if (pr >= SWITCH_PRIORITY) {
                        pr = SWITCH_PRIORITY - 1;
                    }
                    lane = (lane & 0xFFFFFFFF) | (pr << ORDER_PRIORITY_SHIFT)
                        | (hooked & (uint256(1) << ORDER_SLOWER_FIRST_BIT));
                }
                if (slot == 0) {
                    k0 = _orderKey(lane);
                } else {
                    k1 = _orderKey(lane);
                }
            }
            if (k0 != k1) {
                return k0 > k1 ? 0 : 1;
            }
            return turnRng % 2;
        }
    }

    /// @dev OnComputeOrder over one bucket. The order word goes to the kit as the calldata word after
    ///      the frame; the kit returns the transformed word as its first output word.
    function _runOrderHooks(uint256 f, uint256 target, uint256 order) internal returns (uint256) {
        unchecked {
            uint256 b = FrameLib.bucketOf(target);
            uint256 bit = uint256(1) << (16 + Cmd.STEP_COMPUTE_ORDER);
            uint256 mask = (uint256(1) << 27) | bit;
            uint256 base = b * FrameLib.BUCKET_SLOTS;
            uint256 end = base + _len(f, b);
            uint256 i = _scan(f, base, end, mask, bit);
            while (i < end) {
                uint256 inst = f.effectAt(i);
                uint256 id = FrameLib.instId(inst);
                uint256 call = Cmd.packCall(
                    Cmd.HOOK_STEP_BASE + Cmd.STEP_COMPUTE_ORDER,
                    id & 63,
                    target < 16 ? target : NO_SUBJECT,
                    0,
                    0,
                    FrameLib.instData(inst),
                    0
                );
                assembly ("memory-safe") {
                    mstore(add(f, 2208), order) // FRAME_BYTES: the extra calldata word
                }
                (, uint256 out) = _invokeLen(f, id, call, 2272);
                assembly ("memory-safe") {
                    order := mload(add(out, 0x20))
                }
                _release(out);
                i = _scan(f, i + 1, end, mask, bit);
            }
            return order;
        }
    }

    /// @custom:solar-inline always
    function _movePriority(uint256 f, uint256 side, uint256 limb) internal returns (uint256) {
        return _movePriorityAt(f, (side << 2) | f.active(side), limb, _impliedTarget(side));
    }

    function _movePriorityAt(uint256 f, uint256 l, uint256 limb, uint256 targetBits) internal returns (uint256) {
        unchecked {
            uint256 idx = limb & 0xFF;
            if (idx == SWITCH) {
                return SWITCH_PRIORITY;
            }
            if (idx >= 4) {
                return DEFAULT_PRIORITY; // rest, or an out-of-lane index
            }
            uint256 rec = FrameLib.recordAt(f.staticM(l), idx);
            if (FrameLib.recKind(rec) == FrameLib.KIND_EMPTY) {
                return DEFAULT_PRIORITY;
            }
            uint256 p = FrameLib.recPriority(rec);
            if (p != FrameLib.DYNAMIC_PRIORITY) {
                return p;
            }
            uint256 id = FrameLib.recId(rec);
            uint256 call =
                Cmd.packCall(Cmd.HOOK_MOVE_ORDER, id & 63, l, targetBits, (limb >> 8) & 0xFFF, 0, rec);
            (uint256 hdr, uint256 out) = _invoke(f, id, call);
            _release(out);
            return Cmd.hdrInflight(hdr) & 0xF;
        }
    }

    /// @custom:solar-inline always
    function _impliedTarget(uint256 side) internal pure returns (uint256) {
        unchecked {
            return uint256(1) << ((1 - side) << 1);
        }
    }

    // =========================================================================================
    // Moves and switches
    // =========================================================================================

    function _handleMove(uint256 f, uint256 side, uint256 prevFlag) internal returns (uint256 flag) {
        unchecked {
            flag = prevFlag;
            uint256 limb = f.moveLimb(side << 1);
            uint256 idx = limb & 0xFF;
            uint256 extra = (limb >> 8) & 0xFFFF;
            uint256 mon = f.active(side);
            uint256 l = (side << 2) | mon;
            uint256 ln = f.lane(l);
            // Rest by a live, unskipped mon after turn 0: nothing happens (regen runs in AfterMove).
            if (idx == NO_OP && ln & (FrameLib.SKIP_BIT | FrameLib.KO_BIT) == 0 && f.turnId() != 0) {
                return flag;
            }
            if (ln & FrameLib.SKIP_BIT != 0) {
                f.setLane(l, ln & ~FrameLib.SKIP_BIT);
                uint256 stored = f.storedFlag();
                if (stored != 0 && stored != 1) {
                    return flag;
                }
            }
            if (prevFlag < 2) {
                return flag;
            }
            if ((f.turnId() == 0 || FrameLib.isKo(ln)) && idx != SWITCH) {
                idx = SWITCH;
                extra = _firstNonKo(f, side);
            }
            if (idx == SWITCH) {
                uint256 target = extra & 0xFFF;
                if (target >= 4 || FrameLib.isKo(f.lane((side << 2) | target))) {
                    return flag;
                }
                if (f.turnId() != 0 && target == mon) {
                    return flag;
                }
                _handleSwitch(f, side << 1, target, mon);
            } else if (idx < 4) {
                uint256 rec = FrameLib.recordAt(f.staticM(l), idx);
                uint256 kind = FrameLib.recKind(rec);
                if (kind == FrameLib.KIND_EMPTY) {
                    return flag;
                }
                uint256 cost = FrameLib.recStamina(rec);
                if (cost == FrameLib.DYNAMIC_STAMINA) {
                    uint256 id = FrameLib.recId(rec);
                    (uint256 hdr, uint256 out) = _invoke(
                        f,
                        id,
                        Cmd.packCall(Cmd.HOOK_MOVE_STAMINA, id & 63, l, _impliedTarget(side), extra & 0xFFF, 0, rec)
                    );
                    _release(out);
                    cost = Cmd.hdrInflight(hdr);
                }
                uint256 st = FrameLib.staminaOf(ln);
                if (st < cost) {
                    return flag;
                }
                ln = f.lane(l);
                f.setLane(l, (ln & ~(uint256(0xF) << FrameLib.STAMINA_SHIFT)) | ((st - cost) << FrameLib.STAMINA_SHIFT));
                if (kind == FrameLib.KIND_INLANE) {
                    _attack(
                        f,
                        Cmd.attack(
                            l,
                            (1 - side) << 1,
                            FrameLib.recPower(rec),
                            FrameLib.recAccuracy(rec),
                            10,
                            FrameLib.recType(rec),
                            FrameLib.recClass(rec),
                            5,
                            FrameLib.recId(rec),
                            FrameLib.recEffectChance(rec)
                        ),
                        f.rng(),
                        rec
                    );
                } else {
                    _runMoveResolver(f, l, rec, extra & 0xFFF);
                }
            }
            // idx == NO_OP (or an unknown index): nothing happens.
            if (f.koOccurred()) {
                f.setKoOccurred(false);
                flag = _checkKo(f, side);
            }
        }
    }

    /// @custom:solar-inline always
    function _runMoveResolver(uint256 f, uint256 l, uint256 rec, uint256 payload) internal {
        _runMoveResolverAt(f, l, rec, payload, _impliedTarget(l >> 2), f.rng());
    }

    /// @param moveRng The move's rng (2-slot odd slots: the legacy actionRng). The kit sees it in the
    ///        frame during its own calls and the move's ATTACK commands roll on it; effect hooks fired
    ///        by those commands keep the turn rng.
    /// @custom:solar-inline always
    function _runMoveResolverAt(
        uint256 f,
        uint256 l,
        uint256 rec,
        uint256 payload,
        uint256 targetBits,
        uint256 moveRng
    ) internal {
        unchecked {
            uint256 turnRng = f.rng();
            uint256 id = FrameLib.recId(rec);
            if (FrameLib.recParams(rec) & FrameLib.CAP_ALL_STATICS != 0) {
                for (uint256 i; i < 8; ++i) {
                    f.ensureStatic(i);
                }
            }
            uint256 call = Cmd.packCall(Cmd.HOOK_MOVE, id & 63, l, targetBits, payload, 0, rec);
            while (true) {
                uint256 hdr;
                uint256 out;
                if (moveRng == turnRng) {
                    (hdr, out) = _invoke(f, id, call);
                } else {
                    f.setWordRaw(FrameLib.W_RNG, moveRng);
                    (hdr, out) = _invoke(f, id, call);
                    f.setWordRaw(FrameLib.W_RNG, turnRng);
                }
                uint256 result = _applyCommands(f, out, Cmd.hdrCount(hdr), id, moveRng);
                _release(out);
                uint256 cont = Cmd.hdrContinuation(hdr);
                if (cont == 0) {
                    break;
                }
                call = Cmd.withContinuation(call, cont, result);
            }
        }
    }

    /// @custom:solar-inline always
    function _firstNonKo(uint256 f, uint256 side) internal pure returns (uint256) {
        unchecked {
            for (uint256 i; i < 4; ++i) {
                if (!FrameLib.isKo(f.lane((side << 2) | i))) {
                    return i;
                }
            }
            return 0;
        }
    }

    /// @param slot Absolute slot (singles: side * 2). `curMon` may be EMPTY_SLOT (a doubles send-in).
    /// @custom:solar-inline always
    function _handleSwitch(uint256 f, uint256 slot, uint256 newMon, uint256 curMon) internal {
        unchecked {
            uint256 side = slot >> 1;
            uint256 curLane = (side << 2) | curMon;
            if (curMon != FrameLib.EMPTY_SLOT && !FrameLib.isKo(f.lane(curLane))) {
                if (_laneListens(f, curLane, Cmd.STEP_SWITCH_OUT)) {
                    _runEffects(f, curLane, Cmd.STEP_SWITCH_OUT, curLane, 0);
                }
                // Temp boost expiry, after the switch-out pass (it observes the boosted stats). The
                // legacy 2-slot switch (_handleSlotSwitch) never expires temp boosts; mirrored here.
                if (!f.twoSlot()) {
                    _expireTempBoosts(f, curLane);
                }
                if (_globalListens(f, Cmd.STEP_SWITCH_OUT)) {
                    _runEffects(f, FrameLib.TARGET_GLOBAL, Cmd.STEP_SWITCH_OUT, curLane, 0);
                }
            }
            f.setActiveAt(slot, newMon);
            f.setWordRaw(FrameLib.W_TMP, f.word(FrameLib.W_TMP) | SCAN_DIRTY_BIT);
            uint256 newLane = (side << 2) | newMon;
            f.ensureStatic(newLane);
            ensureBucket(f, newLane);
            refreshEffStatSlot(f, slot);
            if (_laneListens(f, newLane, Cmd.STEP_SWITCH_IN)) {
                _runEffects(f, newLane, Cmd.STEP_SWITCH_IN, newLane, 0);
            }
            if (_globalListens(f, Cmd.STEP_SWITCH_IN)) {
                _runEffects(f, FrameLib.TARGET_GLOBAL, Cmd.STEP_SWITCH_IN, newLane, 0);
            }
            if (f.turnId() != 0 && !FrameLib.isKo(f.lane(newLane))) {
                _activateAbility(f, newLane);
            }
        }
    }

    /// @dev A move-driven switch (SWITCH command): the legacy singles path validates, switches,
    ///      then rewrites the STORED switch flag from a fresh KO check.
    /// @custom:solar-inline always
    function _switchFromCommand(uint256 f, uint256 side, uint256 mon) internal {
        unchecked {
            uint256 cur = f.active(side);
            if (mon >= 4 || FrameLib.isKo(f.lane((side << 2) | mon))) {
                return;
            }
            if (f.turnId() != 0 && mon == cur) {
                return;
            }
            _handleSwitch(f, side << 1, mon, cur);
            if (f.winner() != 0) {
                return;
            }
            f.setStoredFlag(_checkKo(f, side));
        }
    }

    /// @dev 2-slot move-driven switch (legacy _switchActiveMonForSlotInternal): slot legality, the
    ///      same-mon rule, then the slot switch; no flag rewrite (the end-of-turn mask covers it).
    function _slotSwitchFromCommand(uint256 f, uint256 slot, uint256 mon) internal {
        unchecked {
            uint256 cur = f.activeAt(slot);
            if (!_legalSlotTarget(f, slot, mon)) {
                return;
            }
            if (f.turnId() != 0 && mon == cur) {
                return;
            }
            _handleSwitch(f, slot, mon, cur);
        }
    }

    /// @dev Legacy _isLegalSlotSwitchTarget (doubles): on the roster, not KO'd, not the ally's active.
    function _legalSlotTarget(uint256 f, uint256 slot, uint256 mon) internal pure returns (bool) {
        unchecked {
            if (mon >= 4 || FrameLib.isKo(f.lane(((slot >> 1) << 2) | mon))) {
                return false;
            }
            return mon != f.activeAt(slot ^ 1);
        }
    }

    function _activateAbility(uint256 f, uint256 l) internal {
        unchecked {
            uint256 rec = FrameLib.abilityOf(f.staticS(l));
            uint256 kind = FrameLib.recKind(rec);
            uint256 id = FrameLib.recId(rec);
            if (kind == 0) {
                // Self-registering mon-local effect: no call, steps come from the record's params.
                if (_find(f, id, l) == NOT_FOUND) {
                    _addEffect(f, id, FrameLib.recParams(rec), l, 0, false);
                }
            } else if (kind == 1) {
                if (FrameLib.recParams(rec) & FrameLib.CAP_ALL_STATICS != 0) {
                    for (uint256 i; i < 8; ++i) {
                        f.ensureStatic(i);
                    }
                }
                uint256 call = Cmd.packCall(
                    Cmd.HOOK_ABILITY, id & 63, l, f.twoSlot() ? 0 : _impliedTarget(l >> 2), 0, 0, rec
                );
                (uint256 hdr, uint256 out) = _invoke(f, id, call);
                _applyCommands(f, out, Cmd.hdrCount(hdr), id, f.rng());
                _release(out);
            }
        }
    }

    // =========================================================================================
    // KO and winner
    // =========================================================================================

    /// @custom:solar-inline always
    function _checkKo(uint256 f, uint256 prio) internal pure returns (uint256) {
        unchecked {
            if (f.winner() != 0) {
                return 0;
            }
            bool a0 = FrameLib.isKo(f.lane(f.active(0)));
            bool a1 = FrameLib.isKo(f.lane(4 | f.active(1)));
            if (prio >= 2) {
                if (a0 && !a1) {
                    return 0;
                }
                if (!a0 && a1) {
                    return 1;
                }
                return 2;
            }
            bool prioKo = prio == 0 ? a0 : a1;
            bool otherKo = prio == 0 ? a1 : a0;
            if (prioKo && !otherKo) {
                return prio;
            }
            if (!prioKo && otherKo) {
                return 1 - prio;
            }
            return 2;
        }
    }

    /// @custom:solar-inline always
    function _checkWinner(uint256 f, uint256 side) internal pure {
        unchecked {
            if (f.winner() != 0) {
                return;
            }
            uint256 c = f.core();
            uint256 base = side << 2;
            for (uint256 i; i < 4; ++i) {
                if (!FrameLib.isKo(FrameLib.laneOf(c, base | i))) {
                    return;
                }
            }
            f.setWinner(2 - side); // other side + 1
        }
    }

    // =========================================================================================
    // Effect passes
    // =========================================================================================

    /// @custom:solar-inline always
    function _roundPhase(uint256 f, uint256 prio, uint256 other, uint256 step, uint256 flag)
        internal
        returns (uint256)
    {
        unchecked {
            // Each pass only when something listens at this step (a pass with no listener is a no-op).
            if (_globalListens(f, step)) {
                flag = _handleEffects(f, 2, true, step, flag);
            }
            if (_laneListens(f, (prio << 2) | f.active(prio), step)) {
                flag = _handleEffects(f, prio, false, step, flag);
            }
            if (_laneListens(f, (other << 2) | f.active(other), step)) {
                flag = _handleEffects(f, other, false, step, flag);
            }
            return flag;
        }
    }

    /// @custom:solar-inline always
    function _afterMovePhase(uint256 f, uint256 side, uint256 flag) internal returns (uint256) {
        unchecked {
            if (_laneListens(f, (side << 2) | f.active(side), Cmd.STEP_AFTER_MOVE)) {
                flag = _handleEffects(f, side, false, Cmd.STEP_AFTER_MOVE, flag);
            }
            if (_globalListens(f, Cmd.STEP_AFTER_MOVE)) {
                flag = _handleEffects(f, side, true, Cmd.STEP_AFTER_MOVE, flag);
            }
            if (f.moveLimb(side << 1) & 0xFF == NO_OP) {
                _regen(f, side);
                if (f.koOccurred()) {
                    f.setKoOccurred(false);
                    flag = _checkKo(f, 2);
                }
            }
            return flag;
        }
    }

    /// @param player 0/1, or 2 for a round-level global pass.
    /// @custom:solar-inline always
    function _handleEffects(uint256 f, uint256 player, bool global, uint256 step, uint256 flag)
        internal
        returns (uint256)
    {
        unchecked {
            if (f.winner() != 0) {
                return flag;
            }
            if (global) {
                uint256 subject = player == 2 ? NO_SUBJECT : (player << 2) | f.active(player);
                _runEffects(f, FrameLib.TARGET_GLOBAL, step, subject, 0);
            } else {
                uint256 l = (player << 2) | f.active(player);
                if (!_laneListens(f, l, step)) {
                    return flag;
                }
                if (FrameLib.isKo(f.lane(l))) {
                    return flag;
                }
                _runEffects(f, l, step, l, 0);
            }
            if (f.koOccurred()) {
                f.setKoOccurred(false);
                flag = _checkKo(f, player);
            }
            return flag;
        }
    }

    /// @dev Runs every live instance in `target`'s bucket that listens at `step`, in insertion order.
    ///      The bucket length is re-read after each dispatch, so an instance appended to the same
    ///      target during the pass also runs (the legacy dirty-count rule).
    function _runEffects(uint256 f, uint256 target, uint256 step, uint256 subject, uint256 prior) internal {
        unchecked {
            uint256 b = FrameLib.bucketOf(target);
            ensureBucket(f, b);
            // Tombstones carry the spare step bit 27, which the mask requires to be clear.
            uint256 bit = uint256(1) << (16 + step);
            uint256 mask = (uint256(1) << 27) | bit;
            uint256 base = b * FrameLib.BUCKET_SLOTS;
            uint256 ip = f + IDX_OFFSET + (b << 5);
            uint256 sh = step << 4;
            uint256 bits;
            assembly ("memory-safe") {
                bits := and(shr(sh, mload(ip)), 0xFFF)
            }
            if (bits != 0) {
                if (subject < 8 && f.twoSlot()) {
                    // Legacy builds a pass's actives word once: the subject's slot when the pass
                    // began rides along (Cmd.callSelfSlot), tagged by bit 6.
                    uint256 ss = f.slotOfLane(subject);
                    if (ss != FrameLib.NO_SLOT) {
                        subject |= (ss | 4) << 4;
                    }
                }
                // Indices are stable during a pass (compaction waits for depth 0). The index is re-read
                // after every dispatch above the slot just run: removals drop out and instances
                // appended during the pass run too (the legacy dirty-count rule).
                f.setWordRaw(FrameLib.W_TMP, f.word(FrameLib.W_TMP) + (uint256(1) << DEPTH_SHIFT));
                while (bits != 0) {
                    uint256 j = _lowestBit(bits);
                    _dispatchEffect(f, base + j, f.effectAt(base + j), step, subject, prior);
                    assembly ("memory-safe") {
                        bits := and(and(shr(sh, mload(ip)), 0xFFF), not(sub(shl(add(j, 1), 1), 1)))
                    }
                }
                f.setWordRaw(FrameLib.W_TMP, f.word(FrameLib.W_TMP) - (uint256(1) << DEPTH_SHIFT));
            }
        }
    }

    /// @custom:solar-inline always
    function _lowestBit(uint256 x) internal pure returns (uint256 r) {
        assembly ("memory-safe") {
            let b := and(x, sub(0, x))
            // x has at most 12 significant bits here
            r := add(add(gt(b, 0x80), gt(b, 0x8)), add(gt(b, 0x800), 0))
            r := shl(2, r)
            let nib := shr(r, b)
            r := add(r, add(gt(nib, 1), add(gt(nib, 2), gt(nib, 4))))
        }
    }

    /// @dev First index in [i, n) whose instance satisfies inst & mask == want, else n. Word-parallel:
    ///      mask and want only use bits below 33 of a lane, so adding 2^63 - 1 to each masked lane of
    ///      (word xor want) sets that lane's top bit unless the lane matched, with no carry across lanes.
    function _scan(uint256 f, uint256 i, uint256 n, uint256 mask, uint256 want) internal pure returns (uint256 r) {
        assembly ("memory-safe") {
            r := n
            if lt(i, n) {
                let ones := 0x0000000000000001000000000000000100000000000000010000000000000001
                let low := 0x7fffffffffffffff7fffffffffffffff7fffffffffffffff7fffffffffffffff
                let high := not(low)
                let mrep := mul(mask, ones)
                let wrep := mul(want, ones)
                let base := add(f, 0x340) // W_EFFECT * 32
                let wi := shr(2, i)
                let wend := shr(2, add(n, 3))
                let valid := and(high, shl(shl(6, and(i, 3)), not(0)))
                for {} lt(wi, wend) { wi := add(wi, 1) } {
                    let x := and(xor(mload(add(base, shl(5, wi))), wrep), mrep)
                    let m := and(and(not(add(x, low)), valid), high)
                    if m {
                        let b := and(m, sub(0, m))
                        let idx := add(shl(2, wi), add(gt(b, shl(63, 1)), add(gt(b, shl(127, 1)), gt(b, shl(191, 1)))))
                        if lt(idx, n) { r := idx }
                        break
                    }
                    valid := high
                }
            }
        }
    }

    /// @dev Live length of a bucket (one past its last live instance).
    /// @custom:solar-inline always
    function _len(uint256 f, uint256 b) internal pure returns (uint256) {
        unchecked {
            return (f.word(FrameLib.W_TMP) >> (LEN_SHIFT + (b << 2))) & 0xF;
        }
    }

    /// @dev Sets a bucket's length and, when its word count changes, the stored count in P1.
    /// @custom:solar-inline always
    function _setLen(uint256 f, uint256 b, uint256 len) internal pure {
        unchecked {
            uint256 sh = LEN_SHIFT + (b << 2);
            f.setWordRaw(FrameLib.W_TMP, (f.word(FrameLib.W_TMP) & ~(uint256(0xF) << sh)) | (len << sh));
            uint256 p1 = f.word(FrameLib.W_P1);
            uint256 words = (len + 3) >> 2;
            if (FrameLib.bucketWordsOf(p1, b) != words) {
                uint256 ws = FrameLib.BUCKET_WORDS_SHIFT + (b << 1);
                f.setWord(FrameLib.W_P1, (p1 & ~(uint256(3) << ws)) | (words << ws));
            }
        }
    }

    /// @dev `prior` carries the hook's 32-bit prior result in its low bits and, for OnUpdateMonState,
    ///      the state-variable id above them (sent as the CALL payload). PreDamage hooks read and
    ///      update the in-flight damage in TMP, so each sees the previous one's output. For
    ///      PreDamage / AfterDamage, bits 64+ hold the damage source (sent as the CALL record).
    /// @custom:solar-inline always
    function _dispatchEffect(uint256 f, uint256 i, uint256 inst, uint256 step, uint256 subject, uint256 prior)
        internal
    {
        unchecked {
            uint256 id = FrameLib.instId(inst);
            if (id == Cmd.BURN || id == Cmd.FROSTBITE) {
                _builtinHook(f, inst, step);
                return;
            }
            if (step == Cmd.STEP_PRE_DAMAGE) {
                prior = (prior & ~uint256(0xFFFFFFFF)) | ((f.word(FrameLib.W_TMP) >> INFLIGHT_SHIFT) & 0xFFFFFFFF);
            }
            uint256 call = Cmd.packCall(
                Cmd.HOOK_STEP_BASE + step,
                id & 63,
                subject & 0xF,
                0,
                (prior >> 32) & 0xFFF,
                FrameLib.instData(inst),
                prior >> 64
            ) | ((prior & 0xFFFFFFFF) << 131);
            if (subject > 0x3F) {
                call = (call & ~(uint256(3) << 15)) | (((subject >> 4) & 3) << 15);
            }
            (uint256 hdr, uint256 out) = _invoke(f, id, call);
            uint256 result;
            if (hdr & 7 != 0) {
                result = _applyCommands(f, out, hdr & 7, id, f.rng());
            }
            _release(out);
            // A continuation re-invokes the hook after its commands landed (as for moves), with the
            // last ATTACK's damage as the prior result; the final header's data / removal apply.
            uint256 cont = Cmd.hdrContinuation(hdr);
            while (cont != 0) {
                call = Cmd.withContinuation(call, cont, result);
                (hdr, out) = _invoke(f, id, call);
                result = _applyCommands(f, out, hdr & 7, id, f.rng());
                _release(out);
                cont = Cmd.hdrContinuation(hdr);
            }
            if (hdr & ((uint256(1) << 131) | 0x18) == 0) {
                return; // no removal, no new data, no in-flight value (the common passive-effect reply)
            }
            if (step == Cmd.STEP_ON_REMOVE) {
                return;
            }
            if (step == Cmd.STEP_PRE_DAMAGE && (hdr >> 131) & 1 != 0) {
                uint256 tmp = f.word(FrameLib.W_TMP) & ~(uint256(0xFFFFFFFF) << INFLIGHT_SHIFT);
                f.setWordRaw(FrameLib.W_TMP, tmp | (Cmd.hdrInflight(hdr) << INFLIGHT_SHIFT));
            }
            if (Cmd.hdrRemove(hdr)) {
                _removeEffectAt(f, i);
            } else if (Cmd.hdrHasData(hdr)) {
                _setEffectData(f, i, Cmd.hdrData(hdr));
            }
        }
    }

    /// @dev Kit 0 inline: Burn (RoundEnd maxHp / 16, 8, 4 by degree) and Frostbite (RoundEnd maxHp / 16).
    ///      Their stat debuffs are implied by the status nibble in the fold; max HP comes from the frame.
    function _builtinHook(uint256 f, uint256 inst, uint256 step) internal {
        unchecked {
            if (step != Cmd.STEP_ROUND_END) {
                return;
            }
            uint256 l = FrameLib.instTarget(inst);
            uint256 denom = 16;
            if (FrameLib.instId(inst) == Cmd.BURN) {
                uint256 degree = FrameLib.instData(inst) & 0x3;
                denom = degree == 3 ? 4 : (degree == 2 ? 8 : 16);
            }
            _dealDamage(f, l, FrameLib.maxHpOf(f.staticS(l)) / denom, _mechSource(FrameLib.instId(inst)));
        }
    }

    // =========================================================================================
    // Effect list
    // =========================================================================================

    /// @custom:solar-inline always
    function _find(uint256 f, uint256 id, uint256 target) internal view returns (uint256) {
        unchecked {
            uint256 b = FrameLib.bucketOf(target);
            ensureBucket(f, b);
            uint256 base = b * FrameLib.BUCKET_SLOTS;
            uint256 end = base + _len(f, b);
            uint256 i = _scan(f, base, end, 0xFFFF | (uint256(0x1F) << 28), id | (target << 28));
            return i < end ? i : NOT_FOUND;
        }
    }

    /// @custom:solar-inline always
    function _setEffectData(uint256 f, uint256 i, uint256 data) internal pure {
        unchecked {
            uint256 inst = f.effectAt(i);
            uint256 updated = (inst & ~(FrameLib.DATA_MASK << FrameLib.DATA_SHIFT))
                | ((data & FrameLib.DATA_MASK) << FrameLib.DATA_SHIFT);
            if (updated != inst) {
                f.setEffectAt(i, updated);
            }
        }
    }

    /// @custom:solar-inline always
    function _append(uint256 f, uint256 inst) internal view {
        unchecked {
            uint256 b = FrameLib.bucketOf((inst >> 28) & 0x1F);
            ensureBucket(f, b);
            uint256 len = _len(f, b);
            if (len >= FrameLib.BUCKET_SLOTS && (f.word(FrameLib.W_TMP) >> DEPTH_SHIFT) & 0xFF == 0) {
                len = _compact(f, b);
            }
            if (len >= FrameLib.BUCKET_SLOTS) {
                revert TooManyEffects();
            }
            f.setEffectAt(b * FrameLib.BUCKET_SLOTS + len, inst);
            _setLen(f, b, len + 1);
            _idxSet(f, b, len, inst);
            f.setWordRaw(FrameLib.W_TMP, f.word(FrameLib.W_TMP) | _unionBits(b, inst));
        }
    }

    /// @dev Drops a full bucket's tombstones, keeping the live instances in order (legacy iteration
    ///      order skips tombstones, so this is invisible to it). Vacated slots become tombstones, so
    ///      stored words stay nonzero. Only at pass depth 0: no caller holds an index into the bucket.
    /// @return len The bucket's new live length.
    function _compact(uint256 f, uint256 b) internal pure returns (uint256 len) {
        unchecked {
            uint256 base = b * FrameLib.BUCKET_SLOTS;
            uint256 n = _len(f, b);
            for (uint256 i; i < n; ++i) {
                uint256 inst = f.effectAt(base + i);
                if (FrameLib.instId(inst) == 0) {
                    continue;
                }
                if (len != i) {
                    f.setEffectAt(base + len, inst);
                    f.setEffectAt(base + i, (inst & ~uint256(0xFFFF)) | (uint256(1) << 27));
                }
                ++len;
            }
            if (len != n) {
                _setLen(f, b, len);
                _rebuildIdx(f, b, len);
            }
        }
    }

    /// @dev Adds slot j's instance to its bucket's step index (tombstones and markers add nothing).
    /// @custom:solar-inline always
    function _idxSet(uint256 f, uint256 b, uint256 j, uint256 inst) internal pure {
        unchecked {
            uint256 steps = (inst >> 16) & 0x7FF;
            if (steps == 0 || (inst >> 27) & 1 != 0) {
                return;
            }
            uint256 ip = f + IDX_OFFSET + (b << 5);
            assembly ("memory-safe") {
                // Spread step bit s to bit 16s, a nibble at a time: v * (1 + 2^15 + 2^30 + 2^45) puts
                // copies of v 15 apart (no overlap), so bit k of copy k lands on 16k.
                let m := 0x200040008001
                let k := 0x0001000100010001
                let sp := or(
                    and(mul(and(steps, 0xF), m), k),
                    or(shl(64, and(mul(and(shr(4, steps), 0xF), m), k)), shl(128, and(mul(shr(8, steps), m), k)))
                )
                mstore(ip, or(mload(ip), shl(j, sp)))
            }
        }
    }

    function _rebuildIdx(uint256 f, uint256 b, uint256 len) internal pure {
        unchecked {
            uint256 ip = f + IDX_OFFSET + (b << 5);
            assembly ("memory-safe") {
                mstore(ip, 0)
            }
            uint256 base = b * FrameLib.BUCKET_SLOTS;
            for (uint256 j; j < len; ++j) {
                _idxSet(f, b, j, f.effectAt(base + j));
            }
        }
    }

    function _addEffect(uint256 f, uint256 id, uint256 steps, uint256 target, uint256 data, bool upsert) internal {
        unchecked {
            if (id < 16) {
                _addStatus(f, id, target);
                return;
            }
            if (upsert) {
                uint256 i = _find(f, id, target);
                if (i != NOT_FOUND) {
                    _setEffectData(f, i, data);
                    return;
                }
            }
            if ((steps >> Cmd.STEP_ON_APPLY) & 1 != 0) {
                // OnApply runs before the instance exists; the kit refuses (legacy shouldApply) by
                // returning remove, or replaces the initial data.
                (bool refused, uint256 newData) = _onApply(f, id, target, data);
                if (refused) {
                    return;
                }
                data = newData;
            }
            _append(f, FrameLib.packInstance(id, steps, target, data));
        }
    }

    /// @dev Exclusive statuses: a different status blocks; the same class re-applies (only Burn
    ///      escalates, its degree capped at 3); a free lane applies. Burn and Frostbite are inline;
    ///      Sleep, Panic, Zap and Blessed run their OnApply (and Sleep's apply condition) in the
    ///      status kit before the instance and the status nibble are written.
    function _addStatus(uint256 f, uint256 cls, uint256 l) internal {
        unchecked {
            uint256 ln = f.lane(l);
            uint256 cur = FrameLib.statusOf(ln);
            if (cur != 0) {
                if (cur == cls && cls == Cmd.BURN) {
                    uint256 i = _find(f, Cmd.BURN, l);
                    uint256 degree = FrameLib.instData(f.effectAt(i));
                    if (degree < 3) {
                        _setEffectData(f, i, degree + 1);
                    }
                }
                return;
            }
            uint256 steps;
            uint256 data;
            if (cls == Cmd.BURN || cls == Cmd.FROSTBITE) {
                steps = 1 << Cmd.STEP_ROUND_END;
                data = cls == Cmd.BURN ? 1 : 0;
            } else {
                if (cls == Cmd.BLESSED) {
                    steps = (1 << Cmd.STEP_ON_REMOVE) | (1 << Cmd.STEP_PRE_DAMAGE);
                } else if (cls <= Cmd.ZAP) {
                    steps = (1 << Cmd.STEP_ROUND_START) | (1 << Cmd.STEP_ROUND_END) | (1 << Cmd.STEP_ON_REMOVE);
                } else {
                    revert Unsupported(cls);
                }
                bool refused;
                (refused, data) = _onApply(f, cls, l, 0);
                if (refused) {
                    return;
                }
            }
            _append(f, FrameLib.packInstance(cls, steps, l, data));
            ln = f.lane(l);
            f.setLane(l, (ln & ~(FrameLib.STATUS_MASK << FrameLib.STATUS_SHIFT)) | (cls << FrameLib.STATUS_SHIFT));
            // A fresh application carries its debuff again (legacy onApply adds a new boost source).
            uint256 p1 = f.word(FrameLib.W_P1);
            uint256 off = uint256(1) << (FrameLib.DEBUFF_OFF_SHIFT + l);
            if (p1 & off != 0) {
                f.setWord(FrameLib.W_P1, p1 & ~off);
            }
            _refreshIfActive(f, l);
        }
    }

    function _onApply(uint256 f, uint256 id, uint256 target, uint256 data) internal returns (bool refused, uint256) {
        (uint256 hdr, uint256 out) = _invoke(
            f,
            id,
            Cmd.packCall(
                Cmd.HOOK_STEP_BASE + Cmd.STEP_ON_APPLY, id & 63, target < 16 ? target : NO_SUBJECT, 0, 0, data, 0
            )
        );
        _applyCommands(f, out, Cmd.hdrCount(hdr), id, f.rng());
        _release(out);
        if (Cmd.hdrRemove(hdr)) {
            return (true, 0);
        }
        return (false, Cmd.hdrHasData(hdr) ? Cmd.hdrData(hdr) : data);
    }

    function _removeEffectAt(uint256 f, uint256 i) internal {
        unchecked {
            uint256 inst = f.effectAt(i);
            uint256 id = FrameLib.instId(inst);
            if (id == 0) {
                return;
            }
            uint256 target = FrameLib.instTarget(inst);
            if (id < 16 && target < 16) {
                uint256 ln = f.lane(target);
                f.setLane(target, ln & ~(FrameLib.STATUS_MASK << FrameLib.STATUS_SHIFT));
                _refreshIfActive(f, target);
            }
            if ((FrameLib.instSteps(inst) >> Cmd.STEP_ON_REMOVE) & 1 != 0) {
                f.setWordRaw(FrameLib.W_TMP, f.word(FrameLib.W_TMP) + (uint256(1) << DEPTH_SHIFT));
                _dispatchEffect(f, i, inst, Cmd.STEP_ON_REMOVE, target < 16 ? target : NO_SUBJECT, 0);
                f.setWordRaw(FrameLib.W_TMP, f.word(FrameLib.W_TMP) - (uint256(1) << DEPTH_SHIFT));
            }
            // Tombstone: clear only the id and set the spare step bit, so a stored EFFECT word never
            // returns to zero (the PvP shell keeps its writes nonzero-to-nonzero).
            f.setEffectAt(i, (inst & ~uint256(0xFFFF)) | (uint256(1) << 27));
            uint256 b = i / FrameLib.BUCKET_SLOTS;
            uint256 base = b * FrameLib.BUCKET_SLOTS;
            uint256 ip = f + IDX_OFFSET + (b << 5);
            uint256 col = IDX_COLUMN << (i - base);
            assembly ("memory-safe") {
                mstore(ip, and(mload(ip), not(col)))
            }
            uint256 len = _len(f, b);
            if (len > COMPACT_AT) {
                // Only a long bucket can be compacted: flag it for the end of the turn.
                f.setWordRaw(FrameLib.W_TMP, f.word(FrameLib.W_TMP) | TOMB_BIT);
            }
            while (len > 0 && FrameLib.instId(f.effectAt(base + len - 1)) == 0) {
                --len;
            }
            _setLen(f, b, len);
            _rebuildUnions(f, b);
        }
    }

    function _statusClear(uint256 f, uint256 l, uint256 expected) internal {
        unchecked {
            uint256 cls = FrameLib.statusOf(f.lane(l));
            if (cls == 0 || (expected != 0 && cls != expected)) {
                return;
            }
            uint256 i = _find(f, cls, l);
            if (i != NOT_FOUND) {
                _removeEffectAt(f, i);
            }
        }
    }

    /// @notice Loads a bucket's live words on first use (PvP shell; the CPU shell marks every bucket
    ///         loaded). Bucket b lives at region offset 40 + 3b.
    /// @dev ensureBucket behind an inline loaded-bit test (the common case: already loaded).
    /// @custom:solar-inline always
    function _ensureLoaded(uint256 f, uint256 b) internal view {
        unchecked {
            if ((f.word(FrameLib.W_DIRTY) >> (FrameLib.LOADED_E_SHIFT + b)) & 1 == 0) {
                ensureBucket(f, b);
            }
        }
    }

    /// @custom:solar-inline always
    function ensureBucket(uint256 f, uint256 b) internal view {
        unchecked {
            uint256 d = f.word(FrameLib.W_DIRTY);
            if ((d >> (FrameLib.LOADED_E_SHIFT + b)) & 1 != 0) {
                return;
            }
            uint256 region = f.word(FrameLib.W_REGION);
            uint256 n = FrameLib.bucketWordsOf(f.word(FrameLib.W_P1), b);
            uint256 o = 3 * b;
            assembly ("memory-safe") {
                for { let k := 0 } lt(k, n) { k := add(k, 1) } {
                    mstore(add(f, shl(5, add(26, add(o, k)))), sload(add(region, add(40, add(o, k)))))
                }
            }
            f.setWordRaw(FrameLib.W_DIRTY, d | (uint256(1) << (FrameLib.LOADED_E_SHIFT + b)));
            rebuildBucket(f, b);
            if (b < 8) {
                // A mon's STATIC_S word loads with its bucket, so whatever reaches a bench mon (damage
                // and its KO test, an OnUpdateMonState pass with it as subject) can read max HP.
                f.ensureStaticS(b);
            }
        }
    }

    /// @notice Recomputes a bucket's length and step union from its words. Run when a bucket is loaded
    ///         and after a removal.
    function rebuildBucket(uint256 f, uint256 b) internal pure {
        _rebuildUnions(f, b);
        _rebuildIdx(f, b, _len(f, b));
    }

    /// @dev Length and step union of a bucket from its words (the step index is left alone).
    function _rebuildUnions(uint256 f, uint256 b) internal pure {
        unchecked {
            uint256 base = b * FrameLib.BUCKET_SLOTS;
            uint256 tmp = f.word(FrameLib.W_TMP);
            if (b < 8) {
                tmp &= ~(uint256(0xFFF) << (UNION_SHIFT + 12 * b));
            } else if (b == FrameLib.GLOBAL_BUCKET) {
                tmp &= ~(uint256(0xFFF) << GLOBAL_UNION_SHIFT);
            }
            uint256 len = FrameLib.bucketWordsOf(f.word(FrameLib.W_P1), b) << 2;
            while (len > 0 && FrameLib.instId(f.effectAt(base + len - 1)) == 0) {
                --len;
            }
            for (uint256 i; i < len; ++i) {
                tmp |= _unionBits(b, f.effectAt(base + i));
            }
            uint256 sh = LEN_SHIFT + (b << 2);
            f.setWordRaw(FrameLib.W_TMP, (tmp & ~(uint256(0xF) << sh)) | (len << sh));
        }
    }

    /// @dev Between turns (no pass is running), squeezes the tombstones out of every bucket past
    ///      COMPACT_AT slots, keeping the live instances in insertion order. Removal only trims trailing
    ///      tombstones, so marker churn ahead of a long-lived instance would otherwise fill a bucket that
    ///      legacy (unbounded lists, KV markers) never fills. Order-preserving, so passes and lookups see
    ///      exactly the legacy sequence. Vacated slots become tombstones (stored words stay nonzero).
    /// @dev End-of-turn compaction, only when some bucket holds 8+ slots (a length nibble with its top
    ///      bit set) and a removal from a long bucket left a tombstone since the last one. Invisible to
    ///      the game: order-preserving.
    /// @custom:solar-inline always
    function _maybeCompact(uint256 f) internal pure {
        unchecked {
            uint256 tmp = f.word(FrameLib.W_TMP);
            if ((tmp >> LEN_SHIFT) & 0x888888888 != 0 && tmp & TOMB_BIT != 0) {
                f.setWordRaw(FrameLib.W_TMP, tmp & ~TOMB_BIT);
                _compactBuckets(f);
            }
        }
    }

    function _compactBuckets(uint256 f) internal pure {
        unchecked {
            for (uint256 b; b < FrameLib.BUCKETS; ++b) {
                uint256 len = _len(f, b);
                if (len <= COMPACT_AT) {
                    continue;
                }
                uint256 base = b * FrameLib.BUCKET_SLOTS;
                uint256 live;
                for (uint256 i; i < len; ++i) {
                    uint256 inst = f.effectAt(base + i);
                    if (inst & 0xFFFF != 0) {
                        if (live != i) {
                            f.setEffectAt(base + live, inst);
                        }
                        ++live;
                    }
                }
                if (live == len) {
                    continue;
                }
                for (uint256 i = live; i < len; ++i) {
                    f.setEffectAt(base + i, (f.effectAt(base + i) & ~uint256(0xFFFF)) | (uint256(1) << 27));
                }
                _setLen(f, b, live);
                rebuildBucket(f, b);
            }
        }
    }

    /// @dev TMP union bits contributed by one instance of bucket b (none for a tombstone or a marker).
    /// @custom:solar-inline always
    function _unionBits(uint256 b, uint256 inst) internal pure returns (uint256) {
        unchecked {
            if (inst & 0xFFFF == 0) {
                return 0;
            }
            uint256 steps = (inst >> 16) & 0x7FF;
            if (b < 8) {
                return steps << (UNION_SHIFT + 12 * b);
            }
            if (b == FrameLib.GLOBAL_BUCKET) {
                return steps << GLOBAL_UNION_SHIFT;
            }
            return 0;
        }
    }

    /// @dev A lane's step union is only known once its bucket is loaded (the PvP shell loads a bench
    ///      mon's bucket lazily), so load it first: damage and state changes can reach bench mons.
    /// @custom:solar-inline always
    function _laneListens(uint256 f, uint256 l, uint256 step) internal view returns (bool) {
        unchecked {
            return (f.word(FrameLib.W_TMP) >> (UNION_SHIFT + 12 * l + step)) & 1 != 0;
        }
    }

    /// @notice Whether any global instance (side markers included) listens at `step`.
    /// @custom:solar-inline always
    function _globalListens(uint256 f, uint256 step) internal pure returns (bool) {
        return (f.word(FrameLib.W_TMP) >> (GLOBAL_UNION_SHIFT + step)) & 1 != 0;
    }

    /// @custom:solar-inline always
    function _hasGlobal(uint256 f) internal pure returns (bool) {
        // Any global instance with a lifecycle step (side markers have none and never run).
        return (f.word(FrameLib.W_TMP) >> GLOBAL_UNION_SHIFT) & 0xFFF != 0;
    }

    // =========================================================================================
    // Commands
    // =========================================================================================

    /// @return result Damage of the last ATTACK (the continuation's prior result).
    /// @param attackRng The rng ATTACK commands roll on unless they carry their own (ATTACK_RNG_NEXT).
    function _applyCommands(uint256 f, uint256 out, uint256 n, uint256 issuer, uint256 attackRng)
        internal
        returns (uint256 result)
    {
        unchecked {
            for (uint256 i; i < n; ++i) {
                uint256 cmd;
                assembly ("memory-safe") {
                    cmd := mload(add(out, shl(5, add(i, 1))))
                }
                uint256 op = cmd & 0xFF;
                if (op == Cmd.OP_ATTACK) {
                    uint256 r = attackRng;
                    if (cmd & Cmd.ATTACK_RNG_NEXT != 0) {
                        ++i;
                        assembly ("memory-safe") {
                            r := mload(add(out, shl(5, add(i, 1))))
                        }
                    }
                    result = _attack(f, cmd, r, _mechSource(issuer));
                } else if (op == Cmd.OP_DAMAGE) {
                    _dealDamage(f, (cmd >> 8) & 0xF, (cmd >> 16) & 0xFFFFFFFF, _mechSource(issuer));
                } else if (op == Cmd.OP_HP_DELTA) {
                    _hpDelta(f, (cmd >> 8) & 0xF, int256(int32(uint32(cmd >> 16))));
                } else if (op == Cmd.OP_STAMINA) {
                    _staminaDelta(f, (cmd >> 8) & 0xF, int256(int8(uint8(cmd >> 16))));
                } else if (op == Cmd.OP_BOOST_ADD) {
                    _boostAdd(f, (cmd >> 8) & 0xF, (cmd >> 12) & 1 != 0, (cmd >> 16) & ((1 << 80) - 1), issuer);
                } else if (op == Cmd.OP_BOOST_REMOVE) {
                    _boostRemove(f, (cmd >> 8) & 0xF, (cmd >> 12) & 1 != 0, issuer);
                } else if (op == Cmd.OP_EFFECT_ADD) {
                    _addEffect(
                        f,
                        (cmd >> 16) & 0xFFFF,
                        (cmd >> 32) & 0xFFF,
                        (cmd >> 44) & 0x1F,
                        (cmd >> 64) & FrameLib.DATA_MASK,
                        (cmd >> 49) & 1 != 0
                    );
                } else if (op == Cmd.OP_EFFECT_REMOVE) {
                    uint256 idx = _find(f, (cmd >> 16) & 0xFFFF, (cmd >> 44) & 0x1F);
                    if (idx != NOT_FOUND) {
                        _removeEffectAt(f, idx);
                    }
                } else if (op == Cmd.OP_EFFECT_EDIT) {
                    uint256 idx = _find(f, (cmd >> 16) & 0xFFFF, (cmd >> 44) & 0x1F);
                    if (idx != NOT_FOUND) {
                        _setEffectData(f, idx, (cmd >> 64) & FrameLib.DATA_MASK);
                    }
                } else if (op == Cmd.OP_STATUS_CLEAR) {
                    _statusClear(f, (cmd >> 8) & 0xF, (cmd >> 12) & 0xF);
                } else if (op == Cmd.OP_SET_MOVE) {
                    uint256 sh = (((cmd >> 8) & 1) << 7) | (((cmd >> 9) & 1) << 6);
                    uint256 mv = f.word(FrameLib.W_MOVES);
                    f.setWordRaw(FrameLib.W_MOVES, (mv & ~(uint256(0xFFFFFF) << sh)) | (((cmd >> 16) & 0xFFFFFF) << sh));
                } else if (op == Cmd.OP_SET_SKIP) {
                    uint256 l = (cmd >> 8) & 0xF;
                    uint256 ln = f.lane(l);
                    f.setLane(l, (cmd >> 12) & 1 != 0 ? ln | FrameLib.SKIP_BIT : ln & ~FrameLib.SKIP_BIT);
                    _updateStateHook(f, l, Cmd.VAR_SKIP, (cmd >> 12) & 1);
                } else if (op == Cmd.OP_SET_KO) {
                    _setKo(f, (cmd >> 8) & 0xF, (cmd >> 12) & 1 != 0);
                } else if (op == Cmd.OP_BOOST_CLEAR) {
                    _boostClear(f, (cmd >> 8) & 0xF);
                } else if (op == Cmd.OP_SWITCH) {
                    if (f.twoSlot()) {
                        _slotSwitchFromCommand(f, (((cmd >> 8) & 1) << 1) | ((cmd >> 9) & 1), (cmd >> 12) & 0xF);
                    } else {
                        _switchFromCommand(f, (cmd >> 8) & 1, (cmd >> 12) & 0xF);
                    }
                } else {
                    revert Unsupported(op);
                }
            }
        }
    }

    // =========================================================================================
    // Damage
    // =========================================================================================

    /// @dev Damage source of a mechanic's commands (see `_dealDamage`): its id as a kind-1 record.
    /// @custom:solar-inline always
    function _mechSource(uint256 id) internal pure returns (uint256) {
        unchecked {
            return FrameLib.KIND_MECHANIC | (id << 2);
        }
    }

    /// @param r The attack's rng: the turn rng, or the operand word of an ATTACK_RNG_NEXT attack.
    /// @param source The damage source handed to AfterDamage hooks (see `_dealDamage`).
    function _attack(uint256 f, uint256 cmd, uint256 r, uint256 source) internal returns (uint256 dmg) {
        unchecked {
            uint256 defSlot = (cmd >> 12) & 7;
            if (defSlot > 3) {
                return 0; // no target (a 2-slot move without a chosen slot): a miss
            }
            uint256 defMon = f.activeAt(defSlot);
            if (defMon == FrameLib.EMPTY_SLOT) {
                return 0;
            }
            uint256 defLane = ((defSlot >> 1) << 2) | defMon;
            uint256 power = (cmd >> 16) & 0xFFFF;
            uint256 attackerSide = ((cmd >> 8) & 0xF) >> 2;
            if (power > 0) {
                uint256 h;
                if (cmd & Cmd.ATTACK_ROLLS != 0) {
                    // Pre-rolled (Cmd.withRolls): rebuild the hash slices the rolls below read.
                    h = ((cmd >> 96) & 0x7F) | (((cmd >> 110) & 0xFFFFFFFFFFFFFFFF) << 64)
                        | (((cmd >> 103) & 0x7F) << 128);
                } else {
                    assembly ("memory-safe") {
                        mstore(0x00, r)
                        mstore(0x20, attackerSide)
                        h := keccak256(0x00, 0x40)
                    }
                }
                if (cmd & Cmd.ATTACK_SLOT_HASH != 0) {
                    // Legacy dispatchCustomAttackMulti: one hash per target slot over the attacker mix.
                    assembly ("memory-safe") {
                        mstore(0x00, h)
                        mstore(0x20, defSlot)
                        h := keccak256(0x00, 0x40)
                    }
                }
                uint256 acc = (cmd >> 32) & 0xFF;
                if (acc < 100 && uint64(h) % 100 >= acc) {
                    return 0;
                }
                bool landed;
                (dmg, landed) = _damage(f, cmd, defLane, power, h);
                if (dmg > 0 && landed) {
                    _dealDamage(f, defLane, dmg, source);
                }
            }
            uint256 effId = (cmd >> 64) & 0xFFFF;
            if (effId != 0) {
                uint256 chance = (cmd >> 80) & 0xFF;
                if (chance != 0 && (power == 0 || dmg > 0)) {
                    // keccak(abi.encode(rng, attackerSide, "EFFECT")) without the allocation.
                    uint256 e;
                    assembly ("memory-safe") {
                        let p := mload(0x40)
                        mstore(p, r)
                        mstore(add(p, 0x20), attackerSide)
                        mstore(add(p, 0x40), 0x60)
                        mstore(add(p, 0x60), 6)
                        mstore(add(p, 0x80), shl(208, 0x454646454354))
                        e := keccak256(p, 0xa0)
                    }
                    if (e % 100 < chance) {
                        _addEffect(f, effId, 0, defLane, 0, false);
                    }
                }
            }
        }
    }

    /// @dev AttackCalculator._calculateDamageCore over frame stats. `landed` is false on a type
    ///      immunity (scaled power 0).
    function _damage(uint256 f, uint256 cmd, uint256 defLane, uint256 power, uint256 h)
        internal
        view
        returns (uint256 dmg, bool landed)
    {
        unchecked {
            uint256 defS = f.staticS(defLane);
            uint256 scaled;
            {
                Type mt = Type((cmd >> 48) & 0xF);
                scaled = TypeCalcLib.getTypeEffectiveness(mt, Type(FrameLib.type1Of(defS)), uint32(power));
                uint256 t2 = FrameLib.type2Of(defS);
                if (t2 != TYPE_NONE) {
                    scaled = TypeCalcLib.getTypeEffectiveness(mt, Type(t2), uint32(scaled));
                }
            }
            bool physical = (cmd >> 52) & 0x3 == 0;
            uint256 atk = _effStat(f, (cmd >> 8) & 0xF, physical ? 0 : 2);
            uint256 def = _effStat(f, defLane, physical ? 1 : 3);
            if (atk == 0) {
                atk = 1;
            }
            if (def == 0) {
                def = 1;
            }
            uint256 vol = (cmd >> 40) & 0xFF;
            uint256 scaling = 100;
            if (vol > 0) {
                uint256 roll = uint64(h >> 64);
                scaling = roll % 100 > 50 ? 100 + roll % (vol + 1) : 100 - roll % (vol + 1);
            }
            uint256 num = 1;
            uint256 den = 1;
            if ((h >> 128) % 100 <= (cmd >> 56) & 0xFF) {
                num = 3;
                den = 2;
            }
            uint256 raw = num * scaled * atk * scaling / (def * 100 * den);
            dmg = raw > uint256(uint32(type(int32).max)) ? uint256(uint32(type(int32).max)) : raw;
            landed = scaled > 0;
        }
    }

    /// @param source What dealt the damage (legacy `source`): the in-lane move's record, or a
    ///        mechanic's id as a kind-1 record (`_mechSource`). AfterDamage hooks receive it in the
    ///        CALL word's record field (`Cmd.callSource`).
    function _dealDamage(uint256 f, uint256 l, uint256 dmg, uint256 source) internal {
        unchecked {
            if (f.winner() != 0) {
                return;
            }
            uint256 ln = f.lane(l);
            if (FrameLib.isKo(ln)) {
                return;
            }
            uint256 side = l >> 2;
            _ensureLoaded(f, l); // a bench mon's bucket loads lazily in the PvP shell
            if (_laneListens(f, l, Cmd.STEP_PRE_DAMAGE)) {
                // Victim-side effects compose the in-flight value in list order (legacy tempPreDamage).
                uint256 tmp = f.word(FrameLib.W_TMP) & ~(uint256(0xFFFFFFFF) << INFLIGHT_SHIFT);
                f.setWordRaw(FrameLib.W_TMP, tmp | ((dmg & 0xFFFFFFFF) << INFLIGHT_SHIFT));
                uint256 activeLane = _pipelineLane(f, l);
                _runEffects(f, activeLane, Cmd.STEP_PRE_DAMAGE, activeLane, source << 64);
                int256 v = int256(int32(uint32(f.word(FrameLib.W_TMP) >> INFLIGHT_SHIFT)));
                if (v <= 0) {
                    return;
                }
                dmg = uint256(v);
                ln = f.lane(l);
            }
            if (dmg == 0) {
                return;
            }
            int256 d = FrameLib.hpDeltaOf(ln) - int256(dmg);
            ln = FrameLib.withHpDelta(ln, d);
            if (d + int256(FrameLib.maxHpOf(f.staticS(l))) <= 0) {
                f.setLane(l, ln | FrameLib.KO_BIT);
                f.setKoOccurred(true);
                f.setWordRaw(FrameLib.W_TMP, f.word(FrameLib.W_TMP) | SCAN_DIRTY_BIT);
                _checkWinner(f, side);
            } else {
                f.setLane(l, ln);
            }
            if (_laneListens(f, l, Cmd.STEP_AFTER_DAMAGE)) {
                uint256 activeLane = _pipelineLane(f, l);
                _runEffects(f, activeLane, Cmd.STEP_AFTER_DAMAGE, activeLane, (dmg & 0xFFFFFFFF) | (source << 64));
            }
        }
    }

    /// @dev The list a mon-state pipeline (PreDamage, AfterDamage, OnUpdateMonState) runs on: the
    ///      changed mon's side's active in singles (legacy _runEffects), the mon's own list in 2-slot
    ///      modes (legacy _runEffectsForMon).
    /// @custom:solar-inline always
    function _pipelineLane(uint256 f, uint256 l) internal pure returns (uint256) {
        unchecked {
            if (f.twoSlot()) {
                return l;
            }
            uint256 side = l >> 2;
            return (side << 2) | f.active(side);
        }
    }

    /// @dev Heal / drain without KO logic (legacy updateMonState(Hp)).
    function _hpDelta(uint256 f, uint256 l, int256 amount) internal {
        unchecked {
            uint256 ln = f.lane(l);
            // Heals and drains carry no KO logic and do not clamp (legacy updateMonState(Hp)):
            // overheal is a positive delta.
            f.setLane(l, FrameLib.withHpDelta(ln, FrameLib.hpDeltaOf(ln) + amount));
            _updateStateHook(f, l, Cmd.VAR_HP, uint256(amount));
        }
    }

    function _staminaDelta(uint256 f, uint256 l, int256 delta) internal {
        unchecked {
            uint256 ln = f.lane(l);
            int256 st = int256(FrameLib.staminaOf(ln)) + delta;
            if (st < 0) {
                st = 0;
            } else if (st > 15) {
                st = 15;
            }
            f.setLane(l, (ln & ~(uint256(0xF) << FrameLib.STAMINA_SHIFT)) | (uint256(st) << FrameLib.STAMINA_SHIFT));
            _updateStateHook(f, l, Cmd.VAR_STAMINA, uint256(delta));
        }
    }

    /// @custom:solar-inline always
    function _regen(uint256 f, uint256 side) internal {
        _regenLane(f, (side << 2) | f.active(side));
    }

    /// @custom:solar-inline always
    function _regenLane(uint256 f, uint256 l) internal {
        unchecked {
            uint256 ln = f.lane(l);
            uint256 st = FrameLib.staminaOf(ln);
            if (st >= FrameLib.baseStaminaOf(f.staticS(l))) {
                return;
            }
            f.setLane(l, ln + (uint256(1) << FrameLib.STAMINA_SHIFT));
            _updateStateHook(f, l, Cmd.VAR_STAMINA, 1);
        }
    }

    /// @dev OnUpdateMonState fires on the changed mon's side's active list (the legacy singles
    ///      pipeline), with the state-variable id and the signed value added.
    /// @custom:solar-inline always
    function _updateStateHook(uint256 f, uint256 l, uint256 stateVar, uint256 value) internal {
        unchecked {
            _ensureLoaded(f, l);
            if (_laneListens(f, l, Cmd.STEP_UPDATE_STATE)) {
                uint256 activeLane = _pipelineLane(f, l);
                _runEffects(f, activeLane, Cmd.STEP_UPDATE_STATE, l, (stateVar << 32) | (value & 0xFFFFFFFF));
            }
        }
    }

    /// @dev Legacy updateMonState(IsKnockedOut): a new KO locks the winner at once; clearing revives.
    function _setKo(uint256 f, uint256 l, bool value) internal {
        uint256 ln = f.lane(l);
        bool was = FrameLib.isKo(ln);
        if (value && !was) {
            f.setLane(l, ln | FrameLib.KO_BIT);
            f.setKoOccurred(true);
            f.setWordRaw(FrameLib.W_TMP, f.word(FrameLib.W_TMP) | SCAN_DIRTY_BIT);
            _checkWinner(f, l >> 2);
        } else if (!value && was) {
            f.setLane(l, ln & ~FrameLib.KO_BIT);
            f.setWordRaw(FrameLib.W_TMP, f.word(FrameLib.W_TMP) | SCAN_DIRTY_BIT);
        }
        _updateStateHook(f, l, Cmd.VAR_IS_KO, value ? 1 : 0);
    }

    // =========================================================================================
    // Stat boosts (StatBoostLib semantics, keyed by mechanic id)
    // Source (128 bits): id 16 | lane 4 @16 | perm @20 | speed lane 16 @21 | atk, def, spAtk, spDef @64
    // =========================================================================================

    /// @custom:solar-inline always
    function _statLaneShift(uint256 k) internal pure returns (uint256) {
        unchecked {
            return k == 4 ? 21 : 64 + (k << 4);
        }
    }

    /// @custom:solar-inline always
    function _boostAdd(uint256 f, uint256 l, bool perm, uint256 lanes, uint256 issuer) internal {
        uint256 hookBefore = _boostListeners(f, l);
        unchecked {
            uint256 n = f.boostCount();
            uint256 key = issuer | (l << 16) | ((perm ? uint256(1) : 0) << 20);
            for (uint256 j; j < n; ++j) {
                uint256 src = f.boostAt(j);
                if (src & 0x1FFFFF != key) {
                    continue;
                }
                for (uint256 k; k < 5; ++k) {
                    uint256 cl = (lanes >> (k << 4)) & 0xFFFF;
                    if (cl == 0) {
                        continue;
                    }
                    uint256 sh = _statLaneShift(k);
                    uint256 ex = (src >> sh) & 0xFFFF;
                    if (ex >> 8 != 0) {
                        if ((ex >> 1) & 0x7F < 127) {
                            ex += 2;
                        }
                    } else {
                        ex = cl;
                    }
                    src = (src & ~(uint256(0xFFFF) << sh)) | (ex << sh);
                }
                f.setBoostAt(j, src);
                _refreshIfActive(f, l);
                _fireBoostHooks(f, l, hookBefore);
                return;
            }
            if (n >= FrameLib.MAX_BOOSTS) {
                revert TooManyBoosts();
            }
            uint256 fresh = key;
            for (uint256 k; k < 5; ++k) {
                fresh |= ((lanes >> (k << 4)) & 0xFFFF) << _statLaneShift(k);
            }
            f.setBoostAt(n, fresh);
            f.setBoostCount(n + 1);
            f.setWordRaw(FrameLib.W_TMP, f.word(FrameLib.W_TMP) | (uint256(1) << (SRC_LANES_SHIFT + l)));
            _refreshIfActive(f, l);
            _fireBoostHooks(f, l, hookBefore);
        }
    }

    /// @dev clearAllStatBoosts: drops every source on the mon, perm and temp, including the Burn /
    ///      Frostbite debuff implied by its status (legacy kept it as the status's Perm boost source).
    /// @custom:solar-inline always
    function _boostClear(uint256 f, uint256 l) internal {
        unchecked {
            uint256 before = _boostListeners(f, l);
            bool implied;
            {
                uint256 status = FrameLib.statusOf(f.lane(l));
                uint256 p1 = f.word(FrameLib.W_P1);
                uint256 off = uint256(1) << (FrameLib.DEBUFF_OFF_SHIFT + l);
                if ((status == Cmd.BURN || status == Cmd.FROSTBITE) && p1 & off == 0) {
                    implied = true;
                    f.setWord(FrameLib.W_P1, p1 | off);
                }
            }
            uint256 n = f.boostCount();
            uint256 kept = n;
            uint256 j;
            while (j < kept) {
                if ((f.boostAt(j) >> 16) & 0xF != l) {
                    ++j;
                    continue;
                }
                --kept;
                if (j != kept) {
                    f.setBoostAt(j, f.boostAt(kept));
                }
            }
            if (kept != n || implied) {
                if (kept != n) {
                    f.setBoostCount(kept);
                    f.setWordRaw(FrameLib.W_TMP, f.word(FrameLib.W_TMP) & ~SRC_LANES_VALID);
                }
                _refreshIfActive(f, l);
                _fireBoostHooks(f, l, before);
            }
        }
    }

    /// @dev Folded stats before a boost change when the mon has OnUpdateMonState listeners (else 0).
    /// @custom:solar-inline always
    function _boostListeners(uint256 f, uint256 l) internal view returns (uint256) {
        _ensureLoaded(f, l);
        return _laneListens(f, l, Cmd.STEP_UPDATE_STATE) ? _currentFold(f, l) | (uint256(1) << 255) : 0;
    }

    /// @dev The lane's folded stats: an active's EFFSTAT slice (kept current by every refresh), else a
    ///      fresh fold.
    function _currentFold(uint256 f, uint256 l) internal view returns (uint256) {
        unchecked {
            uint256 slot = f.slotOfLane(l);
            if (slot != FrameLib.NO_SLOT) {
                return (f.word(FrameLib.W_EFFSTAT + (slot >> 1)) >> ((slot & 1) << 7))
                    & ((uint256(1) << (5 * FrameLib.EFFSTAT_BITS)) - 1);
            }
            f.ensureStatic(l);
            return _foldAll(f, l);
        }
    }

    /// @dev Legacy _applyBoostsWithListeners: OnUpdateMonState per changed stat, in lane order
    ///      (attack, defense, spAtk, spDef, speed), with the signed change.
    /// @custom:solar-inline always
    function _fireBoostHooks(uint256 f, uint256 l, uint256 before) internal {
        unchecked {
            if (before == 0) {
                return;
            }
            uint256 afterW = _currentFold(f, l);
            for (uint256 k; k < 5; ++k) {
                int256 d = int256(FrameLib.effStatOf(afterW, k)) - int256(FrameLib.effStatOf(before, k));
                if (d != 0) {
                    _updateStateHook(f, l, k == 4 ? Cmd.VAR_SPEED : Cmd.VAR_ATTACK + k, uint256(d));
                }
            }
        }
    }

    /// @custom:solar-inline always
    function _boostRemove(uint256 f, uint256 l, bool perm, uint256 issuer) internal {
        uint256 hookBefore = _boostListeners(f, l);
        unchecked {
            uint256 n = f.boostCount();
            uint256 key = issuer | (l << 16) | ((perm ? uint256(1) : 0) << 20);
            for (uint256 j; j < n; ++j) {
                if (f.boostAt(j) & 0x1FFFFF != key) {
                    continue;
                }
                uint256 last = n - 1;
                if (j != last) {
                    f.setBoostAt(j, f.boostAt(last));
                }
                f.setBoostCount(last);
                f.setWordRaw(FrameLib.W_TMP, f.word(FrameLib.W_TMP) & ~SRC_LANES_VALID);
                _refreshIfActive(f, l);
                _fireBoostHooks(f, l, hookBefore);
                return;
            }
        }
    }

    /// @custom:solar-inline always
    function _expireTempBoosts(uint256 f, uint256 l) internal {
        uint256 hookBefore = _boostListeners(f, l);
        unchecked {
            uint256 n = f.boostCount();
            uint256 kept = n;
            uint256 j;
            while (j < kept) {
                uint256 src = f.boostAt(j);
                if ((src >> 16) & 0xF != l || (src >> 20) & 1 != 0) {
                    ++j;
                    continue;
                }
                --kept;
                if (j != kept) {
                    f.setBoostAt(j, f.boostAt(kept));
                }
            }
            if (kept != n) {
                f.setBoostCount(kept);
                f.setWordRaw(FrameLib.W_TMP, f.word(FrameLib.W_TMP) & ~SRC_LANES_VALID);
                _refreshIfActive(f, l);
                _fireBoostHooks(f, l, hookBefore);
            }
        }
    }

    /// @custom:solar-inline always
    function _refreshIfActive(uint256 f, uint256 l) internal view {
        unchecked {
            uint256 slot = f.slotOfLane(l);
            if (slot != FrameLib.NO_SLOT) {
                if (f.twoSlot()) {
                    // Legacy _markActiveMonSpeedDirty: an active's speed change invalidates the
                    // scheduler's cached speed for its slot and the effect-pass scan.
                    uint256 w = FrameLib.W_EFFSTAT + (slot >> 1);
                    uint256 sh = (slot & 1) << 7;
                    uint256 before = FrameLib.effStatOf(f.word(w) >> sh, 4);
                    refreshEffStatSlot(f, slot);
                    if (FrameLib.effStatOf(f.word(w) >> sh, 4) != before) {
                        f.setWordRaw(
                            FrameLib.W_TMP,
                            f.word(FrameLib.W_TMP) | SCAN_DIRTY_BIT | (uint256(1) << (SPEED_DIRTY_SHIFT + slot))
                        );
                    }
                } else {
                    refreshEffStatSlot(f, slot);
                }
            }
        }
    }

    /// @notice Folds the active mon's base stats and boost sources into its EFFSTAT word.
    function refreshEffStat(uint256 f, uint256 side) internal pure {
        uint256 l = (side << 2) | f.active(side);
        f.setWordRaw(FrameLib.W_EFFSTAT + side, _foldAll(f, l));
    }

    /// @notice EFFSTAT for one absolute slot: slot index 0 in the side word's low 128 bits, slot index 1
    ///         (doubles) in the high 128.
    /// @custom:solar-inline always
    function refreshEffStatSlot(uint256 f, uint256 slot) internal pure {
        unchecked {
            uint256 side = slot >> 1;
            uint256 mon = f.activeAt(slot);
            uint256 sh = (slot & 1) << 7;
            uint256 w = f.word(FrameLib.W_EFFSTAT + side) & ~(((uint256(1) << 128) - 1) << sh);
            if (mon != FrameLib.EMPTY_SLOT) {
                w |= _foldAll(f, (side << 2) | mon) << sh;
            }
            f.setWordRaw(FrameLib.W_EFFSTAT + side, w);
        }
    }

    /// @custom:solar-inline always
    function _effStat(uint256 f, uint256 l, uint256 k) internal view returns (uint256) {
        unchecked {
            uint256 slot = f.slotOfLane(l);
            if (slot != FrameLib.NO_SLOT) {
                return FrameLib.effStatOf(f.word(FrameLib.W_EFFSTAT + (slot >> 1)) >> ((slot & 1) << 7), k);
            }
            f.ensureStatic(l);
            return FrameLib.effStatOf(_foldAll(f, l), k);
        }
    }

    /// @notice Boosted value of stat k for lane l (test and view helper; the base argument is unused).
    function foldStat(uint256 f, uint256 l, uint256 k, uint256) internal pure returns (uint256) {
        return FrameLib.effStatOf(_foldAll(f, l), k);
    }

    /// @notice StatBoostLib aggregation for all five stats of lane l in one pass over the sources:
    ///         base * prod(factor^count) / 100^(sum of counts), at least 1, capped at 24 bits (legacy
    ///         caps at int32 max; see PORTING.md, "Representational limits"). A burned
    ///         mon carries Burn's implied /50% attack factor, a frostbitten one Frostbite's /50%
    ///         special-attack factor (each exactly the legacy per-source boost it replaces),
    ///         unless clearAllStatBoosts dropped it (P1 DEBUFF_OFF bit).
    function _foldAll(uint256 f, uint256 l) internal pure returns (uint256 w) {
        uint256 s = f.word(FrameLib.W_STATIC_S + l);
        uint256 n = f.boostCount();
        if (n != 0) {
            uint256 tmp = f.word(FrameLib.W_TMP);
            if (tmp & SRC_LANES_VALID == 0) {
                uint256 lanes;
                for (uint256 j; j < n; ++j) {
                    lanes |= uint256(1) << ((f.boostAt(j) >> 16) & 0xF);
                }
                tmp = (tmp & ~(uint256(0xFF) << SRC_LANES_SHIFT)) | ((lanes & 0xFF) << SRC_LANES_SHIFT)
                    | SRC_LANES_VALID;
                f.setWordRaw(FrameLib.W_TMP, tmp);
            }
            if ((tmp >> (SRC_LANES_SHIFT + l)) & 1 == 0) {
                n = 0; // no source on this lane
            }
        }
        uint256 status = FrameLib.statusOf(f.lane(l));
        if ((f.word(FrameLib.W_P1) >> (FrameLib.DEBUFF_OFF_SHIFT + l)) & 1 != 0) {
            status = 0; // the implied debuff was cleared
        }
        bool burned = status == Cmd.BURN;
        bool frostbitten = status == Cmd.FROSTBITE;
        assembly ("memory-safe") {
            // Base stats: attack, defense, spAtk, spDef at 14 + 12k; speed at 64.
            let n0 := and(shr(14, s), 0xFFF)
            let n1 := and(shr(26, s), 0xFFF)
            let n2 := and(shr(38, s), 0xFFF)
            let n3 := and(shr(50, s), 0xFFF)
            let n4 := and(shr(64, s), 0xFFF)
            // One 24-bit lane per stat (FrameLib.EFFSTAT_BITS).
            w := or(or(n0, shl(24, n1)), or(or(shl(48, n2), shl(72, n3)), shl(96, n4)))
            if or(n, or(burned, frostbitten)) {
                // num_k accumulates base * prod(factor^count), t_k the summed counts.
                let t0 := 0
                let t1 := 0
                let t2 := 0
                let t3 := 0
                let t4 := 0
                if burned {
                    n0 := mul(n0, 50)
                    t0 := 1
                }
                if frostbitten {
                    n2 := mul(n2, 50)
                    t2 := 1
                }
                function fac(ln) -> fct {
                    let pct := shr(8, ln)
                    fct := add(100, pct)
                    if iszero(and(ln, 1)) {
                        fct := sub(100, pct)
                        if iszero(lt(pct, 100)) { fct := 1 }
                    }
                    fct := exp(fct, and(shr(1, ln), 0x7F))
                }
                let bw := add(f, 0x6a0) // W_BOOST * 32
                for { let j := 0 } lt(j, n) { j := add(j, 1) } {
                    let src := shr(shl(7, and(j, 1)), mload(add(bw, shl(5, shr(1, j)))))
                    if eq(and(shr(16, src), 0xF), l) {
                        let ln := and(shr(64, src), 0xFE)
                        if ln {
                            ln := and(shr(64, src), 0xFFFF)
                            n0 := mul(n0, fac(ln))
                            t0 := add(t0, and(shr(1, ln), 0x7F))
                        }
                        ln := and(shr(80, src), 0xFE)
                        if ln {
                            ln := and(shr(80, src), 0xFFFF)
                            n1 := mul(n1, fac(ln))
                            t1 := add(t1, and(shr(1, ln), 0x7F))
                        }
                        ln := and(shr(96, src), 0xFE)
                        if ln {
                            ln := and(shr(96, src), 0xFFFF)
                            n2 := mul(n2, fac(ln))
                            t2 := add(t2, and(shr(1, ln), 0x7F))
                        }
                        ln := and(shr(112, src), 0xFE)
                        if ln {
                            ln := and(shr(112, src), 0xFFFF)
                            n3 := mul(n3, fac(ln))
                            t3 := add(t3, and(shr(1, ln), 0x7F))
                        }
                        ln := and(shr(21, src), 0xFE)
                        if ln {
                            ln := and(shr(21, src), 0xFFFF)
                            n4 := mul(n4, fac(ln))
                            t4 := add(t4, and(shr(1, ln), 0x7F))
                        }
                    }
                }
                function fin(num, t) -> v {
                    let d := exp(100, t)
                    if iszero(d) { d := 1 }
                    v := div(num, d)
                    if gt(v, 0xFFFFFF) { v := 0xFFFFFF }
                    if iszero(v) { v := 1 }
                }
                if t0 { w := or(and(w, not(0xFFFFFF)), fin(n0, t0)) }
                if t1 { w := or(and(w, not(shl(24, 0xFFFFFF))), shl(24, fin(n1, t1))) }
                if t2 { w := or(and(w, not(shl(48, 0xFFFFFF))), shl(48, fin(n2, t2))) }
                if t3 { w := or(and(w, not(shl(72, 0xFFFFFF))), shl(72, fin(n3, t3))) }
                if t4 { w := or(and(w, not(shl(96, 0xFFFFFF))), shl(96, fin(n4, t4))) }
            }
        }
    }

    // =========================================================================================
    // Kit calls
    // =========================================================================================

    /// @notice CREATE3-style kit address: two keccaks from the kit id, no storage read.
    function kitAddress(uint256 kitId) internal view returns (address a) {
        unchecked {
            assembly ("memory-safe") {
                let m := mload(0x40)
                mstore(0x00, address())
                mstore8(0x0b, 0xff)
                mstore(0x20, kitId)
                mstore(0x40, PROXY_INITCODE_HASH)
                mstore(0x14, keccak256(0x0b, 0x55))
                mstore(0x40, m)
                mstore(0x00, 0xd694)
                mstore8(0x34, 0x01)
                a := and(keccak256(0x1e, 0x17), 0xffffffffffffffffffffffffffffffffffffffff)
            }
        }
    }

    /// @dev STATICCALLs the mechanic's kit with [CALL word | frame] (the word before the frame is
    ///      reserved for the CALL word). The return buffer is bump-allocated; callers release it
    ///      once its commands are applied (calls nest LIFO).
    /// @custom:solar-inline always
    function _invoke(uint256 f, uint256 mechId, uint256 callWord) internal view returns (uint256 hdr, uint256 out) {
        return _invokeLen(f, mechId, callWord, 2240);
    }

    /// @dev `len`: calldata bytes from the CALL word (2240 = CALL + frame; 2272 adds the extra word).
    /// @custom:solar-inline always
    function _invokeLen(uint256 f, uint256 mechId, uint256 callWord, uint256 len)
        internal
        view
        returns (uint256 hdr, uint256 out)
    {
        unchecked {
            address kit = _kit(f, mechId >> 6);
            bool ok;
            assembly ("memory-safe") {
                let base := sub(f, 0x20)
                mstore(base, callWord)
                out := mload(0x40)
                mstore(0x40, add(out, 0x100))
                // A kit always returns at least its header: a call to an address without code
                // "succeeds" with no data, so an unpublished kit must fail here, not read stale memory.
                // (Two statements: Yul evaluates arguments right to left.)
                ok := staticcall(gas(), kit, base, len, out, 0x100)
                ok := and(ok, gt(returndatasize(), 31))
                hdr := mload(out)
            }
            if (!ok) {
                revert KitCallFailed();
            }
        }
    }

    /// @dev Kit addresses, direct-mapped by kit id into the eight words after the frame: one
    ///      derivation per kit per transaction.
    /// @custom:solar-inline always
    function _kit(uint256 f, uint256 kitId) internal view returns (address a) {
        uint256 slot;
        assembly ("memory-safe") {
            slot := add(add(f, KIT_CACHE_OFFSET), shl(5, and(kitId, 31)))
            a := mload(slot)
        }
        if (a == address(0)) {
            a = kitAddress(kitId);
            assembly ("memory-safe") {
                mstore(slot, a)
            }
        }
    }

    /// @custom:solar-inline always
    function _release(uint256 out) internal pure {
        unchecked {
            assembly ("memory-safe") {
                mstore(0x40, out)
            }
        }
    }
}
