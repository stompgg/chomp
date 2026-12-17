// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {Cmd} from "../Cmd.sol";
import {FrameLib} from "../FrameLib.sol";
import {KitBase} from "./KitBase.sol";
import {KitIds} from "./KitIds.sol";

/// @notice Pengym: Deadlift, Deep Freeze, Pistol Squat (attack, then a continuation that forces the
///         target out unless it was KO'd) and Post-Workout. Chill Out is in-lane (Frostbite rider).
contract PengymKit is KitBase {
    uint256 private constant ICE = 6;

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
                    _push(o, Cmd.attack(self, _oppSlot(self), power, 100, 10, ICE, 0, 5, 0, 0));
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

    /// @dev Legacy SwitchTargetLib.findRandomNonKOed over the side's four mons, walking from offset
    ///      keccak256(abi.encode(rng, side)), skipping the active. The bench's KO bits cannot change
    ///      during the hit, so a side with no candidate skips the continuation.
    function _pistolSquat(Out memory o, uint256 c, uint256 self) private pure returns (Out memory) {
        unchecked {
            uint256 tSlot = _oppSlot(self);
            if (tSlot == FrameLib.NO_SLOT) {
                return o; // legacy: no chosen target, no move
            }
            uint256 oppSide = tSlot >> 1;
            uint256 oppMon = _activeAt(tSlot);
            uint256 ally = _twoSlot() ? _activeAt(tSlot ^ 1) : FrameLib.EMPTY_SLOT;
            uint256 offset = _hash2(_rng(), oppSide);
            uint256 target = 4;
            for (uint256 i; i < 4; ++i) {
                uint256 cand = (i + offset) % 4;
                if (cand != oppMon && cand != ally && !FrameLib.isKo(_lane((oppSide << 2) | cand))) {
                    target = cand;
                    break;
                }
            }
            if (Cmd.callContinuation(c) == 0) {
                uint256 rec = Cmd.callRecord(c);
                _push(
                    o,
                    Cmd.attack(
                        self,
                        tSlot,
                        FrameLib.recPower(rec),
                        FrameLib.recAccuracy(rec),
                        10,
                        FrameLib.recType(rec),
                        FrameLib.recClass(rec),
                        5,
                        0,
                        0
                    )
                );
                if (target < 4) {
                    _setContinuation(o, 1);
                }
                return o;
            }
            if (target < 4 && !FrameLib.isKo(_lane((oppSide << 2) | oppMon))) {
                _push(o, Cmd.switchMon(oppSide, tSlot & 1, target));
            }
            return o;
        }
    }
}
