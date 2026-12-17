// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {
    DEFAULT_CRIT_RATE,
    DEFAULT_VOL,
    NO_OP_MOVE_INDEX,
    SWITCH_MOVE_INDEX,
    SWITCH_PRIORITY
} from "../../Constants.sol";
import {MoveClass, Type} from "../../Enums.sol";
import {TargetLib} from "../../lib/TargetLib.sol";
import {Cmd} from "../Cmd.sol";
import {FrameLib} from "../FrameLib.sol";
import {KitBase} from "./KitBase.sol";
import {KitIds} from "./KitIds.sol";

/// @notice Rubikid: Color Launch (a deployed StandardAttack), Time Flip (a global OnComputeOrder +
///         RoundEnd effect, one id with the move), Preordain (attack, then a continuation that pays out a
///         correct call; its once-per-switch-in marker is its own id) and Alchemize. Brain Scramble is
///         an in-lane attack.
contract RubikidKit is KitBase {
    uint256 private constant TIME_FLIP_DURATION = 4;
    uint256 private constant PREORDAIN_POWER = 30;
    uint256 private constant DEBUFF_PERCENT = 25;

    uint256 private constant CALL_MOVE = 0;
    uint256 private constant CALL_SWAP = 1;
    uint256 private constant CALL_REST = 2;
    /// @dev Preordain continuations: 1 + actual * 4 + defender mon (1..12) pays out a correct call;
    ///      REST_DONE re-reads the attacker after the stamina steal.
    uint256 private constant REST_DONE = 13;

    function _resolve(uint256 c) internal pure override returns (Out memory o) {
        unchecked {
            uint256 id = (KitIds.RUBIKID << 6) | Cmd.callLocalId(c);
            uint256 hook = Cmd.callHook(c);
            uint256 self = Cmd.callSelfLane(c);
            if (id == KitIds.COLOR_LAUNCH && hook == Cmd.HOOK_MOVE) {
                _push(o, _recAttack(self, _oppSlot(self), Cmd.callRecord(c), 0, 0));
                return o;
            }
            if (id == KitIds.TIME_FLIP) {
                if (hook == Cmd.HOOK_MOVE) {
                    // Recasting while pending or running ends it.
                    (bool exists,) = _findEffect(KitIds.TIME_FLIP, FrameLib.TARGET_GLOBAL);
                    if (exists) {
                        _push(o, Cmd.effectRemove(KitIds.TIME_FLIP, FrameLib.TARGET_GLOBAL));
                    } else {
                        // One extra tick: the cast turn's RoundEnd leaves DURATION reversed turns.
                        _push(
                            o,
                            Cmd.effectAdd(
                                KitIds.TIME_FLIP,
                                (1 << Cmd.STEP_ROUND_END) | (1 << Cmd.STEP_COMPUTE_ORDER),
                                FrameLib.TARGET_GLOBAL,
                                TIME_FLIP_DURATION + 1
                            )
                        );
                    }
                    return o;
                }
                if (hook == Cmd.HOOK_STEP_BASE + Cmd.STEP_COMPUTE_ORDER) {
                    // Mirror every non-exempt slot's priority and flip its slower-first bit.
                    uint256 order = _extra();
                    for (uint256 s; s < 4; ++s) {
                        if (!TargetLib.orderExempt(order, s)) {
                            order = TargetLib.withOrderPriority(
                                order, s, SWITCH_PRIORITY - 1 - TargetLib.orderPriority(order, s)
                            );
                            order ^= uint256(1) << (s * TargetLib.ORDER_LANE_BITS + TargetLib.ORDER_SLOWER_FIRST_BIT);
                        }
                    }
                    _returnWord(o, order);
                    return o;
                }
                if (hook == Cmd.HOOK_STEP_BASE + Cmd.STEP_ROUND_END) {
                    uint256 remaining = Cmd.callData(c) - 1;
                    if (remaining == 0) {
                        _removeSelf(o);
                    } else {
                        _setData(o, remaining);
                    }
                    return o;
                }
            } else if (id == KitIds.PREORDAIN) {
                if (hook == Cmd.HOOK_MOVE) {
                    return _preordain(o, c, self);
                }
                if (hook == Cmd.HOOK_STEP_BASE + Cmd.STEP_SWITCH_OUT) {
                    _removeSelf(o);
                    return o;
                }
            } else if (id == KitIds.ALCHEMIZE) {
                if (hook == Cmd.HOOK_ABILITY) {
                    (bool exists,) = _findEffect(KitIds.ALCHEMIZE, self);
                    if (!exists) {
                        _push(o, Cmd.effectAdd(KitIds.ALCHEMIZE, 1 << Cmd.STEP_AFTER_DAMAGE, self, 0));
                    }
                    // Base staminas of the side (every STATIC word is loaded: CAP_ALL_STATICS).
                    (bool snapped,) = _findEffect(KitIds.ALCHEMIZE_BASES, self);
                    if (!snapped) {
                        uint256 bases;
                        uint256 base = self & 4;
                        for (uint256 i; i < 4; ++i) {
                            bases |= FrameLib.baseStaminaOf(_staticS(base | i)) << (i << 2);
                        }
                        _push(o, Cmd.effectAdd(KitIds.ALCHEMIZE_BASES, 0, self, bases));
                    }
                    return o;
                }
                if (hook == Cmd.HOOK_STEP_BASE + Cmd.STEP_AFTER_DAMAGE) {
                    return _alchemize(o, c, self);
                }
            }
            revert UnknownMechanic(id, hook);
        }
    }

    function _preordain(Out memory o, uint256 c, uint256 self) private pure returns (Out memory) {
        unchecked {
            uint256 oppSlot = _oppSlot(self);
            uint256 defSide = oppSlot >> 1;
            uint256 cont = Cmd.callContinuation(c);
            if (cont == 0) {
                if (Cmd.callTargetBits(c) == 0) {
                    return o;
                }
                (bool used,) = _findEffect(KitIds.PREORDAIN, self);
                if (used) {
                    return o;
                }
                _push(o, Cmd.effectAdd(KitIds.PREORDAIN, 1 << Cmd.STEP_SWITCH_OUT, self, 0));
                uint256 idx = _moveIndex(oppSlot);
                uint256 actual =
                    idx == SWITCH_MOVE_INDEX ? CALL_SWAP : (idx == NO_OP_MOVE_INDEX ? CALL_REST : CALL_MOVE);
                _push(o, _hit(self, oppSlot));
                if (Cmd.callPayload(c) == actual) {
                    _setContinuation(o, 1 + (actual << 2) + _activeAt(oppSlot));
                }
                return o;
            }
            if (cont == REST_DONE) {
                if (FrameLib.staminaOf(_lane(self)) < FrameLib.baseStaminaOf(_staticS(self))) {
                    _push(o, Cmd.stamina(self, 1));
                }
                return o;
            }
            uint256 called = (cont - 1) >> 2;
            uint256 defMon = (cont - 1) & 3;
            uint256 defLane = (defSide << 2) | defMon;
            if (FrameLib.isKo(_lane(defLane))) {
                return o;
            }
            if (called == CALL_MOVE) {
                _push(
                    o,
                    Cmd.boostAdd(
                        defLane,
                        false,
                        Cmd.boostLane(DEBUFF_PERCENT, false) | (Cmd.boostLane(DEBUFF_PERCENT, false) << 32)
                    )
                );
            } else if (called == CALL_SWAP) {
                // SwitchTargetLib.findRandomNonKOed over the defender side; 2-slot also excludes the
                // defender's partner.
                (uint256 mon, bool found) =
                    _randomNonKo(defSide, defMon, _twoSlot() ? _allyAt(oppSlot) : FrameLib.EMPTY_SLOT);
                if (found) {
                    _push(o, Cmd.switchMon(defSide, oppSlot & 1, mon));
                    _push(o, _hit(self, oppSlot));
                }
            } else {
                if (FrameLib.staminaOf(_lane(defLane)) == 0) {
                    return o;
                }
                _push(o, Cmd.stamina(defLane, -1));
                _setContinuation(o, REST_DONE);
            }
            return o;
        }
    }

    function _hit(uint256 self, uint256 slot) private pure returns (uint256) {
        return Cmd.attack(
            self,
            slot,
            PREORDAIN_POWER,
            100,
            DEFAULT_VOL,
            uint256(Type.Cosmic),
            uint256(MoveClass.Physical),
            DEFAULT_CRIT_RATE,
            0,
            0
        );
    }

    /// @dev Alchemize's AfterDamage: once per turn, when the hit came from the committed move of the
    ///      opposing active, a ramping chance (1/3, 1/2, certain) of +1 stamina to a random living benched
    ///      teammate, preferring those below base stamina. Data: (last attempt turn + 1) << 8 | misses.
    function _alchemize(Out memory o, uint256 c, uint256 self) private pure returns (Out memory) {
        unchecked {
            uint256 data = Cmd.callData(c);
            uint256 turnTag = FrameLib.turnIdOf(_core()) + 1;
            uint256 side = self >> 2;
            if (_prior(c) <= 0 || data >> 8 == turnTag || !_fromOpposingMove(side, Cmd.callSource(c))) {
                return o;
            }
            (, uint256 bases) = _findEffect(KitIds.ALCHEMIZE_BASES, self);
            uint256 core = _core();
            uint256 active = _activeAt(side << 1);
            uint256 partner = _twoSlot() ? _activeAt((side << 1) | 1) : FrameLib.EMPTY_SLOT;
            uint256 benched;
            uint256 benchedCount;
            uint256 eligible;
            uint256 count;
            for (uint256 i; i < 4; ++i) {
                uint256 ln = FrameLib.laneOf(core, (side << 2) | i);
                if (i == active || i == partner || FrameLib.isKo(ln)) {
                    continue;
                }
                benched |= i << (benchedCount << 2);
                ++benchedCount;
                if (FrameLib.staminaOf(ln) < (bases >> (i << 2)) & 0xF) {
                    eligible |= i << (count << 2);
                    ++count;
                }
            }
            // With every benched mate at or above base, any of them may go above it.
            if (count == 0) {
                eligible = benched;
                count = benchedCount;
                if (count == 0) {
                    return o;
                }
            }
            uint256 misses = data & 0xFF;
            uint256 roll = _hashTag3(_rng(), side, self & 3, "ALCHEMIZE", 9);
            uint256 threshold = misses == 0 ? 2 : (misses == 1 ? 3 : 6);
            if (roll % 6 < threshold) {
                uint256 pick = (eligible >> ((((roll >> 8) % count)) << 2)) & 0xF;
                _push(o, Cmd.stamina((side << 2) | pick, 1));
                misses = 0;
            } else {
                misses += 1;
            }
            _setData(o, (turnTag << 8) | misses);
            return o;
        }
    }

    /// @dev Legacy _fromOpposingMove: the damage source is the committed move of an opposing active
    ///      (the same in-lane record, or the same mechanic id); 2-slot checks both opposing slots.
    function _fromOpposingMove(uint256 side, uint256 source) private pure returns (bool) {
        unchecked {
            uint256 opp = 1 - side;
            uint256 slots = _twoSlot() ? 2 : 1;
            for (uint256 k; k < slots; ++k) {
                uint256 slot = (opp << 1) | k;
                uint256 mon = _activeAt(slot);
                if (mon == FrameLib.EMPTY_SLOT) {
                    continue;
                }
                uint256 idx = _moveIndex(slot);
                if (idx >= 4) {
                    continue; // switch, rest, or no decision
                }
                uint256 rec = FrameLib.recordAt(_w(FrameLib.W_STATIC_M + ((opp << 2) | mon)), idx);
                uint256 kind = FrameLib.recKind(rec);
                if (kind == FrameLib.KIND_INLANE && source == rec) {
                    return true;
                }
                if (kind == FrameLib.KIND_MECHANIC && source == Cmd.mechanicSource(FrameLib.recId(rec))) {
                    return true;
                }
            }
            return false;
        }
    }
}
