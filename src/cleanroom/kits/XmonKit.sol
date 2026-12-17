// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {Cmd} from "../Cmd.sol";
import {FrameLib} from "../FrameLib.sol";
import {KitBase} from "./KitBase.sol";
import {KitIds} from "./KitIds.sol";

/// @notice Xmon: Contagious Slumber, Vital Siphon, Somniphobia (a global per-side coordinator plus a
///         per-mon punisher, one legacy contract in two roles), Old Vengeance (immediate hit plus a
///         global RoundEnd follow-up), Invoke Taboo (move plus its mon-local effect, one id as in the
///         legacy contract) and the inline Dreamcatcher ability.
contract XmonKit is KitBase {
    uint256 private constant COSMIC = 13;
    uint256 private constant SPECIAL = 1;
    uint256 private constant SOMNI_DURATION = 4;
    uint256 private constant OLD_VENGEANCE_POWER = 30;
    /// @dev keccak256 of the CREATE3 proxy initcode (SinglesKernel.PROXY_INITCODE_HASH).
    bytes32 private constant PROXY_INITCODE_HASH = 0x21c35dbe1b344a2488cf3321d6ce542f8e9f305544ff09e4993a62319a497c1f;

    // Somniphobia coordinator data: one 15-bit lane per caster side at bit side * 15,
    // [stack 12 @3 | remaining duration 3 @0] (legacy: [stack 8 @8 | duration 8 @0] per 16 bits).
    uint256 private constant SOMNI_LANE_BITS = 15;
    uint256 private constant SOMNI_LANE_MASK = 0x7FFF;
    uint256 private constant SOMNI_STACK_SHIFT = 3;
    uint256 private constant SOMNI_DUR_MASK = 0x7;

    function _resolve(uint256 c) internal view override returns (Out memory o) {
        unchecked {
            uint256 id = (KitIds.XMON << 6) | Cmd.callLocalId(c);
            uint256 hook = Cmd.callHook(c);
            uint256 self = Cmd.callSelfLane(c);
            uint256 side = self >> 2;
            if (hook == Cmd.HOOK_MOVE) {
                if (id == KitIds.CONTAGIOUS_SLUMBER) {
                    uint256 opp = _oppLane(self);
                    if (opp == NO_LANE) {
                        return o; // legacy: no chosen target, no move
                    }
                    _push(o, Cmd.effectAdd(Cmd.SLEEP, 0, self, 0));
                    _push(o, Cmd.effectAdd(Cmd.SLEEP, 0, opp, 0));
                    return o;
                }
                if (id == KitIds.VITAL_SIPHON) {
                    return _vitalSiphon(o, c, self);
                }
                if (id == KitIds.SOMNIPHOBIA) {
                    return _somniphobiaCast(o, self);
                }
                if (id == KitIds.OLD_VENGEANCE) {
                    uint256 rec = Cmd.callRecord(c);
                    uint256 slot = _oppSlot(self);
                    if (slot == FrameLib.NO_SLOT) {
                        return o; // legacy: no chosen target, no move
                    }
                    _push(
                        o,
                        Cmd.attack(
                            self,
                            slot,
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
                    // Armed as a global so it fires even if the caster leaves the field: target slot 3
                    // | caster side 1 @3 | caster mon 3 @4.
                    _push(
                        o,
                        Cmd.effectAdd(
                            KitIds.OLD_VENGEANCE,
                            1 << Cmd.STEP_ROUND_END,
                            FrameLib.TARGET_GLOBAL,
                            slot | (side << 3) | ((self & 3) << 4)
                        )
                    );
                    return o;
                }
                if (id == KitIds.INVOKE_TABOO) {
                    // Brand the target's submitted regular move (not a switch or a rest).
                    uint256 tSlot = _oppSlot(self);
                    if (tSlot == FrameLib.NO_SLOT) {
                        return o; // legacy: no chosen target, no move
                    }
                    uint256 idx = _moveLimb(tSlot) & 0xFF;
                    if (idx < 125) {
                        _push(
                            o,
                            Cmd.effectUpsert(
                                KitIds.INVOKE_TABOO,
                                (1 << Cmd.STEP_AFTER_MOVE) | (1 << Cmd.STEP_SWITCH_OUT),
                                _oppLane(self),
                                idx
                            )
                        );
                    }
                    return o;
                }
            } else if (
                id == KitIds.SOMNIPHOBIA
                    && (
                        hook == Cmd.HOOK_STEP_BASE + Cmd.STEP_UPDATE_STATE
                            || hook == Cmd.HOOK_STEP_BASE + Cmd.STEP_SWITCH_OUT
                            || (hook == Cmd.HOOK_STEP_BASE + Cmd.STEP_ROUND_END && self < 8)
                    )
            ) {
                // The per-mon punisher: the Somniphobia id on a lane target (the coordinator is the
                // global instance). One id for both, as legacy's one contract, so a damage source
                // check (Alchemize) sees the punisher's hits as Somniphobia's.
                if (hook == Cmd.HOOK_STEP_BASE + Cmd.STEP_UPDATE_STATE) {
                    // `self` is the mon whose stamina changed (the holder's side).
                    if (Cmd.callPayload(c) == Cmd.VAR_STAMINA && int32(uint32(Cmd.callPrior(c))) > 0) {
                        (bool exists, uint256 data) = _findEffect(KitIds.SOMNIPHOBIA, FrameLib.TARGET_GLOBAL);
                        uint256 lane = exists ? _somniLane(data, side ^ 1) : 0;
                        if (lane != 0) {
                            uint256 dmg = (FrameLib.maxHpOf(_staticS(self)) / 8) * (lane >> SOMNI_STACK_SHIFT);
                            if (dmg > 0) {
                                _push(o, Cmd.damage(self, dmg));
                            }
                        }
                    }
                    return o;
                }
                if (hook == Cmd.HOOK_STEP_BASE + Cmd.STEP_ROUND_END) {
                    (bool exists, uint256 data) = _findEffect(KitIds.SOMNIPHOBIA, FrameLib.TARGET_GLOBAL);
                    if (!exists || _somniLane(data, side ^ 1) == 0) {
                        _removeSelf(o);
                    }
                    return o;
                }
                if (hook == Cmd.HOOK_STEP_BASE + Cmd.STEP_SWITCH_OUT) {
                    _removeSelf(o);
                    return o;
                }
            } else if (id == KitIds.SOMNIPHOBIA) {
                uint256 data = Cmd.callData(c);
                if (hook == Cmd.HOOK_STEP_BASE + Cmd.STEP_SWITCH_IN) {
                    // Tag an arrival while the opposing side's lane is live.
                    if (_somniLane(data, side ^ 1) != 0) {
                        (bool tagged,) = _findEffect(KitIds.SOMNIPHOBIA, self);
                        if (!tagged) {
                            _push(o, Cmd.effectAdd(KitIds.SOMNIPHOBIA, _punisherSteps(), self, 0));
                        }
                    }
                    return o;
                }
                if (hook == Cmd.HOOK_STEP_BASE + Cmd.STEP_ROUND_END) {
                    // Count each side's lane down independently; drop once both expire.
                    uint256 updated = data;
                    for (uint256 s; s < 2; ++s) {
                        uint256 lane = _somniLane(data, s);
                        if (lane != 0) {
                            uint256 sh = s * SOMNI_LANE_BITS;
                            uint256 next = (lane & SOMNI_DUR_MASK) <= 1 ? 0 : lane - 1;
                            updated = (updated & ~(SOMNI_LANE_MASK << sh)) | (next << sh);
                        }
                    }
                    if (updated == 0) {
                        _removeSelf(o);
                    } else {
                        _setData(o, updated);
                    }
                    return o;
                }
            } else if (id == KitIds.OLD_VENGEANCE && hook == Cmd.HOOK_STEP_BASE + Cmd.STEP_ROUND_END) {
                return _oldVengeanceFollowUp(o, Cmd.callData(c));
            } else if (id == KitIds.INVOKE_TABOO) {
                if (hook == Cmd.HOOK_STEP_BASE + Cmd.STEP_AFTER_MOVE) {
                    uint256 ownSlot = _slotOfMon(side, self & 3);
                    if (ownSlot != FrameLib.NO_SLOT && _moveLimb(ownSlot) & 0xFF == Cmd.callData(c)) {
                        _push(o, Cmd.effectAdd(Cmd.SLEEP, 0, self, 0));
                    }
                    return o;
                }
                if (hook == Cmd.HOOK_STEP_BASE + Cmd.STEP_SWITCH_OUT) {
                    _removeSelf(o);
                    return o;
                }
            } else if (id == KitIds.DREAMCATCHER && hook == Cmd.HOOK_STEP_BASE + Cmd.STEP_UPDATE_STATE) {
                // Heal max HP / 16 (capped at full) whenever the changed mon gains stamina.
                if (Cmd.callPayload(c) == Cmd.VAR_STAMINA && int32(uint32(Cmd.callPrior(c))) > 0) {
                    int256 heal = int256(FrameLib.maxHpOf(_staticS(self)) / 16);
                    int256 existing = FrameLib.hpDeltaOf(_lane(self));
                    if (existing + heal > 0) {
                        heal = -existing;
                    }
                    if (heal > 0) {
                        _push(o, Cmd.hpDelta(self, heal));
                    }
                }
                return o;
            }
            revert UnknownMechanic(id, hook);
        }
    }

    /// @dev Attack, then a 50% roll to steal one stamina when it dealt damage. The roll does not depend
    ///      on the hit, so the continuation (which sees the damage) is only requested when it passes.
    function _vitalSiphon(Out memory o, uint256 c, uint256 self) private pure returns (Out memory) {
        unchecked {
            uint256 side = self >> 2;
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
                // keccak256(abi.encode(rng, side, "STAMINA_STEAL")).
                uint256 r = _rng();
                uint256 h;
                assembly ("memory-safe") {
                    let p := mload(0x40)
                    mstore(p, r)
                    mstore(add(p, 0x20), side)
                    mstore(add(p, 0x40), 0x60)
                    mstore(add(p, 0x60), 13)
                    mstore(add(p, 0x80), "STAMINA_STEAL")
                    h := keccak256(p, 0xa0)
                }
                if (h % 100 < 50) {
                    _setContinuation(o, 1);
                }
                return o;
            }
            if (int32(uint32(Cmd.callPrior(c))) > 0) {
                uint256 opp = _oppLane(self);
                if (FrameLib.staminaOf(_lane(opp)) >= 1) {
                    _push(o, Cmd.stamina(opp, -1));
                    _push(o, Cmd.stamina(self, 1));
                }
            }
            return o;
        }
    }

    function _somniphobiaCast(Out memory o, uint256 self) private pure returns (Out memory) {
        unchecked {
            uint256 side = self >> 2;
            (bool exists, uint256 data) = _findEffect(KitIds.SOMNIPHOBIA, FrameLib.TARGET_GLOBAL);
            // Bump this side's stack but keep its countdown; an expired lane restarts fresh.
            uint256 lane = _somniLane(data, side);
            lane = lane == 0 ? (uint256(1) << SOMNI_STACK_SHIFT) | SOMNI_DURATION : lane + (1 << SOMNI_STACK_SHIFT);
            uint256 sh = side * SOMNI_LANE_BITS;
            uint256 updated = (data & ~(SOMNI_LANE_MASK << sh)) | ((lane & SOMNI_LANE_MASK) << sh);
            if (exists) {
                _push(o, Cmd.effectEdit(KitIds.SOMNIPHOBIA, FrameLib.TARGET_GLOBAL, updated));
            } else {
                _push(
                    o,
                    Cmd.effectAdd(
                        KitIds.SOMNIPHOBIA,
                        (1 << Cmd.STEP_ROUND_END) | (1 << Cmd.STEP_SWITCH_IN),
                        FrameLib.TARGET_GLOBAL,
                        updated
                    )
                );
            }
            // Tag every on-field opposing mon (the coordinator's switch-in hook covers later arrivals).
            uint256 oppSide = side ^ 1;
            uint256 slots = _twoSlot() ? 2 : 1;
            for (uint256 k; k < slots; ++k) {
                uint256 mon = _activeAt((oppSide << 1) | k);
                if (mon == FrameLib.EMPTY_SLOT) {
                    continue;
                }
                uint256 opp = (oppSide << 2) | mon;
                (bool tagged,) = _findEffect(KitIds.SOMNIPHOBIA, opp);
                if (!tagged) {
                    _push(o, Cmd.effectAdd(KitIds.SOMNIPHOBIA, _punisherSteps(), opp, 0));
                }
            }
            return o;
        }
    }

    /// @dev One more hit on the stored slot per stamina point of the move its side locked in this turn,
    ///      each rolled from keccak256(abi.encode(rng, side, mon, i, "OLD_VENGEANCE")). Legacy stops once
    ///      the target is KO'd; later hits on a KO'd mon change nothing, so all of them are issued.
    function _oldVengeanceFollowUp(Out memory o, uint256 data) private view returns (Out memory) {
        unchecked {
            _removeSelf(o);
            uint256 slot = data & 7;
            uint256 casterSide = (data >> 3) & 1;
            uint256 casterMon = (data >> 4) & 7;
            uint256 defMon = _activeAt(slot);
            if (defMon == FrameLib.EMPTY_SLOT) {
                return o;
            }
            uint256 defLane = ((slot >> 1) << 2) | defMon;
            uint256 limb = _moveLimb(slot);
            uint256 idx = limb & 0xFF;
            if (idx >= 4) {
                return o; // switch, rest: no stamina spent
            }
            uint256 rec = FrameLib.recordAt(_w(FrameLib.W_STATIC_M + defLane), idx);
            if (FrameLib.recKind(rec) == FrameLib.KIND_EMPTY) {
                return o;
            }
            uint256 hits = FrameLib.recStamina(rec);
            if (hits == FrameLib.DYNAMIC_STAMINA) {
                hits = _dynamicStamina(rec, defLane, (limb >> 8) & 0xFFF);
            }
            if (hits > Cmd.MAX_COMMANDS) {
                hits = Cmd.MAX_COMMANDS;
            }
            uint256 r = _rng();
            uint256 attacker = (casterSide << 2) | casterMon;
            for (uint256 i; i < hits; ++i) {
                uint256 h;
                assembly ("memory-safe") {
                    let p := mload(0x40)
                    mstore(p, r)
                    mstore(add(p, 0x20), casterSide)
                    mstore(add(p, 0x40), casterMon)
                    mstore(add(p, 0x60), i)
                    mstore(add(p, 0x80), 0xa0)
                    mstore(add(p, 0xa0), 13)
                    mstore(add(p, 0xc0), "OLD_VENGEANCE")
                    let hitRng := keccak256(p, 0xe0)
                    // The damage hash: keccak256(abi.encode(hitRng, attackerSide)).
                    mstore(p, hitRng)
                    mstore(add(p, 0x20), casterSide)
                    h := keccak256(p, 0x40)
                }
                _push(
                    o,
                    Cmd.withRolls(Cmd.attack(attacker, slot, OLD_VENGEANCE_POWER, 100, 10, COSMIC, SPECIAL, 5, 0, 0), h)
                );
            }
            return o;
        }
    }

    /// @dev A dynamic-stamina move's current cost, from its own kit's HOOK_MOVE_STAMINA answer over the
    ///      same frame (the kernel asks the same question before the move runs). The kit address is
    ///      derived from the calling engine like SinglesKernel.kitAddress.
    function _dynamicStamina(uint256 rec, uint256 lane, uint256 payload) private view returns (uint256 cost) {
        unchecked {
            uint256 mech = FrameLib.recId(rec);
            uint256 kitId = mech >> 6;
            uint256 callWord = Cmd.packCall(
                Cmd.HOOK_MOVE_STAMINA,
                mech & 63,
                lane,
                Cmd.sideSlot(lane),
                uint256(1) << ((1 - (lane >> 2)) << 1),
                payload,
                0,
                rec
            );
            bool ok;
            uint256 hdr;
            uint256 len = FrameLib.CALL_LEN;
            assembly ("memory-safe") {
                let m := mload(0x40)
                mstore(0x00, caller())
                mstore8(0x0b, 0xff)
                mstore(0x20, kitId)
                mstore(0x40, PROXY_INITCODE_HASH)
                mstore(0x14, keccak256(0x0b, 0x55))
                mstore(0x40, m)
                mstore(0x00, 0xd694)
                mstore8(0x34, 0x01)
                let kit := and(keccak256(0x1e, 0x17), 0xffffffffffffffffffffffffffffffffffffffff)
                calldatacopy(m, 0, len)
                mstore(m, callWord)
                ok := staticcall(gas(), kit, m, len, m, 0x20)
                hdr := mload(m)
            }
            if (!ok) {
                revert UnknownMechanic(mech, Cmd.HOOK_MOVE_STAMINA);
            }
            cost = Cmd.hdrInflight(hdr);
        }
    }

    function _punisherSteps() private pure returns (uint256) {
        return (1 << Cmd.STEP_ROUND_END) | (1 << Cmd.STEP_SWITCH_OUT) | (1 << Cmd.STEP_UPDATE_STATE);
    }

    function _somniLane(uint256 data, uint256 casterSide) private pure returns (uint256) {
        unchecked {
            return (data >> (casterSide * SOMNI_LANE_BITS)) & SOMNI_LANE_MASK;
        }
    }
}
