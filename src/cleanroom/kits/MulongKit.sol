// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {DEFAULT_CRIT_RATE, DEFAULT_VOL, NO_OP_MOVE_INDEX} from "../../Constants.sol";
import {MoveClass, Type} from "../../Enums.sol";
import {Cmd} from "../Cmd.sol";
import {FrameLib} from "../FrameLib.sol";
import {KitBase} from "./KitBase.sol";
import {KitIds} from "./KitIds.sol";

/// @notice Mulong: Summon Storm and the Storm battlefield effect (its own id, as the legacy Storm is its
///         own contract), Grand Respite (move plus its AfterMove strike, one id as in the legacy
///         contract), Cloud Strike and King's Leisure. Thunderclap is an in-lane attack.
abstract contract MulongKit is KitBase {
    uint256 private constant STORM_DURATION = 5;
    uint256 private constant STORM_POWER = 50;
    uint256 private constant GRAND_RESPITE_POWER = 120;
    uint256 private constant CLOUD_POWER = 70;
    uint256 private constant CLOUD_STORM_POWER = 100;
    uint256 private constant CLOUD_CHANCE = 10;
    uint256 private constant CLOUD_STORM_CHANCE = 30;
    uint256 private constant LEISURE_DURATION = 3;

    /// @custom:solar-inline always
    function _resolveMulong(uint256 c, Out memory o) internal pure {
        unchecked {
            uint256 id = (KitIds.MULONG << 6) | Cmd.callLocalId(c);
            uint256 hook = Cmd.callHook(c);
            uint256 self = Cmd.callSelfLane(c);
            if (id == KitIds.SUMMON_STORM && hook == Cmd.HOOK_MOVE) {
                // Storm.applyStorm: summon it, or re-latch an existing one to this caster with a fresh clock.
                _push(
                    o,
                    Cmd.effectUpsert(
                        KitIds.STORM, 1 << Cmd.STEP_ROUND_END, FrameLib.TARGET_GLOBAL, STORM_DURATION | (self << 3)
                    )
                );
                return;
            }
            if (id == KitIds.STORM && hook == Cmd.HOOK_STEP_BASE + Cmd.STEP_ROUND_END) {
                // dispatchCustomAttackMulti over every slot from the latched caster (active or not):
                // singles slots 0 and 2, 2-slot all four, in slot order, each with its own hash
                // keccak(keccak(rng, casterSide), slot); crit rate 0. Vacant slots miss; KO'd mons take
                // nothing.
                uint256 data = Cmd.callData(c);
                uint256 caster = (data >> 3) & 7;
                uint256 casterHash = _hash2(_rng(), caster >> 2);
                uint256 stride = _twoSlot() ? 1 : 2;
                for (uint256 slot; slot < 4; slot += stride) {
                    _push(
                        o,
                        Cmd.withRolls(
                            Cmd.attack(
                                caster,
                                slot,
                                STORM_POWER,
                                100,
                                DEFAULT_VOL,
                                uint256(Type.Lightning),
                                uint256(MoveClass.Special),
                                0,
                                0,
                                0
                            ),
                            _hash2(casterHash, slot)
                        )
                    );
                }
                uint256 duration = data & 7;
                if (duration <= 1) {
                    _removeSelf(o);
                } else {
                    _setData(o, (duration - 1) | (caster << 3));
                }
                return;
            }
            if (id == KitIds.GRAND_RESPITE) {
                if (hook == Cmd.HOOK_MOVE) {
                    uint256 bits = Cmd.callTargetBits(c);
                    if (bits == 0) {
                        return;
                    }
                    // Slot-bound: arm (or re-aim) the strike at the lowest targeted slot.
                    _push(o, Cmd.effectUpsert(KitIds.GRAND_RESPITE, 1 << Cmd.STEP_AFTER_MOVE, self, _lowestSlot(bits)));
                    return;
                }
                if (hook == Cmd.HOOK_STEP_BASE + Cmd.STEP_AFTER_MOVE) {
                    uint256 restSlot = _ownSlot(self);
                    if (restSlot == FrameLib.NO_SLOT || _moveIndex(restSlot) != NO_OP_MOVE_INDEX) {
                        return;
                    }
                    _push(
                        o,
                        Cmd.attack(
                            self,
                            Cmd.callData(c),
                            GRAND_RESPITE_POWER,
                            100,
                            DEFAULT_VOL,
                            uint256(Type.Air),
                            uint256(MoveClass.Special),
                            DEFAULT_CRIT_RATE,
                            0,
                            0
                        )
                    );
                    _removeSelf(o);
                    return;
                }
            } else if (id == KitIds.CLOUD_STRIKE && hook == Cmd.HOOK_MOVE) {
                (bool storm,) = _findEffect(KitIds.STORM, FrameLib.TARGET_GLOBAL);
                _push(
                    o,
                    Cmd.attack(
                        self,
                        _oppSlot(self),
                        storm ? CLOUD_STORM_POWER : CLOUD_POWER,
                        100,
                        DEFAULT_VOL,
                        uint256(Type.Ice),
                        uint256(MoveClass.Special),
                        DEFAULT_CRIT_RATE,
                        Cmd.FROSTBITE,
                        storm ? CLOUD_STORM_CHANCE : CLOUD_CHANCE
                    )
                );
                return;
            } else if (id == KitIds.KINGS_LEISURE) {
                if (hook == Cmd.HOOK_ABILITY) {
                    (bool armed,) = _findEffect(KitIds.KINGS_LEISURE_ARMED, self);
                    if (!armed) {
                        _push(o, Cmd.effectUpsert(KitIds.KINGS_LEISURE_ARMED, 0, self, 1));
                        _push(o, Cmd.boostAdd(self, true, Cmd.boostLane(50, false) | (Cmd.boostLane(50, false) << 32)));
                        _push(
                            o,
                            Cmd.effectAdd(
                                KitIds.KINGS_LEISURE,
                                (1 << Cmd.STEP_ROUND_END) | (1 << Cmd.STEP_ON_REMOVE) | (1 << Cmd.STEP_PRE_DAMAGE),
                                self,
                                LEISURE_DURATION
                            )
                        );
                    }
                    return;
                }
                if (hook == Cmd.HOOK_STEP_BASE + Cmd.STEP_PRE_DAMAGE) {
                    _setInflight(o, uint256(_prior(c) / 2) & 0xFFFFFFFF);
                    return;
                }
                if (hook == Cmd.HOOK_STEP_BASE + Cmd.STEP_ROUND_END) {
                    uint256 turnsLeft = Cmd.callData(c);
                    if (turnsLeft <= 1) {
                        _removeSelf(o);
                    } else {
                        _setData(o, turnsLeft - 1);
                    }
                    return;
                }
                if (hook == Cmd.HOOK_STEP_BASE + Cmd.STEP_ON_REMOVE) {
                    _push(o, Cmd.boostRemove(self, true));
                    return;
                }
            }
            revert UnknownMechanic(id, hook);
        }
    }
}
