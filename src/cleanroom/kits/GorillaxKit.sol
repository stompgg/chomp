// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {
    DEFAULT_CRIT_RATE,
    DEFAULT_PRIORITY,
    DEFAULT_VOL,
    SWITCH_MOVE_INDEX,
    SWITCH_PRIORITY
} from "../../Constants.sol";
import {MoveClass, Type} from "../../Enums.sol";
import {Cmd} from "../Cmd.sol";
import {FrameLib} from "../FrameLib.sol";
import {KitBase} from "./KitBase.sol";
import {KitIds} from "./KitIds.sol";

/// @notice Gorillax: Rock Pull (dynamic priority: switch priority + 1 against a switch) and Angery.
///         Pound Ground, Blow and Throw Pebble are in-lane.
contract GorillaxKit is KitBase {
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
                    bool anySwitch = _moveIndex(oppSide << 1) == SWITCH_MOVE_INDEX
                        || (_twoSlot() && _moveIndex((oppSide << 1) | 1) == SWITCH_MOVE_INDEX);
                    _setInflight(o, anySwitch ? SWITCH_PRIORITY + 1 : DEFAULT_PRIORITY);
                    return o;
                }
                if (hook == Cmd.HOOK_MOVE) {
                    // The chosen target switched (no chosen slot: the self hit).
                    uint256 tSlot = _oppSlot(self);
                    if (tSlot != FrameLib.NO_SLOT && _moveIndex(tSlot) == SWITCH_MOVE_INDEX) {
                        _push(o, _earthHit(self, tSlot, OPPONENT_POWER));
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

    /// @dev Rock Pull's hit: Earth / Physical, accuracy 100, default volatility and crit rate.
    function _earthHit(uint256 self, uint256 target, uint256 power) private pure returns (uint256) {
        return Cmd.attack(
            self,
            target,
            power,
            100,
            DEFAULT_VOL,
            uint256(Type.Earth),
            uint256(MoveClass.Physical),
            DEFAULT_CRIT_RATE,
            0,
            0
        );
    }

    /// @dev Legacy AttackCalculator._calculateDamageView of a 30-power hit by the active mon on itself,
    ///      then dealDamage: a lane-target ATTACK on its own lane, hashed as keccak256(abi.encode(rng))
    ///      (no attacker mix). Accuracy 100 never misses.
    function _selfHit(uint256 self) private pure returns (uint256) {
        unchecked {
            return Cmd.withRolls(_earthHit(self, self, SELF_POWER) | Cmd.ATTACK_TARGET_LANE, _hash1(_rng()));
        }
    }
}
