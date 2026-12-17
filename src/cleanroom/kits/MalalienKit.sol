// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {Cmd} from "../Cmd.sol";
import {FrameLib} from "../FrameLib.sol";
import {KitBase} from "./KitBase.sol";
import {KitIds} from "./KitIds.sol";

/// @notice Malalien: Triple Think (temp spAtk boost), Foul Language (attack, then a continuation that
///         deals half the damage back as recoil) and Actus Reus (kind-0 self-registering ability:
///         AfterMove arms an indictment when the opposing active is KO'd; AfterDamage, once armed and
///         KO'd, halves the opposing active's speed). Federal Investigation, Negative Thoughts and
///         Infinite Love are in-lane records (Panic / Sleep riders).
contract MalalienKit is KitBase {
    function _resolve(uint256 c) internal pure override returns (Out memory o) {
        unchecked {
            uint256 id = (KitIds.MALALIEN << 6) | Cmd.callLocalId(c);
            uint256 hook = Cmd.callHook(c);
            uint256 self = Cmd.callSelfLane(c);
            if (id == KitIds.TRIPLE_THINK && hook == Cmd.HOOK_MOVE) {
                _push(o, Cmd.boostAdd(self, false, Cmd.boostLane(75, true) << 32));
                return o;
            }
            if (id == KitIds.FOUL_LANGUAGE && hook == Cmd.HOOK_MOVE) {
                if (Cmd.callContinuation(c) == 0) {
                    uint256 rec = Cmd.callRecord(c);
                    _push(
                        o,
                        Cmd.attack(
                            self,
                            _oppSlot(self),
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
                    _setContinuation(o, 1);
                } else {
                    int256 dealt = int32(uint32(Cmd.callPrior(c)));
                    if (dealt > 0) {
                        _push(o, Cmd.damage(self, uint256(dealt / 2)));
                    }
                }
                return o;
            }
            if (id == KitIds.ACTUS_REUS) {
                if (hook == Cmd.HOOK_STEP_BASE + Cmd.STEP_AFTER_MOVE) {
                    // Arms if either opposing occupant has fallen (singles: just the one).
                    uint256 oppSide = 1 - (self >> 2);
                    uint256 m0 = _activeAt(oppSide << 1);
                    uint256 m1 = _twoSlot() ? _activeAt((oppSide << 1) | 1) : FrameLib.EMPTY_SLOT;
                    if (
                        (m1 != FrameLib.EMPTY_SLOT && FrameLib.isKo(_lane((oppSide << 2) | m1)))
                            || (m0 != FrameLib.EMPTY_SLOT && FrameLib.isKo(_lane((oppSide << 2) | m0)))
                    ) {
                        _setData(o, 1);
                    }
                    return o;
                }
                if (hook == Cmd.HOOK_STEP_BASE + Cmd.STEP_AFTER_DAMAGE) {
                    // Armed, KO'd and still the active (legacy ownSlot != NO_SLOT): the opposing
                    // active's speed is halved (Temp).
                    if (
                        Cmd.callData(c) == 1 && FrameLib.isKo(_lane(self))
                            && _slotOfMon(self >> 2, self & 3) != FrameLib.NO_SLOT
                    ) {
                        uint256 opp = _oppLane(self); // mirror slot, NO_LANE when benched
                        if (opp != NO_LANE) {
                            _push(o, Cmd.boostAdd(opp, false, Cmd.boostLane(50, false) << 64));
                            _setData(o, 0);
                        }
                    }
                    return o;
                }
            }
            revert UnknownMechanic(id, hook);
        }
    }
}
