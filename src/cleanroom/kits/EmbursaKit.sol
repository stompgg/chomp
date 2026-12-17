// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {Cmd} from "../Cmd.sol";
import {FrameLib} from "../FrameLib.sol";
import {KitBase} from "./KitBase.sol";
import {KitIds} from "./KitIds.sol";

/// @notice Embursa: Honey Bribe, Set Ablaze, Heat Beacon and Q5 (all four honour the Heat Beacon side
///         marker through the MoveOrder hook), Q5's global delayed blast, and Tinderclaws.
contract EmbursaKit is KitBase {
    uint256 private constant FIRE = 4;
    uint256 private constant SPECIAL = 1;
    uint256 private constant Q5_DELAY = 5;
    uint256 private constant MAX_BRIBE_LEVEL = 3;

    /// @dev Tinderclaws' self-burn roll hashes this where the legacy contract hashed address(this)
    ///      (ARCHITECTURE.md 15.1). The parity anchor sets it to the legacy deployment's address.
    address public immutable RNG_DOMAIN;

    constructor(address rngDomain) {
        RNG_DOMAIN = rngDomain;
    }

    function _resolve(uint256 c) internal view override returns (Out memory o) {
        unchecked {
            uint256 id = (KitIds.EMBURSA << 6) | Cmd.callLocalId(c);
            uint256 hook = Cmd.callHook(c);
            uint256 self = Cmd.callSelfLane(c);
            if (id == KitIds.Q5 && hook == Cmd.HOOK_STEP_BASE + Cmd.STEP_ROUND_START) {
                return _q5Tick(o, Cmd.callData(c));
            }
            if (id == KitIds.SET_ABLAZE || id == KitIds.HEAT_BEACON || id == KitIds.HONEY_BRIBE || id == KitIds.Q5) {
                uint256 sideTarget = FrameLib.TARGET_SIDE0 + (self >> 2);
                (bool beacon,) = _findEffect(KitIds.HEAT_BEACON_MARKER, sideTarget);
                if (hook == Cmd.HOOK_MOVE_ORDER) {
                    _setInflight(o, beacon ? 4 : 3);
                    return o;
                }
                if (hook != Cmd.HOOK_MOVE) {
                    revert UnknownMechanic(id, hook);
                }
                uint256 rec = Cmd.callRecord(c);
                if ((id == KitIds.HONEY_BRIBE || id == KitIds.Q5) && _oppSlot(self) == FrameLib.NO_SLOT) {
                    return o; // legacy: no chosen target, no move (the beacon stays)
                }
                if (id == KitIds.HONEY_BRIBE) {
                    _honeyBribe(o, self);
                    if (beacon) {
                        _push(o, Cmd.effectRemove(KitIds.HEAT_BEACON_MARKER, sideTarget));
                    }
                } else if (id == KitIds.Q5) {
                    // One live bomb per side (the instance is its own guard); a blocked cast keeps the beacon.
                    if (_q5Armed(self >> 2)) {
                        return o;
                    }
                    _push(
                        o,
                        Cmd.effectAdd(
                            KitIds.Q5,
                            1 << Cmd.STEP_ROUND_START,
                            FrameLib.TARGET_GLOBAL,
                            _q5Data(1, self, _oppSlot(self), FrameLib.recPower(rec))
                        )
                    );
                    if (beacon) {
                        _push(o, Cmd.effectRemove(KitIds.HEAT_BEACON_MARKER, sideTarget));
                    }
                } else if (id == KitIds.SET_ABLAZE) {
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
                            Cmd.BURN,
                            FrameLib.recEffectChance(rec)
                        )
                    );
                    if (beacon) {
                        _push(o, Cmd.effectRemove(KitIds.HEAT_BEACON_MARKER, sideTarget));
                    }
                } else {
                    uint256 opp = _oppLane(self);
                    if (FrameLib.statusOf(_lane(self)) == Cmd.BURN && opp != NO_LANE) {
                        _push(o, Cmd.effectAdd(Cmd.BURN, 0, opp, 0));
                    }
                    _push(o, Cmd.effectUpsert(KitIds.HEAT_BEACON_MARKER, 0, sideTarget, 1));
                }
                return o;
            }
            if (id == KitIds.TINDERCLAWS) {
                uint256 side = self >> 2;
                uint256 mon = self & 3;
                if (hook == Cmd.HOOK_STEP_BASE + Cmd.STEP_AFTER_MOVE) {
                    uint256 slot = _slotOfMon(side, mon);
                    if (slot == FrameLib.NO_SLOT) {
                        return o;
                    }
                    uint256 idx = _moveLimb(slot) & 0xFF;
                    if (idx == 126) {
                        _push(o, Cmd.statusClear(self, Cmd.BURN));
                    } else if (idx != 125) {
                        uint256 r = _hash4(_rng(), side, mon, uint256(uint160(RNG_DOMAIN)));
                        if (r % 3 == 2) {
                            _push(o, Cmd.effectAdd(Cmd.BURN, 0, self, 0));
                        }
                    }
                    return o;
                }
                if (hook == Cmd.HOOK_STEP_BASE + Cmd.STEP_ROUND_END) {
                    bool burned = FrameLib.statusOf(_lane(self)) == Cmd.BURN;
                    bool boosted = Cmd.callData(c) == 1;
                    if (burned && !boosted) {
                        _push(o, Cmd.boostAdd(self, true, Cmd.boostLane(50, true) << 32));
                        _setData(o, 1);
                    } else if (!burned && boosted) {
                        _push(o, Cmd.boostRemove(self, true));
                        _setData(o, 0);
                    }
                    return o;
                }
            }
            revert UnknownMechanic(id, hook);
        }
    }

    /// @dev Heal self by max HP / 2^(level+1) and the opposing active by Embursa's max HP / 2^(level+2),
    ///      each capped at full, halve the opponent's special defense (temp) and raise the bribe level.
    ///      Legacy reads the target's HP after the self heal; no roster hook moves it in between.
    function _honeyBribe(Out memory o, uint256 self) private pure {
        unchecked {
            uint256 opp = _oppLane(self);
            (, uint256 level) = _findEffect(KitIds.BRIBE_LEVEL, self);
            uint256 maxHp = FrameLib.maxHpOf(_staticS(self));
            int256 heal = int256(maxHp / (2 * (2 ** level)));
            int256 cur = FrameLib.hpDeltaOf(_lane(self));
            if (cur + heal > 0) {
                heal = -cur;
            }
            _push(o, Cmd.hpDelta(self, heal));
            // The target's HP is read after the self heal (a 2-slot self-target sees it).
            cur = opp == self ? cur + heal : FrameLib.hpDeltaOf(_lane(opp));
            heal = int256(maxHp / (2 * (2 ** (level + 1))));
            if (cur + heal > 0) {
                heal = -cur;
            }
            _push(o, Cmd.hpDelta(opp, heal));
            _push(o, Cmd.boostAdd(opp, false, Cmd.boostLane(50, false) << 48));
            if (level < MAX_BRIBE_LEVEL) {
                _push(o, Cmd.effectUpsert(KitIds.BRIBE_LEVEL, 0, self, level + 1));
            }
        }
    }

    /// @dev Q5 data: turn 3 | caster lane 3 @3 (side at bit 5) | target slot 2 @6 | power 8 @8.
    function _q5Data(uint256 turn, uint256 lane, uint256 slot, uint256 power) private pure returns (uint256) {
        unchecked {
            return turn | (lane << 3) | (slot << 6) | (power << 8);
        }
    }

    /// @dev RoundStart: count up to the delay, then blast the stored slot with the caster's stats (the
    ///      caster may be benched or KO'd by now) and drop the instance, freeing the side's guard.
    function _q5Tick(Out memory o, uint256 data) private pure returns (Out memory) {
        unchecked {
            uint256 turn = data & 7;
            if (turn != Q5_DELAY) {
                _setData(o, (data & ~uint256(7)) | (turn + 1));
                return o;
            }
            _push(o, Cmd.attack((data >> 3) & 7, (data >> 6) & 3, (data >> 8) & 0xFF, 100, 10, FIRE, SPECIAL, 5, 0, 0));
            _removeSelf(o);
            return o;
        }
    }

    /// @dev Whether the global bucket holds a live Q5 cast by `side`.
    function _q5Armed(uint256 side) private pure returns (bool armed) {
        uint256 n = FrameLib.bucketWordsOf(_w(FrameLib.W_P1), FrameLib.GLOBAL_BUCKET);
        uint256 want = KitIds.Q5 | (FrameLib.TARGET_GLOBAL << 28);
        for (uint256 k; k < n && !armed; ++k) {
            uint256 w = _w(FrameLib.W_EFFECT + 3 * FrameLib.GLOBAL_BUCKET + k);
            for (uint256 j; j < 4; ++j) {
                uint256 inst = (w >> (j << 6)) & FrameLib.REC_MASK;
                if (inst & (0xFFFF | (uint256(0x1F) << 28)) == want && (FrameLib.instData(inst) >> 5) & 1 == side) {
                    armed = true;
                    break;
                }
            }
        }
    }
}
