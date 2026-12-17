// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {Cmd} from "../Cmd.sol";
import {FrameLib} from "../FrameLib.sol";
import {KitBase} from "./KitBase.sol";
import {KitIds} from "./KitIds.sol";

/// @notice Gorillax: Rock Pull (dynamic priority: switch priority + 1 against a switch) and Angery.
///         Pound Ground, Blow and Throw Pebble are in-lane.
contract GorillaxKit is KitBase {
    uint256 private constant EARTH = 2;
    uint256 private constant PHYSICAL = 0;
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
                        _push(o, _selfHit(self));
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
    ///      mon on itself, then dealDamage: a lane-target ATTACK on its own lane, hashed as
    ///      keccak256(abi.encode(rng)) (no attacker mix). Accuracy 100 never misses.
    function _selfHit(uint256 self) private pure returns (uint256) {
        unchecked {
            uint256 r = _rng();
            uint256 h;
            assembly ("memory-safe") {
                mstore(0x00, r)
                h := keccak256(0x00, 0x20)
            }
            return Cmd.withRolls(
                Cmd.attack(self, self, SELF_POWER, 100, 10, EARTH, PHYSICAL, 5, 0, 0) | Cmd.ATTACK_TARGET_LANE, h
            );
        }
    }
}
