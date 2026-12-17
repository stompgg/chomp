// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {Type} from "../../Enums.sol";
import {TypeCalcLib} from "../../types/TypeCalcLib.sol";
import {Cmd} from "../Cmd.sol";
import {FrameLib} from "../FrameLib.sol";
import {KitBase} from "./KitBase.sol";
import {KitIds} from "./KitIds.sol";

/// @notice Gorillax: Rock Pull (dynamic priority: switch priority + 1 against a switch) and Angery.
///         Pound Ground, Blow and Throw Pebble are in-lane.
contract GorillaxKit is KitBase {
    uint256 private constant EARTH = 2;
    uint256 private constant PHYSICAL = 0;
    uint256 private constant TYPE_NONE = 14;
    uint256 private constant SWITCH = 125;
    uint256 private constant OPPONENT_POWER = 80;
    uint256 private constant SELF_POWER = 30;

    function _resolve(uint256 c) internal pure override returns (Out memory o) {
        unchecked {
            uint256 id = (KitIds.GORILLAX << 6) | Cmd.callLocalId(c);
            uint256 hook = Cmd.callHook(c);
            uint256 self = Cmd.callSelfLane(c);
            if (id == KitIds.ROCK_PULL) {
                if (hook == Cmd.HOOK_MOVE_ORDER) {
                    // Legacy priority(): any opposing slot that chose a switch.
                    uint256 oppSide = 1 - (self >> 2);
                    bool anySwitch = _moveLimb(oppSide << 1) & 0xFF == SWITCH
                        || (_twoSlot() && _moveLimb((oppSide << 1) | 1) & 0xFF == SWITCH);
                    _setInflight(o, anySwitch ? 7 : 3);
                    return o;
                }
                if (hook == Cmd.HOOK_MOVE) {
                    // The chosen target switched (no chosen slot: the self hit).
                    uint256 tSlot = _oppSlot(self);
                    if (tSlot != FrameLib.NO_SLOT && _moveLimb(tSlot) & 0xFF == SWITCH) {
                        _push(o, Cmd.attack(self, _oppSlot(self), OPPONENT_POWER, 100, 10, EARTH, PHYSICAL, 5, 0, 0));
                    } else {
                        _push(o, Cmd.damage(self, _selfHit(self)));
                    }
                    return o;
                }
            } else if (id == KitIds.ANGERY) {
                uint256 charges = Cmd.callData(c);
                if (hook == Cmd.HOOK_STEP_BASE + Cmd.STEP_AFTER_DAMAGE) {
                    _setData(o, charges + 1);
                    return o;
                }
                if (hook == Cmd.HOOK_STEP_BASE + Cmd.STEP_ROUND_END) {
                    if (charges >= 3) {
                        _push(o, Cmd.hpDelta(self, int256(FrameLib.maxHpOf(_staticS(self)) / 6)));
                        _setData(o, 0);
                    }
                    return o;
                }
            }
            revert UnknownMechanic(id, hook);
        }
    }

    /// @dev Legacy AttackCalculator._calculateDamageView of a 30-power Earth physical hit by the active
    ///      mon on itself, rolled from keccak256(abi.encode(rng)) (no attacker fold), then dealDamage.
    ///      Accuracy 100 never misses.
    function _selfHit(uint256 self) private pure returns (uint256) {
        unchecked {
            uint256 s = _staticS(self);
            uint256 scaled =
                TypeCalcLib.getTypeEffectiveness(Type(EARTH), Type(FrameLib.type1Of(s)), uint32(SELF_POWER));
            uint256 t2 = FrameLib.type2Of(s);
            if (t2 != TYPE_NONE) {
                scaled = TypeCalcLib.getTypeEffectiveness(Type(EARTH), Type(t2), uint32(scaled));
            }
            uint256 slot = _slotOfMon(self >> 2, self & 3);
            uint256 eff = _w(FrameLib.W_EFFSTAT + (slot >> 1)) >> ((slot & 1) << 7);
            uint256 atk = FrameLib.effStatOf(eff, 0);
            uint256 def = FrameLib.effStatOf(eff, 1);
            if (atk == 0) {
                atk = 1;
            }
            if (def == 0) {
                def = 1;
            }
            uint256 h = uint256(keccak256(abi.encode(_rng())));
            uint256 roll = uint64(h >> 64);
            uint256 scaling = roll % 100 > 50 ? 100 + roll % 11 : 100 - roll % 11;
            uint256 num = 1;
            uint256 den = 1;
            if ((h >> 128) % 100 <= 5) {
                num = 3;
                den = 2;
            }
            uint256 raw = num * scaled * atk * scaling / (def * 100 * den);
            return raw > uint256(uint32(type(int32).max)) ? uint256(uint32(type(int32).max)) : raw;
        }
    }
}
