// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {Type} from "../../Enums.sol";
import {TypeCalcLib} from "../../types/TypeCalcLib.sol";
import {Cmd} from "../Cmd.sol";
import {FrameLib} from "../FrameLib.sol";
import {KitBase} from "./KitBase.sol";
import {KitIds} from "./KitIds.sol";

/// @notice Inutia: Chain Expansion (move plus its global switch-in effect, one id as in the legacy
///         contract; data: charges << 1 | owner side), Initialize (move plus its global transfer
///         effect, likewise one id), Hit And Dip (attack, then a continuation that switches on
///         damage), Sanctify (Blessed on a party member) and Interweaving. Big Bite is in-lane.
contract InutiaKit is KitBase {
    uint256 private constant FAITH = 9;
    uint256 private constant SPECIAL = 1;
    uint256 private constant TYPE_NONE = 14;
    uint256 private constant CHARGES = 4;

    function _resolve(uint256 c) internal pure override returns (Out memory o) {
        unchecked {
            uint256 id = (KitIds.INUTIA << 6) | Cmd.callLocalId(c);
            uint256 hook = Cmd.callHook(c);
            uint256 self = Cmd.callSelfLane(c);
            uint256 side = self >> 2;
            if (id == KitIds.CHAIN_EXPANSION) {
                if (hook == Cmd.HOOK_MOVE) {
                    (bool exists,) = _findEffect(KitIds.CHAIN_EXPANSION, FrameLib.TARGET_GLOBAL);
                    if (!exists) {
                        _push(
                            o,
                            Cmd.effectAdd(
                                KitIds.CHAIN_EXPANSION,
                                1 << Cmd.STEP_SWITCH_IN,
                                FrameLib.TARGET_GLOBAL,
                                (CHARGES << 1) | side
                            )
                        );
                    }
                    return o;
                }
                if (hook == Cmd.HOOK_STEP_BASE + Cmd.STEP_SWITCH_IN) {
                    _chainSwitchIn(o, self, Cmd.callData(c));
                    return o;
                }
            } else if (id == KitIds.SANCTIFY && hook == Cmd.HOOK_MOVE) {
                // The payload is the party index to bless; the kernel's status gate is the legacy
                // one-status-per-mon rule.
                uint256 mon = Cmd.callPayload(c);
                if (mon < 4) {
                    _push(o, Cmd.effectAdd(Cmd.BLESSED, 0, (side << 2) | mon, 0));
                }
                return o;
            } else if (id == KitIds.INITIALIZE) {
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
                    _push(o, Cmd.switchMon(side, _slotOfMon(side, self & 3) & 1, Cmd.callPayload(c)));
                }
                return o;
            } else if (id == KitIds.INTERWEAVING) {
                if (hook == Cmd.HOOK_ABILITY) {
                    uint256 opp = _oppLane(self);
                    if (opp == NO_LANE) {
                        return o; // legacy: no opposing occupant, no ability
                    }
                    _push(o, Cmd.boostAdd(opp, false, Cmd.boostLane(15, false)));
                    (bool exists,) = _findEffect(KitIds.INTERWEAVING, self);
                    if (!exists) {
                        _push(o, Cmd.effectAdd(KitIds.INTERWEAVING, 1 << Cmd.STEP_SWITCH_OUT, self, 0));
                    }
                    return o;
                }
                if (hook == Cmd.HOOK_STEP_BASE + Cmd.STEP_SWITCH_OUT) {
                    uint256 opp = _oppLane(self);
                    if (opp == NO_LANE) {
                        return o; // legacy: no opposing occupant, data kept
                    }
                    _push(o, Cmd.boostAdd(opp, false, Cmd.boostLane(15, false) << 32));
                    _setData(o, 0);
                    return o;
                }
            }
            revert UnknownMechanic(id, hook);
        }
    }

    /// @dev Legacy ChainExpansion.onMonSwitchIn for the switching-in mon `l`: a friendly mon heals
    ///      min(maxHp / 8, damage taken) (always applied, even when zero or negative on an
    ///      overhealed mon), an enemy takes maxHp / 16, 8 or 4 by its Faith weakness. Then one charge
    ///      is spent.
    function _chainSwitchIn(Out memory o, uint256 l, uint256 data) private pure {
        unchecked {
            uint256 charges = data >> 1;
            uint256 owner = data & 1;
            uint256 s = _staticS(l);
            uint256 maxHp = FrameLib.maxHpOf(s);
            if (l >> 2 == owner) {
                int256 heal = int256(maxHp / 8);
                int256 delta = FrameLib.hpDeltaOf(_lane(l));
                if (heal > -delta) {
                    heal = -delta;
                }
                _push(o, Cmd.hpDelta(l, heal));
            } else {
                uint256 m1 = TypeCalcLib.getTypeEffectiveness(Type(FAITH), Type(FrameLib.type1Of(s)), 2);
                uint256 m2 = 2;
                uint256 t2 = FrameLib.type2Of(s);
                if (t2 != TYPE_NONE) {
                    m2 = TypeCalcLib.getTypeEffectiveness(Type(FAITH), Type(t2), 2);
                }
                uint256 scale = m1 * m2;
                uint256 denom = scale < 4 ? 16 : (scale > 4 ? 4 : 8);
                _push(o, Cmd.damage(l, maxHp / denom));
            }
            if (charges == 1) {
                _removeSelf(o);
            } else {
                _setData(o, ((charges - 1) << 1) | owner);
            }
        }
    }

    function _buff() private pure returns (uint256) {
        unchecked {
            return Cmd.boostLane(50, true) | (Cmd.boostLane(50, true) << 32);
        }
    }
}
