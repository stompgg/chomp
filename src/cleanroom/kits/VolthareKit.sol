// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {Cmd} from "../Cmd.sol";
import {FrameLib} from "../FrameLib.sol";
import {KitBase} from "./KitBase.sol";
import {KitIds} from "./KitIds.sol";

/// @notice Volthare: Round Trip, Mega Star Blast, Dual Shock, Quickstorm, the Preemptive Shock ability
///         and the shared Overclock battlefield effect (its only user). Electrocute is in-lane.
/// @dev Overclock is a per-side battlefield effect: its instance targets the summoner's side marker
///      (17 + side), a stepped instance in the global bucket, so it runs in every global pass in
///      insertion order exactly like the legacy global entry, and (id, side target) finds the
///      summoner's instance where legacy scanned the global list for (address, player byte).
///      Instance data keeps the legacy layout: player 8 | remaining rounds 8.
///      Quickstorm's window (the legacy QuickstormLib globalKV key) is a lane marker on the
///      Volthare, data = first acting turn + 1 (0 / missing = unset).
contract VolthareKit is KitBase {
    uint256 private constant LIGHTNING = 8;
    uint256 private constant PHYSICAL = 0;
    uint256 private constant DEFAULT_VOL = 10;
    uint256 private constant DEFAULT_CRIT = 5;

    // Mega Star Blast
    uint256 private constant MSB_BASE_ACCURACY = 60;
    uint256 private constant MSB_ZAP_ACCURACY = 30;

    // Preemptive Shock
    uint256 private constant SHOCK_POWER = 15;

    // Overclock
    uint256 private constant OVERCLOCK_DURATION = 3;
    uint256 private constant OVERCLOCK_STEPS =
        (1 << Cmd.STEP_ON_APPLY) | (1 << Cmd.STEP_ROUND_END) | (1 << Cmd.STEP_ON_REMOVE) | (1 << Cmd.STEP_SWITCH_IN);

    function _resolve(uint256 c) internal pure override returns (Out memory o) {
        unchecked {
            uint256 id = (KitIds.VOLTHARE << 6) | Cmd.callLocalId(c);
            uint256 hook = Cmd.callHook(c);
            uint256 self = Cmd.callSelfLane(c);
            uint256 side = self >> 2;
            if (hook == Cmd.HOOK_MOVE) {
                uint256 rec = Cmd.callRecord(c);
                uint256 cont = Cmd.callContinuation(c);
                if (id == KitIds.ROUND_TRIP) {
                    if (cont == 0) {
                        _push(o, _recAttack(self, rec));
                        _setContinuation(o, 1);
                    } else if (int32(uint32(Cmd.callPrior(c))) > 0) {
                        _push(o, Cmd.switchMon(side, _slotOfMon(side, self & 3) & 1, Cmd.callPayload(c)));
                    }
                    return o;
                }
                if (id == KitIds.MEGA_STAR_BLAST) {
                    if (cont == 0) {
                        if (_oppSlot(self) == FrameLib.NO_SLOT) {
                            return o; // legacy: no chosen target, no move (Overclock stays)
                        }
                        uint256 sideTarget = FrameLib.TARGET_SIDE0 + side;
                        (bool overclocked,) = _findEffect(KitIds.OVERCLOCK, sideTarget);
                        if (overclocked) {
                            _push(o, Cmd.effectRemove(KitIds.OVERCLOCK, sideTarget));
                        }
                        _push(
                            o,
                            Cmd.attack(
                                self,
                                _oppSlot(self),
                                FrameLib.recPower(rec),
                                overclocked ? 100 : MSB_BASE_ACCURACY,
                                DEFAULT_VOL,
                                FrameLib.recType(rec),
                                FrameLib.recClass(rec),
                                DEFAULT_CRIT,
                                0,
                                0
                            )
                        );
                        _setContinuation(o, 1);
                    } else if (int32(uint32(Cmd.callPrior(c))) > 0) {
                        // keccak(abi.encode(rng, side, "ZAP"))
                        if (_hashTag(_rng(), side, "ZAP", 3) % 100 < MSB_ZAP_ACCURACY) {
                            _push(o, Cmd.effectAdd(Cmd.ZAP, 0, _oppLane(self), 0));
                        }
                    }
                    return o;
                }
                if (id == KitIds.DUAL_SHOCK) {
                    _push(o, _recAttack(self, rec));
                    _push(o, Cmd.effectAdd(Cmd.ZAP, 0, self, 0));
                    // Overclock.applyOverclock: reset a live countdown in place, else summon.
                    uint256 sideTarget = FrameLib.TARGET_SIDE0 + side;
                    (bool live,) = _findEffect(KitIds.OVERCLOCK, sideTarget);
                    if (live) {
                        _push(o, Cmd.effectEdit(KitIds.OVERCLOCK, sideTarget, side | (OVERCLOCK_DURATION << 8)));
                    } else {
                        _push(o, Cmd.effectAdd(KitIds.OVERCLOCK, OVERCLOCK_STEPS, sideTarget, side));
                    }
                    return o;
                }
                if (id == KitIds.QUICKSTORM) {
                    (, uint256 anchor) = _findEffect(KitIds.QUICKSTORM_WINDOW, self);
                    if (anchor == 0 || anchor - 1 != FrameLib.turnIdOf(_core())) {
                        return o;
                    }
                    _push(o, _recAttack(self, rec));
                    uint256 opp = _oppLane(self);
                    if (opp != NO_LANE) {
                        _push(o, Cmd.effectAdd(Cmd.ZAP, 0, opp, 0));
                    }
                    return o;
                }
            } else if (id == KitIds.PREEMPTIVE_SHOCK && hook == Cmd.HOOK_ABILITY) {
                // keccak(abi.encode(tempRNG, side, mon, "PREEMPTIVE_SHOCK")): the string's offset,
                // length and padded bytes follow the three words.
                uint256 r = _rng();
                uint256 shockRng;
                assembly ("memory-safe") {
                    let p := mload(0x40)
                    mstore(p, r)
                    mstore(add(p, 0x20), side)
                    mstore(add(p, 0x40), and(self, 3))
                    mstore(add(p, 0x60), 0x80)
                    mstore(add(p, 0x80), 16)
                    mstore(add(p, 0xa0), "PREEMPTIVE_SHOCK")
                    shockRng := keccak256(p, 0xc0)
                }
                // Legacy dispatchCustomAttack: 15 power, 100 accuracy, Lightning Physical, crit 0, at
                // TargetLib.impliedSinglesTargetBits (the opposing slot 0, in every mode).
                // Its damage hash: keccak(abi.encode(shockRng, side)).
                _push(
                    o,
                    Cmd.withRolls(
                        Cmd.attack(self, (1 - side) << 1, SHOCK_POWER, 100, DEFAULT_VOL, LIGHTNING, PHYSICAL, 0, 0, 0),
                        _hash2(shockRng, side)
                    )
                );
                // Arm Quickstorm: a mon entering on turn T first acts on T + 1; store T + 2.
                _push(o, Cmd.effectUpsert(KitIds.QUICKSTORM_WINDOW, 0, self, FrameLib.turnIdOf(_core()) + 2));
                return o;
            } else if (id == KitIds.OVERCLOCK) {
                uint256 data = Cmd.callData(c);
                uint256 owner = data & 0xFF;
                if (hook == Cmd.HOOK_STEP_BASE + Cmd.STEP_ON_APPLY) {
                    // Summoned with data = side; the countdown starts here. Every occupied lane of the side.
                    _push(o, Cmd.boostAdd(_activeLane(owner), false, _overclockBoost()));
                    uint256 partner = _partnerLane(owner);
                    if (partner != NO_LANE) {
                        _push(o, Cmd.boostAdd(partner, false, _overclockBoost()));
                    }
                    _setData(o, owner | (OVERCLOCK_DURATION << 8));
                    return o;
                }
                if (hook == Cmd.HOOK_STEP_BASE + Cmd.STEP_ROUND_END) {
                    uint256 duration = data >> 8;
                    if (duration <= 1) {
                        _removeSelf(o);
                    } else {
                        _setData(o, owner | ((duration - 1) << 8));
                    }
                    return o;
                }
                if (hook == Cmd.HOOK_STEP_BASE + Cmd.STEP_ON_REMOVE) {
                    _push(o, Cmd.boostRemove(_activeLane(owner), false));
                    uint256 partner = _partnerLane(owner);
                    if (partner != NO_LANE) {
                        _push(o, Cmd.boostRemove(partner, false));
                    }
                    return o;
                }
                if (hook == Cmd.HOOK_STEP_BASE + Cmd.STEP_SWITCH_IN) {
                    if (side == owner) {
                        _push(o, Cmd.boostAdd(self, false, _overclockBoost()));
                    }
                    return o;
                }
            }
            revert UnknownMechanic(id, hook);
        }
    }

    /// @dev The record's standard attack on the opposing active (power, type and class from the record).
    function _recAttack(uint256 self, uint256 rec) private pure returns (uint256) {
        return Cmd.attack(
            self,
            _oppSlot(self),
            FrameLib.recPower(rec),
            FrameLib.recAccuracy(rec),
            DEFAULT_VOL,
            FrameLib.recType(rec),
            FrameLib.recClass(rec),
            DEFAULT_CRIT,
            0,
            0
        );
    }

    /// @dev The side's slot-1 active (2-slot), NO_LANE when vacant or in singles.
    function _partnerLane(uint256 side) private pure returns (uint256) {
        unchecked {
            if (!_twoSlot()) {
                return NO_LANE;
            }
            uint256 mon = _activeAt((side << 1) | 1);
            return mon == FrameLib.EMPTY_SLOT ? NO_LANE : (side << 2) | mon;
        }
    }

    /// @dev Temp boost: speed x1.25, special defense / 1.25 (25% divide).
    function _overclockBoost() private pure returns (uint256) {
        unchecked {
            return (Cmd.boostLane(25, false) << 48) | (Cmd.boostLane(25, true) << 64);
        }
    }

    /// @dev keccak256(abi.encode(a, b, tag)) for a string tag of `len` (<= 32) bytes.
    function _hashTag(uint256 a, uint256 b, bytes32 tag, uint256 len) private pure returns (uint256 h) {
        assembly ("memory-safe") {
            let p := mload(0x40)
            mstore(p, a)
            mstore(add(p, 0x20), b)
            mstore(add(p, 0x40), 0x60)
            mstore(add(p, 0x60), len)
            mstore(add(p, 0x80), tag)
            h := keccak256(p, 0xa0)
        }
    }
}
