// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {DEFAULT_CRIT_RATE, DEFAULT_VOL} from "../../Constants.sol";
import {MoveClass, Type} from "../../Enums.sol";
import {Cmd} from "../Cmd.sol";
import {FrameLib} from "../FrameLib.sol";
import {KitBase} from "./KitBase.sol";
import {KitIds} from "./KitIds.sol";

/// @notice Pengym: Deadlift, Deep Freeze, Pistol Squat (attack, then a continuation that forces the
///         target out unless it was KO'd) and Post-Workout. Chill Out is in-lane (Frostbite rider).
contract PengymKit is KitBase {
    function _resolve(uint256 c) internal pure override returns (Out memory o) {
        unchecked {
            uint256 id = (KitIds.PENGYM << 6) | Cmd.callLocalId(c);
            uint256 hook = Cmd.callHook(c);
            uint256 self = Cmd.callSelfLane(c);
            if (hook == Cmd.HOOK_MOVE) {
                if (id == KitIds.DEADLIFT) {
                    _push(o, Cmd.boostAdd(self, false, Cmd.boostLane(50, true) | (Cmd.boostLane(50, true) << 16)));
                    return o;
                }
                if (id == KitIds.PISTOL_SQUAT) {
                    return _pistolSquat(o, c, self);
                }
                if (id == KitIds.DEEP_FREEZE) {
                    uint256 opp = _oppLane(self);
                    if (opp == NO_LANE) {
                        return o; // legacy: no target slot, no move
                    }
                    uint256 power = FrameLib.recPower(Cmd.callRecord(c));
                    if (FrameLib.statusOf(_lane(opp)) == Cmd.FROSTBITE) {
                        _push(o, Cmd.statusClear(opp, Cmd.FROSTBITE));
                        power *= 2;
                    }
                    _push(
                        o,
                        Cmd.attack(
                            self,
                            _oppSlot(self),
                            power,
                            100,
                            DEFAULT_VOL,
                            uint256(Type.Ice),
                            uint256(MoveClass.Physical),
                            DEFAULT_CRIT_RATE,
                            0,
                            0
                        )
                    );
                    return o;
                }
            } else if (id == KitIds.POST_WORKOUT && hook == Cmd.HOOK_STEP_BASE + Cmd.STEP_SWITCH_OUT) {
                if (FrameLib.statusOf(_lane(self)) != 0) {
                    _push(o, Cmd.statusClear(self, 0));
                    _push(o, Cmd.stamina(self, 1));
                }
                _setData(o, 0);
                return o;
            }
            revert UnknownMechanic(id, hook);
        }
    }

    /// @dev Legacy SwitchTargetLib.findRandomNonKOed over the target side (_randomNonKo, skipping the
    ///      target and its ally). The bench's KO bits cannot change during the hit, so a side with no
    ///      candidate skips the continuation.
    function _pistolSquat(Out memory o, uint256 c, uint256 self) private pure returns (Out memory) {
        unchecked {
            uint256 tSlot = _oppSlot(self);
            if (tSlot == FrameLib.NO_SLOT) {
                return o; // legacy: no chosen target, no move
            }
            uint256 oppSide = tSlot >> 1;
            uint256 oppMon = _activeAt(tSlot);
            (uint256 target, bool found) =
                _randomNonKo(oppSide, oppMon, _twoSlot() ? _allyAt(tSlot) : FrameLib.EMPTY_SLOT);
            if (Cmd.callContinuation(c) == 0) {
                _push(o, _recAttack(self, tSlot, Cmd.callRecord(c), 0, 0));
                if (found) {
                    _setContinuation(o, 1);
                }
                return o;
            }
            if (found && !FrameLib.isKo(_lane((oppSide << 2) | oppMon))) {
                _push(o, Cmd.switchMon(oppSide, tSlot & 1, target));
            }
            return o;
        }
    }
}
