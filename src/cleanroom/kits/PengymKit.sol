// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {Cmd} from "../Cmd.sol";
import {FrameLib} from "../FrameLib.sol";
import {KitBase} from "./KitBase.sol";
import {KitIds} from "./KitIds.sol";

/// @notice Pengym: Deadlift, Deep Freeze and Post-Workout. Chill Out is in-lane (Frostbite rider);
///         Pistol Squat is not part of milestone 1.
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
}
