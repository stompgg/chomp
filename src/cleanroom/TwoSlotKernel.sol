// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {Cmd} from "./Cmd.sol";
import {FrameLib} from "./FrameLib.sol";
import {SinglesKernel as K} from "./SinglesKernel.sol";

/// @title TwoSlotKernel
/// @notice Clean-room doubles kernel (ARCHITECTURE.md section 6, 2-slot): the turn driver, priority
///         lock, greedy scheduler, slot actions, speed-ordered effect passes and the end-of-turn
///         forced-switch mask. Everything below the action (attacks, effects, commands, boosts,
///         switches) is the shared SinglesKernel code, which is slot-aware.
/// @dev Mirrors the legacy Engine's _runSlotTurn / _lockSlotPriorities / _applyOrderHooks /
///      _pickNextSlot / _handleSlotAction / _runSlotEffectPass / _computeSlotEndFlag, so the two agree
///      on state after every turn. Doubles: 4 mons per side, lane = side * 4 + mon, absolute slot =
///      side * 2 + slot index. The MOVES word holds one limb (move 8 | extra 16) per absolute slot.
library TwoSlotKernel {
    using FrameLib for uint256;

    uint256 internal constant SWITCH = 125;
    uint256 internal constant NO_OP = 126;
    uint256 internal constant SWITCH_PRIORITY = 6;
    uint256 internal constant NO_SLOT = 0xFF;
    uint256 internal constant NO_SUBJECT = 0xF;
    /// @dev Locked-priorities word: 4 x 32-bit priority lanes, then a 32-bit speed XOR lane per slot
    ///      (all ones for a slot an OnComputeOrder hook ranked slower-first).
    uint256 internal constant REVERSED_SPEED_SHIFT = 128;
    uint256 internal constant ORDER_EXEMPT_BIT = 49;
    uint256 internal constant ORDER_SLOWER_FIRST_BIT = 48;
    uint256 internal constant ORDER_PRIORITY_SHIFT = 32;

    error GameAlreadyOver();

    /// @notice Runs one 2-slot turn. `moves`: the MOVES word (limb per absolute slot at slot * 64).
    /// @return winnerPlusOne 0 while the game goes on, else winner side + 1.
    function turn(uint256 f, uint256 moves, uint256 turnRng) internal returns (uint256) {
        unchecked {
            if (f.winner() != 0) {
                revert GameAlreadyOver();
            }
            uint256 stored = f.storedFlag();
            uint256 tid = f.turnId();
            f.setWordRaw(FrameLib.W_MOVES, moves);
            if (stored != 2) {
                // Forced-switch turn: only the masked slots act, in absolute-slot order, no rng.
                f.setWordRaw(FrameLib.W_RNG, 0);
                for (uint256 s; s < 4; ++s) {
                    if (stored & (1 << s) != 0) {
                        _slotAction(f, s, true);
                        if (f.winner() != 0) {
                            return f.winner();
                        }
                    }
                }
            } else {
                f.setWordRaw(FrameLib.W_RNG, turnRng);
                if (_fullTurn(f, tid, turnRng)) {
                    return f.winner();
                }
            }
            f.setKoOccurred(false);
            K._maybeCompact(f);
            uint256 c = f.core();
            c = (c & ~((uint256(0xFFFF) << FrameLib.TURN_SHIFT) | (uint256(0xFF) << FrameLib.FLAG_SHIFT)))
                | ((tid + 1) << FrameLib.TURN_SHIFT) | (_endFlag(f) << FrameLib.FLAG_SHIFT);
            f.setCore(c);
            return 0;
        }
    }

    /// @return over True once a winner is locked.
    function _fullTurn(uint256 f, uint256 tid, uint256 turnRng) private returns (bool over) {
        unchecked {
            uint256 locked = _lockPriorities(f);
            if (_orderHooked(f)) {
                locked = _applyOrderHooks(f, locked);
            }
            if (K._globalListens(f, Cmd.STEP_ROUND_START)) {
                K._runEffects(f, FrameLib.TARGET_GLOBAL, Cmd.STEP_ROUND_START, NO_SUBJECT, 0);
                if (f.winner() != 0) {
                    return true;
                }
            }
            if (_slotEffectPass(f, turnRng, Cmd.STEP_ROUND_START)) {
                return true;
            }

            uint256 acted;
            uint256 order;
            uint256 numActed;
            // Legacy caches each slot's speed at the first pick and re-reads only slots whose active's
            // speed changed since (a switch alone does not refresh it).
            uint256 speeds;
            f.setWordRaw(FrameLib.W_TMP, f.word(FrameLib.W_TMP) & ~(uint256(0xF) << K.SPEED_DIRTY_SHIFT));
            for (uint256 pick; pick < 4; ++pick) {
                uint256 slot;
                (slot, speeds) = _pickNext(f, locked, acted, turnRng, pick, tid == 0, speeds);
                if (slot == NO_SLOT) {
                    break;
                }
                acted |= 1 << slot;
                f.setWordRaw(
                    FrameLib.W_MOVES, f.word(FrameLib.W_MOVES) | (uint256(1) << ((slot << 6) + FrameLib.ACTED_BIT))
                );
                order |= slot << (numActed << 3);
                ++numActed;
                _slotAction(f, slot, false);
                if (f.winner() != 0) {
                    return true;
                }
                // Actor AfterMove (own list if alive, then globals) and rest regen.
                uint256 side = slot >> 1;
                uint256 mon = f.activeAt(slot);
                uint256 l = (side << 2) | mon;
                bool alive = mon != FrameLib.EMPTY_SLOT && !FrameLib.isKo(f.lane(l));
                if (alive && K._laneListens(f, l, Cmd.STEP_AFTER_MOVE)) {
                    K._runEffects(f, l, Cmd.STEP_AFTER_MOVE, l, 0);
                }
                if (K._globalListens(f, Cmd.STEP_AFTER_MOVE)) {
                    K._runEffects(
                        f,
                        FrameLib.TARGET_GLOBAL,
                        Cmd.STEP_AFTER_MOVE,
                        mon == FrameLib.EMPTY_SLOT ? NO_SUBJECT : l,
                        0
                    );
                }
                if (f.winner() != 0) {
                    return true;
                }
                if (alive && f.moveLimb(slot) & 0xFF == NO_OP) {
                    uint256 now_ = f.activeAt(slot);
                    if (now_ != FrameLib.EMPTY_SLOT) {
                        K._regenLane(f, (side << 2) | now_);
                    }
                }
            }

            if (tid == 0) {
                // Abilities activate once every lead is in, in action order.
                for (uint256 k; k < numActed; ++k) {
                    uint256 s = (order >> (k << 3)) & 0xFF;
                    uint256 mon = f.activeAt(s);
                    uint256 l = ((s >> 1) << 2) | mon;
                    if (mon != FrameLib.EMPTY_SLOT && !FrameLib.isKo(f.lane(l))) {
                        K._activateAbility(f, l);
                    }
                }
                if (f.winner() != 0) {
                    return true;
                }
            }

            if (K._globalListens(f, Cmd.STEP_ROUND_END)) {
                K._runEffects(f, FrameLib.TARGET_GLOBAL, Cmd.STEP_ROUND_END, NO_SUBJECT, 0);
                if (f.winner() != 0) {
                    return true;
                }
            }
            if (_slotEffectPass(f, turnRng, Cmd.STEP_ROUND_END)) {
                return true;
            }
            for (uint256 s; s < 4; ++s) {
                uint256 mon = f.activeAt(s);
                uint256 l = ((s >> 1) << 2) | mon;
                if (mon != FrameLib.EMPTY_SLOT && !FrameLib.isKo(f.lane(l))) {
                    K._regenLane(f, l);
                }
            }
            return f.winner() != 0;
        }
    }

    // =========================================================================================
    // Order
    // =========================================================================================

    /// @dev Legacy _lockSlotPriorities: the submitted move's priority per slot; empty lanes lock
    ///      SWITCH_PRIORITY. Speed is read live at each pick.
    function _lockPriorities(uint256 f) private returns (uint256 locked) {
        unchecked {
            for (uint256 s; s < 4; ++s) {
                uint256 mon = f.activeAt(s);
                uint256 prio;
                if (mon == FrameLib.EMPTY_SLOT) {
                    prio = SWITCH_PRIORITY;
                } else {
                    uint256 limb = f.moveLimb(s);
                    prio = K._movePriorityAt(f, ((s >> 1) << 2) | mon, limb, (limb >> 20) & 0xF);
                }
                locked |= prio << (s << 5);
            }
        }
    }

    /// @custom:solar-inline always
    function _speed(uint256 f, uint256 slot) private pure returns (uint256) {
        unchecked {
            return FrameLib.effStatOf(f.word(FrameLib.W_EFFSTAT + (slot >> 1)) >> ((slot & 1) << 7), 4);
        }
    }

    function _orderHooked(uint256 f) private pure returns (bool) {
        unchecked {
            uint256 tmp = f.word(FrameLib.W_TMP);
            uint256 bit = uint256(1) << Cmd.STEP_COMPUTE_ORDER;
            if ((tmp >> K.GLOBAL_UNION_SHIFT) & bit != 0) {
                return true;
            }
            for (uint256 s; s < 4; ++s) {
                uint256 mon = f.activeAt(s);
                if (mon != FrameLib.EMPTY_SLOT && (tmp >> (K.UNION_SHIFT + 12 * (((s >> 1) << 2) | mon))) & bit != 0) {
                    return true;
                }
            }
            return false;
        }
    }

    /// @dev Legacy _applyOrderHooks over lock-time speeds: hooks on the global bucket, then on the
    ///      actives' buckets in slot order. Exempt lanes keep their locked priority; others take the
    ///      hooked priority (clamped below switch) and the slower-first flag.
    function _applyOrderHooks(uint256 f, uint256 locked) private returns (uint256 out) {
        unchecked {
            uint256 order;
            for (uint256 s; s < 4; ++s) {
                uint256 mon = f.activeAt(s);
                uint256 speed = mon == FrameLib.EMPTY_SLOT ? 0 : _speed(f, s);
                order |= K._orderLane((locked >> (s << 5)) & 0xFFFFFFFF, speed) << (s << 6);
            }
            uint256 hooked = K._runOrderHooks(f, FrameLib.TARGET_GLOBAL, order);
            for (uint256 s; s < 4; ++s) {
                uint256 mon = f.activeAt(s);
                if (mon != FrameLib.EMPTY_SLOT) {
                    hooked = K._runOrderHooks(f, ((s >> 1) << 2) | mon, hooked);
                }
            }
            for (uint256 s; s < 4; ++s) {
                uint256 prio = (locked >> (s << 5)) & 0xFFFFFFFF;
                if ((order >> ((s << 6) + ORDER_EXEMPT_BIT)) & 1 == 0) {
                    uint256 h = hooked >> (s << 6);
                    prio = (h >> ORDER_PRIORITY_SHIFT) & 0xFFFF;
                    if (prio >= SWITCH_PRIORITY) {
                        prio = SWITCH_PRIORITY - 1;
                    }
                    if ((h >> ORDER_SLOWER_FIRST_BIT) & 1 != 0) {
                        out |= uint256(0xFFFFFFFF) << (REVERSED_SPEED_SHIFT + (s << 5));
                    }
                }
                out |= prio << (s << 5);
            }
        }
    }

    /// @dev Legacy _pickNextSlot: the un-acted live slot with the highest (locked priority, cached speed,
    ///      per-pick jitter); empty lanes are candidates only on turn 0, KO'd actives never act. Speeds
    ///      (64-bit lane per slot) are read for every candidate at pick 0, later only for slots marked
    ///      speed-dirty since.
    /// @custom:solar-inline always
    function _pickNext(
        uint256 f,
        uint256 locked,
        uint256 acted,
        uint256 rng,
        uint256 pick,
        bool turnZero,
        uint256 cachedSpeeds
    ) private pure returns (uint256 best, uint256 speeds) {
        unchecked {
            best = NO_SLOT;
            speeds = cachedSpeeds;
            uint256 dirty = 0xF;
            if (pick != 0) {
                uint256 tmp = f.word(FrameLib.W_TMP);
                dirty = (tmp >> K.SPEED_DIRTY_SHIFT) & 0xF;
                if (dirty != 0) {
                    f.setWordRaw(FrameLib.W_TMP, tmp & ~(uint256(0xF) << K.SPEED_DIRTY_SHIFT));
                }
            }
            uint256 bestRank;
            uint256 h;
            assembly ("memory-safe") {
                mstore(0x00, rng)
                mstore(0x20, pick)
                h := keccak256(0x00, 0x40)
            }
            for (uint256 s; s < 4; ++s) {
                if (acted & (1 << s) != 0) {
                    continue;
                }
                uint256 mon = f.activeAt(s);
                uint256 speed;
                if (mon == FrameLib.EMPTY_SLOT) {
                    if (!turnZero) {
                        continue;
                    }
                } else {
                    if (FrameLib.isKo(f.lane(((s >> 1) << 2) | mon))) {
                        continue;
                    }
                    uint256 sh = s << 6;
                    if (dirty & (1 << s) != 0) {
                        speed = _speed(f, s);
                        if (locked > type(uint128).max) {
                            speed ^= uint32(locked >> (REVERSED_SPEED_SHIFT + (s << 5)));
                        }
                        speeds = (speeds & ~(uint256(type(uint64).max) << sh)) | (speed << sh);
                    } else {
                        speed = uint64(speeds >> sh);
                    }
                }
                uint256 rank =
                    (((locked >> (s << 5)) & 0xFFFFFFFF) << 128) | (speed << 64) | uint64(h >> (s << 6));
                if (best == NO_SLOT || rank > bestRank) {
                    best = s;
                    bestRank = rank;
                }
            }
        }
    }

    // =========================================================================================
    // Slot action
    // =========================================================================================

    /// @dev Legacy _handleSlotAction: coercion (turn-0 / KO'd -> switch), slot switch legality, rest,
    ///      or a move with the engine-level fizzle (stamina spent, dead or empty chosen target skips).
    /// @custom:solar-inline always
    function _slotAction(uint256 f, uint256 s, bool forced) private {
        unchecked {
            uint256 side = s >> 1;
            uint256 limb = f.moveLimb(s);
            uint256 idx = limb & 0xFF;
            uint256 extra = (limb >> 8) & 0xFFFF;
            uint256 mon = f.activeAt(s);
            uint256 l = (side << 2) | mon;
            if (mon == FrameLib.EMPTY_SLOT) {
                if (f.turnId() != 0) {
                    return;
                }
                idx = SWITCH;
            } else {
                uint256 ln = f.lane(l);
                if (ln & FrameLib.SKIP_BIT != 0) {
                    f.setLane(l, ln & ~FrameLib.SKIP_BIT);
                    if (!forced) {
                        return;
                    }
                }
                bool ko = FrameLib.isKo(ln);
                if (!forced && ko) {
                    return;
                }
                if ((f.turnId() == 0 || ko) && idx != SWITCH) {
                    idx = SWITCH;
                    extra = _firstLegal(f, s);
                }
            }
            if (idx == SWITCH) {
                uint256 target = extra & 0xFFF;
                bool mustFill = mon == FrameLib.EMPTY_SLOT || FrameLib.isKo(f.lane(l));
                if (mustFill && !K._legalSlotTarget(f, s, target)) {
                    target = _firstLegal(f, s);
                }
                if (!K._legalSlotTarget(f, s, target)) {
                    return;
                }
                if (f.turnId() != 0 && target == mon) {
                    return;
                }
                K._handleSwitch(f, s, target, mon);
            } else if (idx < 4) {
                _move(f, s, l, idx, extra);
            }
            // NO_OP (or an unknown index): nothing; the AfterMove regen pass handles rest.
        }
    }

    function _move(uint256 f, uint256 s, uint256 l, uint256 idx, uint256 extra) private {
        unchecked {
            uint256 rec = FrameLib.recordAt(f.staticM(l), idx);
            uint256 kind = FrameLib.recKind(rec);
            if (kind == FrameLib.KIND_EMPTY) {
                return;
            }
            uint256 targetBits = extra >> 12;
            uint256 cost = FrameLib.recStamina(rec);
            if (cost == FrameLib.DYNAMIC_STAMINA) {
                uint256 id = FrameLib.recId(rec);
                (uint256 hdr, uint256 out) = K._invoke(
                    f, id, Cmd.packCall(Cmd.HOOK_MOVE_STAMINA, id & 63, l, targetBits, extra & 0xFFF, 0, rec)
                );
                K._release(out);
                cost = Cmd.hdrInflight(hdr);
            }
            uint256 ln = f.lane(l);
            uint256 st = FrameLib.staminaOf(ln);
            if (st < cost) {
                return;
            }
            f.setLane(l, (ln & ~(uint256(0xF) << FrameLib.STAMINA_SHIFT)) | ((st - cost) << FrameLib.STAMINA_SHIFT));

            // Engine-level fizzle: a chosen target slot that is empty or KO'd skips the move (stamina
            // stays spent); in-lane attacks always need a chosen target.
            uint256 tSlot;
            if (targetBits != 0) {
                tSlot = _lowestSlot(targetBits);
                uint256 tMon = f.activeAt(tSlot);
                if (tMon == FrameLib.EMPTY_SLOT || FrameLib.isKo(f.lane(((tSlot >> 1) << 2) | tMon))) {
                    return;
                }
            } else if (kind == FrameLib.KIND_INLANE) {
                return;
            }

            // Odd slots fold their slot into the move's rng (legacy actionRng); effect hooks fired
            // during the action keep the turn rng.
            uint256 moveRng = s & 1 != 0 ? _actionRng(f.rng(), s) : f.rng();
            if (kind == FrameLib.KIND_INLANE) {
                K._attack(
                    f,
                    Cmd.attack(
                        l,
                        tSlot,
                        FrameLib.recPower(rec),
                        FrameLib.recAccuracy(rec),
                        10,
                        FrameLib.recType(rec),
                        FrameLib.recClass(rec),
                        5,
                        FrameLib.recId(rec),
                        FrameLib.recEffectChance(rec)
                    ),
                    moveRng,
                    rec
                );
            } else {
                K._runMoveResolverAt(f, l, rec, extra & 0xFFF, targetBits, moveRng);
            }
        }
    }

    /// @dev keccak256(abi.encode(rng, slot, "SLOT_ACTION")).
    function _actionRng(uint256 rng, uint256 slot) private pure returns (uint256 r) {
        assembly ("memory-safe") {
            let p := mload(0x40)
            mstore(p, rng)
            mstore(add(p, 0x20), slot)
            mstore(add(p, 0x40), 0x60)
            mstore(add(p, 0x60), 11)
            mstore(add(p, 0x80), shl(168, 0x534c4f545f414354494f4e)) // "SLOT_ACTION"
            r := keccak256(p, 0xa0)
        }
    }

    /// @custom:solar-inline always
    function _lowestSlot(uint256 bits) private pure returns (uint256) {
        unchecked {
            if (bits & 1 != 0) return 0;
            if (bits & 2 != 0) return 1;
            if (bits & 4 != 0) return 2;
            return 3;
        }
    }

    /// @dev Legacy _firstLegalSwitchTarget: lowest non-KO'd roster index not held by the ally slot
    ///      (0 when none).
    function _firstLegal(uint256 f, uint256 s) private pure returns (uint256) {
        (uint256 t,) = _firstLegalFound(f, s);
        return t;
    }

    function _firstLegalFound(uint256 f, uint256 s) private pure returns (uint256, bool) {
        unchecked {
            uint256 ally = f.activeAt(s ^ 1);
            uint256 base = (s >> 1) << 2;
            for (uint256 i; i < 4; ++i) {
                if (!FrameLib.isKo(f.lane(base | i)) && i != ally) {
                    return (i, true);
                }
            }
            return (0, false);
        }
    }

    // =========================================================================================
    // Effect passes and end flag
    // =========================================================================================

    /// @dev Legacy _runSlotEffectPass: per-slot RoundStart / RoundEnd lists in live speed order with a
    ///      fresh jitter per pick (seed ranges 16+ and 24+), skipping KO'd actives, stopping on game over.
    /// @return over True once a winner is locked.
    function _slotEffectPass(uint256 f, uint256 rng, uint256 step) private returns (bool over) {
        unchecked {
            uint256 pickBase = step == Cmd.STEP_ROUND_START ? 16 : 24;
            (uint256 candidates, uint256 listeners, uint256 speeds) = _scanPass(f, step);
            f.setWordRaw(FrameLib.W_TMP, f.word(FrameLib.W_TMP) & ~K.SCAN_DIRTY_BIT);
            if (listeners == 0) {
                return false;
            }
            uint256 done;
            uint256 pick;
            if (listeners & (listeners - 1) == 0) {
                // One listener: with the listener set fixed until a rescan, its place in the order
                // changes nothing, so it runs at once. Only if its effects dirty the scan does the
                // order matter, and then the picks up to it are replayed with the scan-time speeds.
                if (f.winner() != 0) {
                    return true;
                }
                uint256 one = _lowestSlot(listeners);
                uint256 l = ((one >> 1) << 2) | f.activeAt(one);
                K._runEffects(f, l, step, l, 0);
                if (f.word(FrameLib.W_TMP) & K.SCAN_DIRTY_BIT == 0) {
                    return f.winner() != 0;
                }
                uint256 remaining = candidates;
                while (true) {
                    uint256 best = _bestPick(rng, pickBase + pick, remaining, speeds);
                    remaining &= ~(uint256(1) << best);
                    done |= uint256(1) << best;
                    ++pick;
                    if (best == one) {
                        break;
                    }
                }
            }
            bool scanned = pick == 0;
            while (pick < 4) {
                // Legacy rescans live slots, speeds and listeners only after a switch, KO or active
                // speed change (_effectScanDirty); an effect gained or lost alone keeps the old scan.
                uint256 tmp = f.word(FrameLib.W_TMP);
                if (!scanned || tmp & K.SCAN_DIRTY_BIT != 0) {
                    f.setWordRaw(FrameLib.W_TMP, tmp & ~K.SCAN_DIRTY_BIT);
                    (candidates, listeners, speeds) = _scanPass(f, step);
                }
                scanned = true;
                uint256 remaining = candidates & ~done;
                if (listeners & remaining == 0) {
                    break; // no listener left to reach: the remaining picks run nothing
                }
                uint256 slot = NO_SLOT;
                while (pick < 4 && remaining != 0) {
                    uint256 best = _bestPick(rng, pickBase + pick, remaining, speeds);
                    uint256 bit = uint256(1) << best;
                    remaining &= ~bit;
                    done |= bit;
                    ++pick;
                    if (listeners & bit != 0) {
                        slot = best;
                        break;
                    }
                }
                if (slot == NO_SLOT) {
                    break;
                }
                if (f.winner() != 0) {
                    return true;
                }
                uint256 l = ((slot >> 1) << 2) | f.activeAt(slot);
                K._runEffects(f, l, step, l, 0);
            }
            return f.winner() != 0;
        }
    }

    /// @dev Live (non-empty, non-KO'd) slots, their speeds and which of them listen at `step`.
    function _scanPass(uint256 f, uint256 step)
        private
        view
        returns (uint256 candidates, uint256 listeners, uint256 speeds)
    {
        unchecked {
            for (uint256 s; s < 4; ++s) {
                uint256 mon = f.activeAt(s);
                if (mon == FrameLib.EMPTY_SLOT) {
                    continue;
                }
                uint256 l = ((s >> 1) << 2) | mon;
                if (!FrameLib.isKo(f.lane(l))) {
                    candidates |= 1 << s;
                    speeds |= _speed(f, s) << (s << 6);
                    if (K._laneListens(f, l, step)) {
                        listeners |= 1 << s;
                    }
                }
            }
        }
    }

    /// @dev One effect-pass pick: the remaining slot with the highest (speed, jitter), jitter from
    ///      keccak(rng, seed); a strict compare keeps the lower slot on an exact tie.
    function _bestPick(uint256 rng, uint256 seed, uint256 remaining, uint256 speeds)
        private
        pure
        returns (uint256 best)
    {
        unchecked {
            uint256 h;
            assembly ("memory-safe") {
                mstore(0x00, rng)
                mstore(0x20, seed)
                h := keccak256(0x00, 0x40)
            }
            best = NO_SLOT;
            uint256 bestRank;
            for (uint256 s; s < 4; ++s) {
                if (remaining & (1 << s) != 0) {
                    uint256 rank = (uint256(uint64(speeds >> (s << 6))) << 64) | uint64(h >> (s << 6));
                    if (best == NO_SLOT || rank > bestRank) {
                        best = s;
                        bestRank = rank;
                    }
                }
            }
        }
    }

    /// @dev Legacy _computeSlotEndFlag: bit per slot whose active is KO'd and has a legal replacement;
    ///      none -> 2 (full turn).
    function _endFlag(uint256 f) private pure returns (uint256) {
        unchecked {
            uint256 mask;
            for (uint256 s; s < 4; ++s) {
                uint256 mon = f.activeAt(s);
                if (mon != FrameLib.EMPTY_SLOT && FrameLib.isKo(f.lane(((s >> 1) << 2) | mon))) {
                    (, bool found) = _firstLegalFound(f, s);
                    if (found) {
                        mask |= 1 << s;
                    }
                }
            }
            return mask == 0 ? 2 : (0x80 | mask);
        }
    }
}
