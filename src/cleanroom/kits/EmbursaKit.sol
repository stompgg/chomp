// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {
    DEFAULT_CRIT_RATE,
    DEFAULT_PRIORITY,
    DEFAULT_VOL,
    NO_OP_MOVE_INDEX,
    SWITCH_MOVE_INDEX
} from "../../Constants.sol";
import {MoveClass, Type} from "../../Enums.sol";
import {Cmd} from "../Cmd.sol";
import {FrameLib} from "../FrameLib.sol";
import {KitBase} from "./KitBase.sol";
import {KitIds} from "./KitIds.sol";

/// @notice Embursa: Honey Bribe, Set Ablaze, Heat Beacon and Q5 (all four honour the Heat Beacon side
///         marker through the MoveOrder hook), Q5's global delayed blast, and Tinderclaws.
abstract contract EmbursaKit is KitBase {
    uint256 private constant Q5_DELAY = 5;
    /// @dev Q5 data bit holding the caster's side (the side bit of the caster lane @3, see _q5Data).
    uint256 private constant Q5_SIDE_BIT = 1 << 5;
    uint256 private constant MAX_BRIBE_LEVEL = 3;

    /// @dev Tinderclaws' self-burn roll hashes this where the legacy contract hashed address(this)
    ///      (ARCHITECTURE.md 15.1): the mechanic id in production. A bundle parameter, not an
    ///      immutable, so a bundle's runtime code is fixed by its source and a roster version is
    ///      published from `type(Bundle).runtimeCode`; the parity anchor's bundle overrides it with the
    ///      legacy contract's address (test/cleanroom/ParityKitBundle.sol).
    function _tinderclawsRngDomain() internal pure virtual returns (uint256) {
        return KitIds.TINDERCLAWS;
    }

    /// @custom:solar-inline always
    function _resolveEmbursa(uint256 c, Out memory o) internal pure {
        unchecked {
            uint256 id = (KitIds.EMBURSA << 6) | Cmd.callLocalId(c);
            uint256 hook = Cmd.callHook(c);
            uint256 self = Cmd.callSelfLane(c);
            if (id == KitIds.Q5 && hook == Cmd.HOOK_STEP_BASE + Cmd.STEP_ROUND_START) {
                _q5Tick(o, Cmd.callData(c));
                return;
            }
            if (id == KitIds.SET_ABLAZE || id == KitIds.HEAT_BEACON || id == KitIds.HONEY_BRIBE || id == KitIds.Q5) {
                uint256 sideTarget = FrameLib.TARGET_SIDE0 + (self >> 2);
                (bool beacon,) = _findEffect(KitIds.HEAT_BEACON_MARKER, sideTarget);
                if (hook == Cmd.HOOK_MOVE_ORDER) {
                    _setInflight(o, beacon ? DEFAULT_PRIORITY + 1 : DEFAULT_PRIORITY);
                    return;
                }
                if (hook != Cmd.HOOK_MOVE) {
                    revert UnknownMechanic(id, hook);
                }
                uint256 rec = Cmd.callRecord(c);
                if ((id == KitIds.HONEY_BRIBE || id == KitIds.Q5) && _oppSlot(self) == FrameLib.NO_SLOT) {
                    return; // legacy: no chosen target, no move (the beacon stays)
                }
                if (id == KitIds.HONEY_BRIBE) {
                    _honeyBribe(o, self);
                    if (beacon) {
                        _push(o, Cmd.effectRemove(KitIds.HEAT_BEACON_MARKER, sideTarget));
                    }
                } else if (id == KitIds.Q5) {
                    // One live bomb per side (the instance is its own guard); a blocked cast keeps the beacon.
                    if (_hasGlobalWhere(KitIds.Q5, Q5_SIDE_BIT, (self >> 2) * Q5_SIDE_BIT)) {
                        return;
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
                    _push(o, _recAttack(self, _oppSlot(self), rec, Cmd.BURN, FrameLib.recEffectChance(rec)));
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
                return;
            }
            if (id == KitIds.TINDERCLAWS) {
                if (hook == Cmd.HOOK_STEP_BASE + Cmd.STEP_AFTER_MOVE) {
                    uint256 slot = _ownSlot(self);
                    if (slot == FrameLib.NO_SLOT) {
                        return;
                    }
                    uint256 idx = _moveIndex(slot);
                    if (idx == NO_OP_MOVE_INDEX) {
                        _push(o, Cmd.statusClear(self, Cmd.BURN));
                    } else if (idx != SWITCH_MOVE_INDEX) {
                        uint256 r = _hash4(_rng(), self >> 2, self & 3, _tinderclawsRngDomain());
                        if (r % 3 == 2) {
                            _push(o, Cmd.effectAdd(Cmd.BURN, 0, self, 0));
                        }
                    }
                    return;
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
                    return;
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
            uint256 maxHp = _maxHp(self);
            int256 cur = _hpDelta(self);
            int256 heal = _capHeal(cur, int256(maxHp / (2 * (2 ** level))));
            _push(o, Cmd.hpDelta(self, heal));
            // The target's HP is read after the self heal (a 2-slot self-target sees it).
            cur = opp == self ? cur + heal : _hpDelta(opp);
            _push(o, Cmd.hpDelta(opp, _capHeal(cur, int256(maxHp / (2 * (2 ** (level + 1)))))));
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
    function _q5Tick(Out memory o, uint256 data) private pure {
        unchecked {
            uint256 turn = data & 7;
            if (turn != Q5_DELAY) {
                _setData(o, (data & ~uint256(7)) | (turn + 1));
                return;
            }
            _push(
                o,
                Cmd.attack(
                    (data >> 3) & 7,
                    (data >> 6) & 3,
                    (data >> 8) & 0xFF,
                    100,
                    DEFAULT_VOL,
                    uint256(Type.Fire),
                    uint256(MoveClass.Special),
                    DEFAULT_CRIT_RATE,
                    0,
                    0
                )
            );
            _removeSelf(o);
        }
    }
}
