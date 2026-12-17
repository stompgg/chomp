// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {Cmd} from "../Cmd.sol";
import {FrameLib} from "../FrameLib.sol";
import {KitBase} from "./KitBase.sol";
import {KitIds} from "./KitIds.sol";

/// @notice Nirvamma: Hard Reset (move plus its global AfterMove effect, one id as in the legacy
///         contract; one instance per caster, the caster in data bit 0), Chronoffense and Modal Bolt
///         (their per-mon KVs as lane markers), Equilibrium, and Adaptor (the inline singleton
///         ability, kind 0: PreDamage halves damage from the latched source, AfterDamage latches the
///         first damaging source). Scary Numbers is in-lane.
contract NirvammaKit is KitBase {
    uint256 private constant MATH = 11;
    uint256 private constant FIRE = 4;
    uint256 private constant ICE = 6;
    uint256 private constant LIGHTNING = 8;
    uint256 private constant PHYSICAL = 0;
    uint256 private constant NO_OP = 126;

    // Hard Reset instance data: caster side 1 | own team fired 1 | opposing team fired 1.
    uint256 private constant CASTER_BIT = 0x1;
    uint256 private constant OWN_FIRED_BIT = 0x2;
    uint256 private constant OPP_FIRED_BIT = 0x4;
    int256 private constant HP_DENOM = 8;

    function _resolve(uint256 c) internal pure override returns (Out memory o) {
        unchecked {
            uint256 id = (KitIds.NIRVAMMA << 6) | Cmd.callLocalId(c);
            uint256 hook = Cmd.callHook(c);
            uint256 self = Cmd.callSelfLane(c);
            uint256 side = self >> 2;
            if (hook == Cmd.HOOK_MOVE) {
                uint256 rec = Cmd.callRecord(c);
                if (id == KitIds.HARD_RESET) {
                    if (!_hasHardReset(side)) {
                        _push(
                            o, Cmd.effectAdd(KitIds.HARD_RESET, 1 << Cmd.STEP_AFTER_MOVE, FrameLib.TARGET_GLOBAL, side)
                        );
                    }
                    return o;
                }
                if (id == KitIds.CHRONOFFENSE) {
                    (, uint256 stored) = _findEffect(KitIds.CHRONOFFENSE_MARKER, self);
                    uint256 turn = FrameLib.turnIdOf(_core());
                    if (stored == 0) {
                        _push(o, Cmd.effectUpsert(KitIds.CHRONOFFENSE_MARKER, 0, self, turn + 1));
                        _push(
                            o,
                            Cmd.boostAdd(self, false, (Cmd.boostLane(25, true) << 48) | (Cmd.boostLane(25, true) << 16))
                        );
                        return o;
                    }
                    uint256 elapsed = turn - (stored - 1);
                    uint256 bp = elapsed * elapsed * 20;
                    if (bp > 999) {
                        bp = 999;
                    }
                    _push(o, Cmd.attack(self, _oppSlot(self), bp, 100, 10, MATH, PHYSICAL, 5, 0, 0));
                    _push(o, Cmd.effectRemove(KitIds.CHRONOFFENSE_MARKER, self));
                    return o;
                }
                if (id == KitIds.MODAL_BOLT) {
                    (, uint256 used) = _findEffect(KitIds.MODAL_BOLT_MARKER, self);
                    uint256 mode = Cmd.callPayload(c);
                    if (mode > 2 || (used >> mode) & 1 != 0) {
                        mode = 3;
                        for (uint256 i; i < 3; ++i) {
                            if ((used >> i) & 1 == 0) {
                                mode = i;
                                break;
                            }
                        }
                        if (mode == 3) {
                            return o;
                        }
                    }
                    uint256 moveType = mode == 0 ? FIRE : (mode == 1 ? ICE : LIGHTNING);
                    uint256 status = mode == 0 ? Cmd.BURN : (mode == 1 ? Cmd.FROSTBITE : Cmd.ZAP);
                    _push(
                        o,
                        Cmd.attack(
                            self,
                            _oppSlot(self),
                            FrameLib.recPower(rec),
                            100,
                            10,
                            moveType,
                            PHYSICAL,
                            5,
                            status,
                            FrameLib.recEffectChance(rec)
                        )
                    );
                    _push(o, Cmd.effectUpsert(KitIds.MODAL_BOLT_MARKER, 0, self, used | (uint256(1) << mode)));
                    return o;
                }
                if (id == KitIds.EQUILIBRIUM) {
                    uint256 opp = _oppLane(self);
                    int256 aMax = int256(FrameLib.maxHpOf(_staticS(self)));
                    int256 aDelta = FrameLib.hpDeltaOf(_lane(self));
                    int256 dMax = int256(FrameLib.maxHpOf(_staticS(opp)));
                    int256 dDelta = FrameLib.hpDeltaOf(_lane(opp));
                    int256 avg = ((aMax + aDelta) * 1000 / aMax + (dMax + dDelta) * 1000 / dMax) / 2;
                    _setPermille(o, self, aMax, aDelta, avg);
                    _setPermille(o, opp, dMax, dDelta, avg);
                    return o;
                }
            } else if (id == KitIds.HARD_RESET && hook == Cmd.HOOK_STEP_BASE + Cmd.STEP_AFTER_MOVE) {
                return _hardResetAfterMove(o, c, self, Cmd.callData(c));
            } else if (id == KitIds.ADAPTOR) {
                uint256 data = Cmd.callData(c);
                uint256 source = _compactSource(Cmd.callSource(c));
                if (hook == Cmd.HOOK_STEP_BASE + Cmd.STEP_PRE_DAMAGE) {
                    if (data == source) {
                        int256 running = int256(int32(uint32(Cmd.callPrior(c))));
                        _setInflight(o, uint256(running / 2) & 0xFFFFFFFF);
                    }
                    return o;
                }
                if (hook == Cmd.HOOK_STEP_BASE + Cmd.STEP_AFTER_DAMAGE) {
                    if (int32(uint32(Cmd.callPrior(c))) > 0 && data == 0) {
                        _setData(o, source);
                    }
                    return o;
                }
            }
            revert UnknownMechanic(id, hook);
        }
    }

    /// @dev Legacy HardReset.onAfterMove, for the acting side's active at the start of the pass.
    ///      Legacy reads state between its writes (current HP after the stamina write, which can fire
    ///      OnUpdateMonState damage; KO states after the heal / damage), so each write that a later
    ///      read can observe ends a phase: continuation 1 = after the stamina write, 2 = after the
    ///      HP write (the swap and the data update come last).
    function _hardResetAfterMove(Out memory o, uint256 c, uint256 self, uint256 ed)
        private
        pure
        returns (Out memory)
    {
        unchecked {
            uint256 side = self >> 2;
            uint256 mon = self & 3;
            uint256 phase = Cmd.callContinuation(c);
            bool isOwnTeam = side == (ed & CASTER_BIT);
            if (phase == 0) {
                // The subject is the side's active when the pass began; like the legacy hook context
                // it stays fixed for the whole pass, even after an earlier instance switched that mon out.
                if (_moveLimb(side << 1) & 0x7F != NO_OP) {
                    return o;
                }
                if (isOwnTeam ? ed & OWN_FIRED_BIT != 0 : ed & OPP_FIRED_BIT != 0) {
                    return o;
                }
                uint256 ln = _lane(self);
                if (isOwnTeam) {
                    int256 cur = int256(FrameLib.staminaOf(ln)) - int256(FrameLib.baseStaminaOf(_staticS(self)));
                    if (cur < -1) {
                        _push(o, Cmd.stamina(self, 2));
                    } else if (cur < 0) {
                        _push(o, Cmd.stamina(self, 1));
                    }
                } else if (FrameLib.staminaOf(ln) > 0) {
                    _push(o, Cmd.stamina(self, -1));
                }
                if (o.w[0] & 7 != 0) {
                    _setContinuation(o, 1);
                    return o;
                }
                phase = 1;
            }
            if (phase == 1) {
                uint256 s = _staticS(self);
                if (isOwnTeam) {
                    int256 curHp = FrameLib.hpDeltaOf(_lane(self));
                    int256 heal = int256(FrameLib.maxHpOf(s)) / HP_DENOM;
                    if (curHp + heal > 0) {
                        heal = -curHp;
                    }
                    if (heal > 0) {
                        _push(o, Cmd.hpDelta(self, heal));
                    }
                } else {
                    uint256 dmg = FrameLib.maxHpOf(s) / uint256(HP_DENOM);
                    if (dmg > 0) {
                        _push(o, Cmd.damage(self, dmg));
                    }
                }
                if (o.w[0] & 7 != 0) {
                    _setContinuation(o, 2);
                    return o;
                }
            }
            _forceSwap(o, side, mon);
            ed |= isOwnTeam ? OWN_FIRED_BIT : OPP_FIRED_BIT;
            if (ed & (OWN_FIRED_BIT | OPP_FIRED_BIT) == OWN_FIRED_BIT | OPP_FIRED_BIT) {
                _removeSelf(o);
            } else {
                _setData(o, ed);
            }
            return o;
        }
    }

    /// @dev SwitchTargetLib.findRandomNonKOed over the side's four mons from offset
    ///      keccak(rng, side), excluding the current mon (singles has no ally lane).
    function _forceSwap(Out memory o, uint256 side, uint256 current) private pure {
        unchecked {
            uint256 offset = _hash2(_rng(), side);
            for (uint256 i; i < 4; ++i) {
                uint256 candidate = (i + offset) % 4;
                if (candidate != current && !FrameLib.isKo(_lane((side << 2) | candidate))) {
                    _push(o, Cmd.switchMon(side, 0, candidate));
                    return;
                }
            }
        }
    }

    /// @dev Whether the global bucket holds a Hard Reset instance cast by `side`.
    function _hasHardReset(uint256 side) private pure returns (bool) {
        unchecked {
            uint256 b = FrameLib.GLOBAL_BUCKET;
            uint256 n = FrameLib.bucketWordsOf(_w(FrameLib.W_P1), b);
            for (uint256 k; k < n; ++k) {
                uint256 w = _w(FrameLib.W_EFFECT + 3 * b + k);
                for (uint256 j; j < 4; ++j) {
                    uint256 inst = w >> (j << 6);
                    if (
                        FrameLib.instId(inst) == KitIds.HARD_RESET
                            && FrameLib.instTarget(inst) == FrameLib.TARGET_GLOBAL
                            && FrameLib.instData(inst) & CASTER_BIT == side
                    ) {
                        return true;
                    }
                }
            }
            return false;
        }
    }

    /// @dev Equilibrium._setPermille: a direct HP write to permille of max HP, never below 1 HP.
    function _setPermille(Out memory o, uint256 l, int256 maxHp, int256 delta, int256 permille) private pure {
        unchecked {
            int256 target = maxHp * permille / 1000;
            if (target < 1) {
                target = 1;
            }
            int256 diff = target - (maxHp + delta);
            if (diff != 0) {
                _push(o, Cmd.hpDelta(l, diff));
            }
        }
    }

    /// @dev Adaptor's latched source in 30 data bits, injective over the legacy source identities: a
    ///      mechanic's id (one per legacy contract), or an in-lane move's record fields (one per
    ///      legacy inline word: effect id 3 | power 8 | stamina 3 | type 4 | class 2 | priority
    ///      offset 2 | effect chance 7, tagged by bit 29; accuracy is always 100). Never 0.
    function _compactSource(uint256 src) private pure returns (uint256) {
        unchecked {
            if (FrameLib.recKind(src) != FrameLib.KIND_INLANE) {
                return FrameLib.recId(src);
            }
            return (1 << 29) | (FrameLib.recId(src) & 7) | (FrameLib.recPower(src) << 3)
                | (FrameLib.recStamina(src) << 11) | (FrameLib.recType(src) << 14) | (FrameLib.recClass(src) << 18)
                | (((FrameLib.recPriority(src) - 3) & 3) << 20) | (FrameLib.recEffectChance(src) << 22);
        }
    }
}
