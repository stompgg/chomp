// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {Cmd} from "../Cmd.sol";
import {FrameLib} from "../FrameLib.sol";
import {KitBase} from "./KitBase.sol";
import {KitIds} from "./KitIds.sol";

/// @notice Aurox: Volatile Punch, Gilded Recovery, Iron Wall (move plus its mon-local effect, one id
///         as in the legacy contract), Bull Rush, Big Bellow and the Up Only ability (an inline
///         singleton: the kernel registers its AfterDamage instance, the kit only runs the hook).
abstract contract AuroxKit is KitBase {
    uint256 private constant VOLATILE_STATUS_CHANCE = 50;
    int256 private constant GILDED_HEAL_PERCENT = 50;
    int256 private constant IRON_WALL_HEAL_PERCENT = 50;
    int256 private constant IRON_WALL_INITIAL_HEAL_PERCENT = 20;
    uint256 private constant BULL_RUSH_SELF_DAMAGE_PERCENT = 20;
    uint256 private constant UP_ONLY_PERCENT = 10;
    uint256 private constant BIG_BELLOW_PERCENT = 50;

    /// @custom:solar-inline always
    function _resolveAurox(uint256 c, Out memory o) internal pure {
        unchecked {
            uint256 id = (KitIds.AUROX << 6) | Cmd.callLocalId(c);
            uint256 hook = Cmd.callHook(c);
            uint256 self = Cmd.callSelfLane(c);
            if (id == KitIds.UP_ONLY && hook == Cmd.HOOK_STEP_BASE + Cmd.STEP_AFTER_DAMAGE) {
                // First: the passive fires on every hit Aurox takes, more often than any move.
                _push(o, Cmd.boostAdd(self, true, Cmd.boostLane(UP_ONLY_PERCENT, true)));
                return;
            }
            uint256 side = self >> 2;
            if (hook == Cmd.HOOK_MOVE) {
                uint256 rec = Cmd.callRecord(c);
                uint256 cont = Cmd.callContinuation(c);
                if (id == KitIds.VOLATILE_PUNCH) {
                    if (cont == 0) {
                        _push(o, _recAttack(self, _oppSlot(self), rec, 0, 0));
                        _setContinuation(o, 1);
                    } else if (_prior(c) > 0) {
                        uint256 r = _rng();
                        // keccak(abi.encode(rng, side, "STATUS_EFFECT")), then "STATUS_SELECTOR".
                        if (_hashTag2(r, side, "STATUS_EFFECT", 13) % 100 < VOLATILE_STATUS_CHANCE) {
                            uint256 status =
                                _hashTag2(r, side, "STATUS_SELECTOR", 15) % 2 == 0 ? Cmd.BURN : Cmd.FROSTBITE;
                            _push(o, Cmd.effectAdd(status, 0, _oppLane(self), 0));
                        }
                    }
                    return;
                }
                if (id == KitIds.GILDED_RECOVERY) {
                    if (cont == 0) {
                        // clearMonStatus(side, target, any class) succeeds iff the target has a status.
                        uint256 target = Cmd.callPayload(c);
                        if (target < 4) {
                            uint256 targetLane = (side << 2) | target;
                            if (FrameLib.statusOf(_lane(targetLane)) != 0) {
                                _push(o, Cmd.statusClear(targetLane, 0));
                                _push(o, Cmd.stamina(targetLane, 1));
                                // The heal reads HP after the clear (a Blessed removal heals).
                                _setContinuation(o, 1);
                            }
                        }
                    } else {
                        int256 heal = _healUpTo(self, GILDED_HEAL_PERCENT);
                        if (heal != 0) {
                            _push(o, Cmd.hpDelta(self, heal));
                        }
                    }
                    return;
                }
                if (id == KitIds.IRON_WALL) {
                    (bool exists,) = _findEffect(KitIds.IRON_WALL, self);
                    if (!exists) {
                        _push(
                            o,
                            Cmd.effectAdd(
                                KitIds.IRON_WALL, (1 << Cmd.STEP_SWITCH_OUT) | (1 << Cmd.STEP_AFTER_DAMAGE), self, 0
                            )
                        );
                        // Legacy updates HP even when the clamped heal is zero.
                        _push(o, Cmd.hpDelta(self, _healUpTo(self, IRON_WALL_INITIAL_HEAL_PERCENT)));
                    }
                    return;
                }
                if (id == KitIds.BULL_RUSH) {
                    if (cont == 0) {
                        _push(o, _recAttack(self, _oppSlot(self), rec, 0, 0));
                        _setContinuation(o, 1);
                    } else if (_prior(c) > 0) {
                        uint256 maxHp = _maxHp(self);
                        _push(o, Cmd.damage(self, maxHp * BULL_RUSH_SELF_DAMAGE_PERCENT / 100));
                    }
                    return;
                }
                if (id == KitIds.BIG_BELLOW) {
                    // Temp: special attack and speed halved (50% divide).
                    uint256 lanes = (Cmd.boostLane(BIG_BELLOW_PERCENT, false) << 32)
                        | (Cmd.boostLane(BIG_BELLOW_PERCENT, false) << 64);
                    uint256 opp = _oppLane(self);
                    if (opp != NO_LANE) {
                        _push(o, Cmd.boostAdd(opp, false, lanes));
                    }
                    return;
                }
            } else if (id == KitIds.IRON_WALL) {
                if (hook == Cmd.HOOK_STEP_BASE + Cmd.STEP_AFTER_DAMAGE) {
                    int256 heal = _prior(c) * IRON_WALL_HEAL_PERCENT / 100;
                    if (heal > 0 && !FrameLib.isKo(_lane(self))) {
                        _push(o, Cmd.hpDelta(self, heal));
                    }
                    return;
                }
                if (hook == Cmd.HOOK_STEP_BASE + Cmd.STEP_SWITCH_OUT) {
                    _removeSelf(o);
                    return;
                }
            }
            revert UnknownMechanic(id, hook);
        }
    }

    /// @dev Legacy heal of `percent` of max HP, capped at full (see _capHeal).
    function _healUpTo(uint256 l, int256 percent) private pure returns (int256) {
        unchecked {
            return _cappedHeal(l, int256(_maxHp(l)) * percent / 100);
        }
    }
}
