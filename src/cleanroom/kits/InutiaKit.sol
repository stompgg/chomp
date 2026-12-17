// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {Cmd} from "../Cmd.sol";
import {FrameLib} from "../FrameLib.sol";
import {KitBase} from "./KitBase.sol";
import {KitIds} from "./KitIds.sol";

/// @notice Inutia: Initialize (move plus its global transfer effect, one id as in the legacy
///         contract), Hit And Dip (attack, then a continuation that switches on damage) and
///         Interweaving. Big Bite is in-lane; Chain Expansion and Sanctify are not in milestone 1.
contract InutiaKit is KitBase {
    uint256 private constant FAITH = 9;
    uint256 private constant SPECIAL = 1;

    function _resolve(uint256 c) internal pure override returns (Out memory o) {
        unchecked {
            uint256 id = (KitIds.INUTIA << 6) | Cmd.callLocalId(c);
            uint256 hook = Cmd.callHook(c);
            uint256 self = Cmd.callSelfLane(c);
            uint256 side = self >> 2;
            if (id == KitIds.INITIALIZE) {
                if (hook == Cmd.HOOK_MOVE) {
                    (bool locked,) = _findEffect(KitIds.INITIALIZE_LOCK, self);
                    if (!locked) {
                        _push(o, Cmd.boostAdd(self, false, _buff()));
                        _push(
                            o,
                            Cmd.effectAdd(
                                KitIds.INITIALIZE,
                                (1 << Cmd.STEP_SWITCH_IN) | (1 << Cmd.STEP_SWITCH_OUT),
                                FrameLib.TARGET_GLOBAL,
                                self
                            )
                        );
                        _push(o, Cmd.effectAdd(KitIds.INITIALIZE_LOCK, 0, self, 0));
                    }
                    return o;
                }
                uint256 owner = Cmd.callData(c); // the lane that cast it
                if (hook == Cmd.HOOK_STEP_BASE + Cmd.STEP_SWITCH_OUT) {
                    if (owner == self) {
                        _push(o, Cmd.effectRemove(KitIds.INITIALIZE_LOCK, owner));
                    }
                    return o;
                }
                if (hook == Cmd.HOOK_STEP_BASE + Cmd.STEP_SWITCH_IN) {
                    if (owner >> 2 == side) {
                        _push(o, Cmd.boostAdd(self, false, _buff()));
                        _removeSelf(o);
                    }
                    return o;
                }
            } else if (id == KitIds.HIT_AND_DIP && hook == Cmd.HOOK_MOVE) {
                uint256 cont = Cmd.callContinuation(c);
                if (cont == 0) {
                    uint256 rec = Cmd.callRecord(c);
                    _push(
                        o,
                        Cmd.attack(
                            self,
                            _oppSlot(self),
                            FrameLib.recPower(rec),
                            FrameLib.recAccuracy(rec),
                            10,
                            FAITH,
                            SPECIAL,
                            5,
                            0,
                            0
                        )
                    );
                    _setContinuation(o, 1);
                } else if (int32(uint32(Cmd.callPrior(c))) > 0) {
                    _push(o, Cmd.switchMon(side, 0, Cmd.callPayload(c)));
                }
                return o;
            } else if (id == KitIds.INTERWEAVING) {
                if (hook == Cmd.HOOK_ABILITY) {
                    _push(o, Cmd.boostAdd(_oppLane(self), false, Cmd.boostLane(15, false)));
                    (bool exists,) = _findEffect(KitIds.INTERWEAVING, self);
                    if (!exists) {
                        _push(o, Cmd.effectAdd(KitIds.INTERWEAVING, 1 << Cmd.STEP_SWITCH_OUT, self, 0));
                    }
                    return o;
                }
                if (hook == Cmd.HOOK_STEP_BASE + Cmd.STEP_SWITCH_OUT) {
                    _push(o, Cmd.boostAdd(_oppLane(self), false, Cmd.boostLane(15, false) << 32));
                    _setData(o, 0);
                    return o;
                }
            }
            revert UnknownMechanic(id, hook);
        }
    }

    function _buff() private pure returns (uint256) {
        unchecked {
            return Cmd.boostLane(50, true) | (Cmd.boostLane(50, true) << 32);
        }
    }
}
