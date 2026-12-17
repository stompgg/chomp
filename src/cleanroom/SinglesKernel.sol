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
    uint256 private constant UNION_SHIFT = 16;
    uint256 private constant GLOBAL_UNION_SHIFT = 112;
    uint256 private constant LEN_SHIFT = 128;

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
                flag = _handleMove(f, prio, flag);
                flag = _afterMovePhase(f, prio, flag);
                flag = _handleMove(f, other, flag);
                if (tid == 0) {
                    _activateAbility(f, prio);
                    _activateAbility(f, other);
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

    function _priorityPlayer(uint256 f, uint256 p0Limb, uint256 p1Limb, uint256 turnRng) private returns (uint256) {
        unchecked {
            uint256 p0 = _movePriority(f, 0, p0Limb);
            uint256 p1 = _movePriority(f, 1, p1Limb);
            if (p0 != p1) {
                return p0 > p1 ? 0 : 1;
            }
            uint256 s0 = FrameLib.effStatOf(f.word(FrameLib.W_EFFSTAT), 4);
            uint256 s1 = FrameLib.effStatOf(f.word(FrameLib.W_EFFSTAT + 1), 4);
            if (s0 != s1) {
                return s0 > s1 ? 0 : 1;
            }
            return turnRng % 2;
        }
    }

    function _movePriority(uint256 f, uint256 side, uint256 limb) private returns (uint256) {
        unchecked {
            uint256 idx = limb & 0xFF;
            if (idx == SWITCH) {
                return SWITCH_PRIORITY;
            }
            if (idx >= 4) {
                return DEFAULT_PRIORITY; // rest, or an out-of-lane index
            }
            uint256 l = (side << 2) | f.active(side);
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
                Cmd.packCall(Cmd.HOOK_MOVE_ORDER, id & 63, l, _impliedTarget(side), (limb >> 8) & 0xFFF, 0, rec);
            (uint256 hdr, uint256 out) = _invoke(f, id, call);
            _release(out);
            return Cmd.hdrInflight(hdr) & 0xF;
        }
    }

    /// @custom:solar-inline always
    function _impliedTarget(uint256 side) private pure returns (uint256) {
        unchecked {
            return uint256(1) << ((1 - side) << 1);
        }
    }

    // =========================================================================================
    // Moves and switches
    // =========================================================================================

    function _handleMove(uint256 f, uint256 side, uint256 prevFlag) private returns (uint256 flag) {
        unchecked {
            flag = prevFlag;
            uint256 limb = f.moveLimb(side << 1);
            uint256 idx = limb & 0xFF;
            uint256 extra = (limb >> 8) & 0xFFFF;
            uint256 mon = f.active(side);
            uint256 l = (side << 2) | mon;
            uint256 ln = f.lane(l);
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
                _handleSwitch(f, side, target, mon);
            } else if (idx < 4) {
                uint256 rec = FrameLib.recordAt(f.staticM(l), idx);
                uint256 kind = FrameLib.recKind(rec);
                if (kind == FrameLib.KIND_EMPTY) {
                    return flag;
                }
                uint256 cost = FrameLib.recStamina(rec);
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
                        )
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

    function _runMoveResolver(uint256 f, uint256 l, uint256 rec, uint256 payload) private {
        unchecked {
            uint256 id = FrameLib.recId(rec);
            if (FrameLib.recParams(rec) & FrameLib.CAP_ALL_STATICS != 0) {
                for (uint256 i; i < 8; ++i) {
                    f.ensureStatic(i);
                }
            }
            uint256 call = Cmd.packCall(Cmd.HOOK_MOVE, id & 63, l, _impliedTarget(l >> 2), payload, 0, rec);
            while (true) {
                (uint256 hdr, uint256 out) = _invoke(f, id, call);
                uint256 result = _applyCommands(f, out, Cmd.hdrCount(hdr), id);
                _release(out);
                uint256 cont = Cmd.hdrContinuation(hdr);
                if (cont == 0) {
                    break;
                }
                call = Cmd.withContinuation(call, cont, result);
            }
        }
    }

    function _firstNonKo(uint256 f, uint256 side) private pure returns (uint256) {
        unchecked {
            for (uint256 i; i < 4; ++i) {
                if (!FrameLib.isKo(f.lane((side << 2) | i))) {
                    return i;
                }
            }
            return 0;
        }
    }

    function _handleSwitch(uint256 f, uint256 side, uint256 newMon, uint256 curMon) private {
        unchecked {
            uint256 curLane = (side << 2) | curMon;
            if (!FrameLib.isKo(f.lane(curLane))) {
                if (_laneListens(f, curLane, Cmd.STEP_SWITCH_OUT)) {
                    _runEffects(f, curLane, Cmd.STEP_SWITCH_OUT, curLane, 0);
                }
                // Temp boost expiry, after the switch-out pass (it observes the boosted stats).
                _expireTempBoosts(f, curLane);
                if (_hasGlobal(f)) {
                    _runEffects(f, FrameLib.TARGET_GLOBAL, Cmd.STEP_SWITCH_OUT, curLane, 0);
                }
            }
            f.setActive(side, newMon);
            uint256 newLane = (side << 2) | newMon;
            f.ensureStatic(newLane);
            ensureBucket(f, newLane);
            refreshEffStat(f, side);
            if (_laneListens(f, newLane, Cmd.STEP_SWITCH_IN)) {
                _runEffects(f, newLane, Cmd.STEP_SWITCH_IN, newLane, 0);
            }
            if (_hasGlobal(f)) {
                _runEffects(f, FrameLib.TARGET_GLOBAL, Cmd.STEP_SWITCH_IN, newLane, 0);
            }
            if (f.turnId() != 0 && !FrameLib.isKo(f.lane(newLane))) {
                _activateAbility(f, side);
            }
        }
    }

    /// @dev A move-driven switch (SWITCH command): the legacy singles path validates, switches,
    ///      then rewrites the STORED switch flag from a fresh KO check.
    function _switchFromCommand(uint256 f, uint256 side, uint256 mon) private {
        unchecked {
            uint256 cur = f.active(side);
            if (mon >= 4 || FrameLib.isKo(f.lane((side << 2) | mon))) {
                return;
            }
            if (f.turnId() != 0 && mon == cur) {
                return;
            }
            _handleSwitch(f, side, mon, cur);
            if (f.winner() != 0) {
                return;
            }
            f.setStoredFlag(_checkKo(f, side));
        }
    }

    function _activateAbility(uint256 f, uint256 side) private {
        unchecked {
            uint256 l = (side << 2) | f.active(side);
            uint256 rec = FrameLib.abilityOf(f.staticS(l));
            uint256 kind = FrameLib.recKind(rec);
            uint256 id = FrameLib.recId(rec);
            if (kind == 0) {
                // Self-registering mon-local effect: no call, steps come from the record's params.
                if (_find(f, id, l) == NOT_FOUND) {
                    _addEffect(f, id, FrameLib.recParams(rec), l, 0, false);
                }
            } else if (kind == 1) {
                uint256 call = Cmd.packCall(Cmd.HOOK_ABILITY, id & 63, l, _impliedTarget(side), 0, 0, rec);
                (uint256 hdr, uint256 out) = _invoke(f, id, call);
                _applyCommands(f, out, Cmd.hdrCount(hdr), id);
                _release(out);
            }
        }
    }

    // =========================================================================================
    // KO and winner
    // =========================================================================================

    /// @custom:solar-inline always
    function _checkKo(uint256 f, uint256 prio) private pure returns (uint256) {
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

    function _checkWinner(uint256 f, uint256 side) private pure {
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

    function _roundPhase(uint256 f, uint256 prio, uint256 other, uint256 step, uint256 flag) private returns (uint256) {
        unchecked {
            if (_hasGlobal(f)) {
                flag = _handleEffects(f, 2, true, step, flag);
            }
            flag = _handleEffects(f, prio, false, step, flag);
            flag = _handleEffects(f, other, false, step, flag);
            return flag;
        }
    }

    function _afterMovePhase(uint256 f, uint256 side, uint256 flag) private returns (uint256) {
        unchecked {
            flag = _handleEffects(f, side, false, Cmd.STEP_AFTER_MOVE, flag);
            if (_hasGlobal(f)) {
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
    function _handleEffects(uint256 f, uint256 player, bool global, uint256 step, uint256 flag)
        private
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
    function _runEffects(uint256 f, uint256 target, uint256 step, uint256 subject, uint256 prior) private {
        unchecked {
            uint256 b = FrameLib.bucketOf(target);
            ensureBucket(f, b);
            // Tombstones carry the spare step bit 27, which the mask requires to be clear.
            uint256 bit = uint256(1) << (16 + step);
            uint256 mask = (uint256(1) << 27) | bit;
            uint256 base = b * FrameLib.BUCKET_SLOTS;
            uint256 end = base + _len(f, b);
            uint256 i = _scan(f, base, end, mask, bit);
            while (i < end) {
                _dispatchEffect(f, i, f.effectAt(i), step, subject, prior);
                end = base + _len(f, b);
                i = _scan(f, i + 1, end, mask, bit);
            }
        }
    }

    /// @dev First index in [i, n) whose instance satisfies inst & mask == want, else n. Word-parallel:
    ///      mask and want only use bits below 33 of a lane, so adding 2^63 - 1 to each masked lane of
    ///      (word xor want) sets that lane's top bit unless the lane matched, with no carry across lanes.
    function _scan(uint256 f, uint256 i, uint256 n, uint256 mask, uint256 want) private pure returns (uint256 r) {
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
    function _len(uint256 f, uint256 b) private pure returns (uint256) {
        unchecked {
            return (f.word(FrameLib.W_TMP) >> (LEN_SHIFT + (b << 2))) & 0xF;
        }
    }

    /// @dev Sets a bucket's length and, when its word count changes, the stored count in P1.
    function _setLen(uint256 f, uint256 b, uint256 len) private pure {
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

    function _dispatchEffect(uint256 f, uint256 i, uint256 inst, uint256 step, uint256 subject, uint256 prior) private {
        unchecked {
            uint256 id = FrameLib.instId(inst);
            if (id < 64) {
                _builtinHook(f, inst, step);
                return;
            }
            uint256 call = Cmd.packCall(Cmd.HOOK_STEP_BASE + step, id & 63, subject, 0, 0, FrameLib.instData(inst), 0)
                | ((prior & 0xFFFFFFFF) << 131);
            (uint256 hdr, uint256 out) = _invoke(f, id, call);
            _applyCommands(f, out, Cmd.hdrCount(hdr), id);
            _release(out);
            if (step == Cmd.STEP_ON_REMOVE) {
                return;
            }
            if (Cmd.hdrRemove(hdr)) {
                _removeEffectAt(f, i);
            } else if (Cmd.hdrHasData(hdr)) {
                _setEffectData(f, i, Cmd.hdrData(hdr));
            }
        }
    }

    /// @dev Kit 0: Burn (status class 1). RoundEnd deals maxHp / 16, 8, 4 by degree; OnRemove drops
    ///      its attack debuff. Max HP comes from the frame (no apply-time snapshot).
    function _builtinHook(uint256 f, uint256 inst, uint256 step) private {
        unchecked {
            uint256 id = FrameLib.instId(inst);
            uint256 l = FrameLib.instTarget(inst);
            if (id == Cmd.BURN) {
                if (step == Cmd.STEP_ROUND_END) {
                    uint256 degree = FrameLib.instData(inst) & 0x3;
                    uint256 denom = degree == 3 ? 4 : (degree == 2 ? 8 : 16);
                    _dealDamage(f, l, FrameLib.maxHpOf(f.staticS(l)) / denom);
                }
                return;
            }
            revert Unsupported(id);
        }
    }

    // =========================================================================================
    // Effect list
    // =========================================================================================

    function _find(uint256 f, uint256 id, uint256 target) private view returns (uint256) {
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
    function _setEffectData(uint256 f, uint256 i, uint256 data) private pure {
        unchecked {
            uint256 inst = f.effectAt(i);
            uint256 updated = (inst & ~(FrameLib.DATA_MASK << FrameLib.DATA_SHIFT))
                | ((data & FrameLib.DATA_MASK) << FrameLib.DATA_SHIFT);
            if (updated != inst) {
                f.setEffectAt(i, updated);
            }
        }
    }

    function _append(uint256 f, uint256 inst) private view {
        unchecked {
            uint256 b = FrameLib.bucketOf((inst >> 28) & 0x1F);
            ensureBucket(f, b);
            uint256 len = _len(f, b);
            if (len >= FrameLib.BUCKET_SLOTS) {
                revert TooManyEffects();
            }
            f.setEffectAt(b * FrameLib.BUCKET_SLOTS + len, inst);
            _setLen(f, b, len + 1);
            f.setWordRaw(FrameLib.W_TMP, f.word(FrameLib.W_TMP) | _unionBits(b, inst));
        }
    }

    function _addEffect(uint256 f, uint256 id, uint256 steps, uint256 target, uint256 data, bool upsert) private {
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
                revert Unsupported(steps);
            }
            _append(f, FrameLib.packInstance(id, steps, target, data));
        }
    }

    /// @dev Exclusive statuses: a different status blocks; the same class re-applies (Burn
    ///      escalates its degree, capped at 3); a free lane applies.
    function _addStatus(uint256 f, uint256 cls, uint256 l) private {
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
            if (cls != Cmd.BURN) {
                revert Unsupported(cls);
            }
            // Burn's attack debuff (one /50% factor) is implied by the status nibble in the stat fold,
            // exactly as the legacy per-source boost it replaces: added on apply, gone on removal.
            _append(f, FrameLib.packInstance(Cmd.BURN, 1 << Cmd.STEP_ROUND_END, l, 1));
            ln = f.lane(l);
            f.setLane(l, (ln & ~(uint256(0xF) << FrameLib.STATUS_SHIFT)) | (cls << FrameLib.STATUS_SHIFT));
            _refreshIfActive(f, l);
        }
    }

    function _removeEffectAt(uint256 f, uint256 i) private {
        unchecked {
            uint256 inst = f.effectAt(i);
            uint256 id = FrameLib.instId(inst);
            if (id == 0) {
                return;
            }
            uint256 target = FrameLib.instTarget(inst);
            if (id < 16 && target < 16) {
                uint256 ln = f.lane(target);
                f.setLane(target, ln & ~(uint256(0xF) << FrameLib.STATUS_SHIFT));
                _refreshIfActive(f, target);
            }
            if ((FrameLib.instSteps(inst) >> Cmd.STEP_ON_REMOVE) & 1 != 0) {
                _dispatchEffect(f, i, inst, Cmd.STEP_ON_REMOVE, target < 16 ? target : NO_SUBJECT, 0);
            }
            // Tombstone: clear only the id and set the spare step bit, so a stored EFFECT word never
            // returns to zero (the PvP shell keeps its writes nonzero-to-nonzero).
            f.setEffectAt(i, (inst & ~uint256(0xFFFF)) | (uint256(1) << 27));
            uint256 b = i / FrameLib.BUCKET_SLOTS;
            uint256 base = b * FrameLib.BUCKET_SLOTS;
            uint256 len = _len(f, b);
            while (len > 0 && FrameLib.instId(f.effectAt(base + len - 1)) == 0) {
                --len;
            }
            _setLen(f, b, len);
            rebuildBucket(f, b);
        }
    }

    function _statusClear(uint256 f, uint256 l, uint256 expected) private {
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
        }
    }

    /// @notice Recomputes a bucket's length and step union from its words. Run when a bucket is loaded
    ///         and after a removal.
    function rebuildBucket(uint256 f, uint256 b) internal pure {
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

    /// @dev TMP union bits contributed by one instance of bucket b (none for a tombstone or a marker).
    /// @custom:solar-inline always
    function _unionBits(uint256 b, uint256 inst) private pure returns (uint256) {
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

    /// @custom:solar-inline always
    function _laneListens(uint256 f, uint256 l, uint256 step) private pure returns (bool) {
        unchecked {
            return (f.word(FrameLib.W_TMP) >> (UNION_SHIFT + 12 * l + step)) & 1 != 0;
        }
    }

    /// @custom:solar-inline always
    function _hasGlobal(uint256 f) private pure returns (bool) {
        // Any global instance with a lifecycle step (side markers have none and never run).
        return (f.word(FrameLib.W_TMP) >> GLOBAL_UNION_SHIFT) & 0xFFF != 0;
    }

    // =========================================================================================
    // Commands
    // =========================================================================================

    /// @return result Damage of the last ATTACK (the continuation's prior result).
    function _applyCommands(uint256 f, uint256 out, uint256 n, uint256 issuer) private returns (uint256 result) {
        unchecked {
            for (uint256 i; i < n; ++i) {
                uint256 cmd;
                assembly ("memory-safe") {
                    cmd := mload(add(out, shl(5, add(i, 1))))
                }
                uint256 op = cmd & 0xFF;
                if (op == Cmd.OP_ATTACK) {
                    result = _attack(f, cmd);
                } else if (op == Cmd.OP_DAMAGE) {
                    _dealDamage(f, (cmd >> 8) & 0xF, (cmd >> 16) & 0xFFFFFFFF);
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
                } else if (op == Cmd.OP_SWITCH) {
                    _switchFromCommand(f, (cmd >> 8) & 1, (cmd >> 12) & 0xF);
                } else {
                    revert Unsupported(op);
                }
            }
        }
    }

    // =========================================================================================
    // Damage
    // =========================================================================================

    function _attack(uint256 f, uint256 cmd) private returns (uint256 dmg) {
        unchecked {
            uint256 defSide = ((cmd >> 12) & 7) >> 1;
            uint256 defLane = (defSide << 2) | f.active(defSide);
            uint256 power = (cmd >> 16) & 0xFFFF;
            uint256 attackerSide = ((cmd >> 8) & 0xF) >> 2;
            uint256 r = f.rng();
            if (power > 0) {
                uint256 h;
                assembly ("memory-safe") {
                    mstore(0x00, r)
                    mstore(0x20, attackerSide)
                    h := keccak256(0x00, 0x40)
                }
                uint256 acc = (cmd >> 32) & 0xFF;
                if (acc < 100 && uint64(h) % 100 >= acc) {
                    return 0;
                }
                bool landed;
                (dmg, landed) = _damage(f, cmd, defLane, power, h);
                if (dmg > 0 && landed) {
                    _dealDamage(f, defLane, dmg);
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
        private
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

    function _dealDamage(uint256 f, uint256 l, uint256 dmg) private {
        unchecked {
            if (f.winner() != 0) {
                return;
            }
            uint256 ln = f.lane(l);
            if (FrameLib.isKo(ln)) {
                return;
            }
            if (_laneListens(f, l, Cmd.STEP_PRE_DAMAGE)) {
                revert Unsupported(Cmd.STEP_PRE_DAMAGE);
            }
            if (dmg == 0) {
                return;
            }
            uint256 lost = FrameLib.hpLost(ln) + dmg;
            if (lost > FrameLib.HP_MASK) {
                lost = FrameLib.HP_MASK;
            }
            ln = (ln & ~FrameLib.HP_MASK) | lost;
            uint256 side = l >> 2;
            if (lost >= FrameLib.maxHpOf(f.staticS(l))) {
                f.setLane(l, ln | FrameLib.KO_BIT);
                f.setKoOccurred(true);
                _checkWinner(f, side);
            } else {
                f.setLane(l, ln);
            }
            if (_laneListens(f, l, Cmd.STEP_AFTER_DAMAGE)) {
                uint256 activeLane = (side << 2) | f.active(side);
                _runEffects(f, activeLane, Cmd.STEP_AFTER_DAMAGE, activeLane, dmg);
            }
        }
    }

    /// @dev Heal / drain without KO logic (legacy updateMonState(Hp)). Overheal clamps at full HP:
    ///      divergence 2 of ARCHITECTURE.md section 14.
    function _hpDelta(uint256 f, uint256 l, int256 amount) private {
        unchecked {
            uint256 ln = f.lane(l);
            int256 lost = int256(FrameLib.hpLost(ln)) - amount;
            if (lost < 0) {
                lost = 0;
            } else if (lost > int256(FrameLib.HP_MASK)) {
                lost = int256(FrameLib.HP_MASK);
            }
            f.setLane(l, (ln & ~FrameLib.HP_MASK) | uint256(lost));
            _updateStateHook(f, l);
        }
    }

    function _staminaDelta(uint256 f, uint256 l, int256 delta) private {
        unchecked {
            uint256 ln = f.lane(l);
            int256 st = int256(FrameLib.staminaOf(ln)) + delta;
            if (st < 0) {
                st = 0;
            } else if (st > 15) {
                st = 15;
            }
            f.setLane(l, (ln & ~(uint256(0xF) << FrameLib.STAMINA_SHIFT)) | (uint256(st) << FrameLib.STAMINA_SHIFT));
            _updateStateHook(f, l);
        }
    }

    function _regen(uint256 f, uint256 side) private {
        unchecked {
            uint256 l = (side << 2) | f.active(side);
            uint256 ln = f.lane(l);
            uint256 st = FrameLib.staminaOf(ln);
            if (st >= FrameLib.baseStaminaOf(f.staticS(l))) {
                return;
            }
            f.setLane(l, ln + (uint256(1) << FrameLib.STAMINA_SHIFT));
            _updateStateHook(f, l);
        }
    }

    function _updateStateHook(uint256 f, uint256 l) private {
        unchecked {
            if (_laneListens(f, l, Cmd.STEP_UPDATE_STATE)) {
                uint256 side = l >> 2;
                uint256 activeLane = (side << 2) | f.active(side);
                _runEffects(f, activeLane, Cmd.STEP_UPDATE_STATE, l, 0);
            }
        }
    }

    // =========================================================================================
    // Stat boosts (StatBoostLib semantics, keyed by mechanic id)
    // Source (128 bits): id 16 | lane 4 @16 | perm @20 | speed lane 16 @21 | atk, def, spAtk, spDef @64
    // =========================================================================================

    /// @custom:solar-inline always
    function _statLaneShift(uint256 k) private pure returns (uint256) {
        unchecked {
            return k == 4 ? 21 : 64 + (k << 4);
        }
    }

    function _boostAdd(uint256 f, uint256 l, bool perm, uint256 lanes, uint256 issuer) private {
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
            _refreshIfActive(f, l);
        }
    }

    function _boostRemove(uint256 f, uint256 l, bool perm, uint256 issuer) private {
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
                _refreshIfActive(f, l);
                return;
            }
        }
    }

    function _expireTempBoosts(uint256 f, uint256 l) private {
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
                _refreshIfActive(f, l);
            }
        }
    }

    /// @custom:solar-inline always
    function _refreshIfActive(uint256 f, uint256 l) private view {
        unchecked {
            uint256 side = l >> 2;
            if (f.active(side) == (l & 3)) {
                refreshEffStat(f, side);
            }
        }
    }

    /// @notice Folds the active mon's base stats and boost sources into its EFFSTAT word.
    function refreshEffStat(uint256 f, uint256 side) internal pure {
        uint256 l = (side << 2) | f.active(side);
        f.setWordRaw(FrameLib.W_EFFSTAT + side, _foldAll(f, l));
    }

    /// @custom:solar-inline always
    function _effStat(uint256 f, uint256 l, uint256 k) private view returns (uint256) {
        unchecked {
            uint256 side = l >> 2;
            if (f.active(side) == (l & 3)) {
                return FrameLib.effStatOf(f.word(FrameLib.W_EFFSTAT + side), k);
            }
            f.ensureStatic(l);
            return (_foldAll(f, l) >> (k << 4)) & 0xFFFF;
        }
    }

    /// @notice Boosted value of stat k for lane l (test and view helper; the base argument is unused).
    function foldStat(uint256 f, uint256 l, uint256 k, uint256) internal pure returns (uint256) {
        return (_foldAll(f, l) >> (k << 4)) & 0xFFFF;
    }

    /// @notice StatBoostLib aggregation for all five stats of lane l in one pass over the sources:
    ///         base * prod(factor^count) / 100^(sum of counts), at least 1, capped at 16 bits. A burned
    ///         mon carries Burn's implied /50% attack factor.
    function _foldAll(uint256 f, uint256 l) private pure returns (uint256 w) {
        uint256 s = f.word(FrameLib.W_STATIC_S + l);
        uint256 n = f.boostCount();
        bool burned = FrameLib.statusOf(f.lane(l)) == Cmd.BURN;
        assembly ("memory-safe") {
            // Base stats: attack, defense, spAtk, spDef at 14 + 12k; speed at 64.
            w := or(
                or(and(shr(14, s), 0xFFF), shl(16, and(shr(26, s), 0xFFF))),
                or(
                    or(shl(32, and(shr(38, s), 0xFFF)), shl(48, and(shr(50, s), 0xFFF))),
                    shl(64, and(shr(64, s), 0xFFF))
                )
            )
            if or(n, burned) {
                // Scratch accumulators past the free pointer, initialised on first touch:
                // num_k at sc + 32k, total_k at sc + 160 + 32k; `touched` has bit k once stat k is.
                let sc := mload(0x40)
                let touched := 0
                if burned {
                    mstore(sc, mul(and(w, 0xFFFF), 50))
                    mstore(add(sc, 0xa0), 1)
                    touched := 1
                }
                let bw := add(f, 0x6a0) // W_BOOST * 32
                for { let j := 0 } lt(j, n) { j := add(j, 1) } {
                    let src := shr(shl(7, and(j, 1)), mload(add(bw, shl(5, shr(1, j)))))
                    if eq(and(shr(16, src), 0xF), l) {
                        for { let k := 0 } lt(k, 5) { k := add(k, 1) } {
                            let sh := add(64, shl(4, k))
                            if eq(k, 4) { sh := 21 }
                            let ln := and(shr(sh, src), 0xFFFF)
                            let cnt := and(shr(1, ln), 0x7F)
                            if cnt {
                                let pct := shr(8, ln)
                                let factor := add(100, pct)
                                if iszero(and(ln, 1)) {
                                    factor := sub(100, pct)
                                    if iszero(lt(pct, 100)) { factor := 1 }
                                }
                                let np := add(sc, shl(5, k))
                                let tp := add(np, 0xa0)
                                if iszero(and(shr(k, touched), 1)) {
                                    mstore(np, and(shr(shl(4, k), w), 0xFFFF))
                                    mstore(tp, 0)
                                    touched := or(touched, shl(k, 1))
                                }
                                mstore(np, mul(mload(np), exp(factor, cnt)))
                                mstore(tp, add(mload(tp), cnt))
                            }
                        }
                    }
                }
                for { let k := 0 } lt(k, 5) { k := add(k, 1) } {
                    let total := 0
                    if and(shr(k, touched), 1) { total := mload(add(sc, add(0xa0, shl(5, k)))) }
                    if total {
                        let d := exp(100, total)
                        if iszero(d) { d := 1 }
                        let v := div(mload(add(sc, shl(5, k))), d)
                        if gt(v, 0xFFFF) { v := 0xFFFF }
                        if iszero(v) { v := 1 }
                        let sh := shl(4, k)
                        w := or(and(w, not(shl(sh, 0xFFFF))), shl(sh, v))
                    }
                }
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
    function _invoke(uint256 f, uint256 mechId, uint256 callWord) private view returns (uint256 hdr, uint256 out) {
        unchecked {
            address kit = _kit(f, mechId >> 6);
            bool ok;
            assembly ("memory-safe") {
                let base := sub(f, 0x20)
                mstore(base, callWord)
                out := mload(0x40)
                mstore(0x40, add(out, 0x100))
                ok := staticcall(gas(), kit, base, 1984, out, 0x100)
                hdr := mload(out)
            }
            if (!ok) {
                revert KitCallFailed();
            }
        }
    }

    /// @dev Kit addresses, direct-mapped by kit id into the eight words after the frame: one
    ///      derivation per kit per transaction.
    function _kit(uint256 f, uint256 kitId) private view returns (address a) {
        uint256 slot;
        uint256 e;
        assembly ("memory-safe") {
            slot := add(add(f, 1952), shl(5, and(kitId, 7)))
            e := mload(slot)
        }
        if (e >> 160 == kitId + 1) {
            return address(uint160(e));
        }
        a = kitAddress(kitId);
        assembly ("memory-safe") {
            mstore(slot, or(shl(160, add(kitId, 1)), a))
        }
    }

    function _release(uint256 out) private pure {
        unchecked {
            assembly ("memory-safe") {
                mstore(0x40, out)
            }
        }
    }
}
