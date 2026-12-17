// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {Cmd} from "../Cmd.sol";
import {FrameLib} from "../FrameLib.sol";
import {KitBase} from "./KitBase.sol";
import {KitIds} from "./KitIds.sol";

/// @notice Iblivion. Baselight (kind-1 ability) plants a mon-local AfterDamage instance under the
///         ability's id whose data is the level (1 on first switch-in, +1 per non-lethal hit, max 3).
///         Unbounded Strike (dynamic stamina), Loop (its once-per-switch-in flag is a SwitchOut
///         instance under Loop's id, as the legacy move doubled as the marker effect), Brightback
///         (attack, then a continuation that spends a level to heal) and Renormalize read and edit it.
contract IblivionKit is KitBase {
    uint256 private constant MAX_LEVEL = 3;

    function _resolve(uint256 c) internal pure override returns (Out memory o) {
        unchecked {
            uint256 id = (KitIds.IBLIVION << 6) | Cmd.callLocalId(c);
            uint256 hook = Cmd.callHook(c);
            uint256 self = Cmd.callSelfLane(c);
            if (id == KitIds.UNBOUNDED_STRIKE) {
                (, uint256 level) = _findEffect(KitIds.BASELIGHT, self);
                if (hook == Cmd.HOOK_MOVE_STAMINA) {
                    _setInflight(o, level >= MAX_LEVEL ? 1 : 2);
                    return o;
                }
                if (hook == Cmd.HOOK_MOVE) {
                    uint256 power = 80;
                    if (level >= MAX_LEVEL) {
                        power = 130;
                        _push(o, Cmd.effectEdit(KitIds.BASELIGHT, self, 0));
                    }
                    _push(o, _attack(self, power, Cmd.callRecord(c)));
                    return o;
                }
            } else if (id == KitIds.LOOP) {
                if (hook == Cmd.HOOK_MOVE) {
                    (bool planted, uint256 used) = _findEffect(KitIds.LOOP, self);
                    if (used != 0) {
                        return o;
                    }
                    (, uint256 level) = _findEffect(KitIds.BASELIGHT, self);
                    uint256 pct = level >= 3 ? 60 : (level == 2 ? 45 : (level == 1 ? 30 : 0));
                    if (pct == 0) {
                        return o;
                    }
                    if (planted) {
                        _push(o, Cmd.effectEdit(KitIds.LOOP, self, 1));
                    } else {
                        _push(o, Cmd.effectAdd(KitIds.LOOP, 1 << Cmd.STEP_SWITCH_OUT, self, 1));
                    }
                    uint256 ln = Cmd.boostLane(pct, true);
                    _push(o, Cmd.boostAdd(self, false, ln | (ln << 16) | (ln << 32) | (ln << 48) | (ln << 64)));
                    return o;
                }
                if (hook == Cmd.HOOK_STEP_BASE + Cmd.STEP_SWITCH_OUT) {
                    _setData(o, 0); // re-arm for the next switch-in
                    return o;
                }
            } else if (id == KitIds.BRIGHTBACK && hook == Cmd.HOOK_MOVE) {
                if (Cmd.callContinuation(c) == 0) {
                    _push(o, _attack(self, FrameLib.recPower(Cmd.callRecord(c)), Cmd.callRecord(c)));
                    _setContinuation(o, 1);
                    return o;
                }
                (, uint256 level) = _findEffect(KitIds.BASELIGHT, self);
                if (level >= 1) {
                    _push(o, Cmd.effectEdit(KitIds.BASELIGHT, self, level - 1));
                    int256 heal = int256(int32(uint32(Cmd.callPrior(c)))) / 2;
                    int256 hp = FrameLib.hpDeltaOf(_lane(self));
                    if (hp + heal > 0) {
                        heal = -hp;
                    }
                    _push(o, Cmd.hpDelta(self, heal));
                }
                return o;
            } else if (id == KitIds.RENORMALIZE && hook == Cmd.HOOK_MOVE) {
                _push(o, Cmd.effectEdit(KitIds.BASELIGHT, self, MAX_LEVEL));
                _push(o, Cmd.effectEdit(KitIds.LOOP, self, 0));
                _push(o, Cmd.boostClear(self));
                return o;
            } else if (id == KitIds.BASELIGHT) {
                if (hook == Cmd.HOOK_ABILITY) {
                    (bool exists,) = _findEffect(KitIds.BASELIGHT, self);
                    if (!exists) {
                        _push(o, Cmd.effectAdd(KitIds.BASELIGHT, 1 << Cmd.STEP_AFTER_DAMAGE, self, 1));
                    }
                    return o;
                }
                if (hook == Cmd.HOOK_STEP_BASE + Cmd.STEP_AFTER_DAMAGE) {
                    uint256 level = Cmd.callData(c);
                    if (!FrameLib.isKo(_lane(self)) && level < MAX_LEVEL) {
                        _setData(o, level + 1);
                    }
                    return o;
                }
            }
            revert UnknownMechanic(id, hook);
        }
    }

    /// @dev Legacy dispatchCustomAttack at the record's type and class (accuracy 100, vol 10, crit 5).
    function _attack(uint256 self, uint256 power, uint256 rec) private pure returns (uint256) {
        return Cmd.attack(
            self,
            _oppSlot(self),
            power,
            FrameLib.recAccuracy(rec),
            10,
            FrameLib.recType(rec),
            FrameLib.recClass(rec),
            5,
            0,
            0
        );
    }
}
