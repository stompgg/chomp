// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {Cmd} from "../Cmd.sol";
import {FrameLib} from "../FrameLib.sol";
import {KitBase} from "./KitBase.sol";
import {KitIds} from "./KitIds.sol";

/// @notice Ekineki: Bubble Bop (two hits, the second on keccak(rng, "SECOND_HIT")), Sneak Attack
///         (a lane-target attack on any opposing party member, once per switch-in; move and its
///         switch-out effect share one id as in the legacy contract), Nine Nine Nine (the per-side
///         crit-turn KV), Overflow, and Savior Complex (once-per-game side marker).
contract EkinekiKit is KitBase {
    uint256 private constant CRIT_DEFAULT = 5;
    uint256 private constant CRIT_999 = 90;
    uint256 private constant SNEAK_STAMINA = 2;
    uint256 private constant LIQUID = 3;
    uint256 private constant SPECIAL = 1;
    uint256 private constant SAVIOR_BIT = 1 << 16;

    function _resolve(uint256 c) internal pure override returns (Out memory o) {
        unchecked {
            uint256 id = (KitIds.EKINEKI << 6) | Cmd.callLocalId(c);
            uint256 hook = Cmd.callHook(c);
            uint256 self = Cmd.callSelfLane(c);
            uint256 side = self >> 2;
            if (hook == Cmd.HOOK_MOVE) {
                uint256 rec = Cmd.callRecord(c);
                if (id == KitIds.BUBBLE_BOP) {
                    uint256 crit = _critRate(side);
                    uint256 hit = Cmd.attack(
                        self,
                        _oppSlot(self),
                        FrameLib.recPower(rec),
                        FrameLib.recAccuracy(rec),
                        10,
                        FrameLib.recType(rec),
                        FrameLib.recClass(rec),
                        crit,
                        0,
                        0
                    );
                    _push(o, hit);
                    // The second hit's damage hash: keccak(abi.encode(secondHitRng, side)).
                    _push(o, Cmd.withRolls(hit, _hash2(_secondHitRng(_rng()), side)));
                    return o;
                }
                if (id == KitIds.OVERFLOW) {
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
                            _critRate(side),
                            0,
                            0
                        )
                    );
                    return o;
                }
                if (id == KitIds.NINE_NINE_NINE) {
                    uint256 turn = FrameLib.turnIdOf(_core());
                    uint256 marker = FrameLib.TARGET_SIDE0 + side;
                    (, uint256 d) = _findEffect(KitIds.EKINEKI_SIDE_MARKER, marker);
                    _push(o, Cmd.effectUpsert(KitIds.EKINEKI_SIDE_MARKER, 0, marker, (d & SAVIOR_BIT) | (turn + 1)));
                    return o;
                }
                if (id == KitIds.SNEAK_ATTACK) {
                    (bool used,) = _findEffect(KitIds.SNEAK_ATTACK, self);
                    if (used) {
                        return o;
                    }
                    uint256 target = Cmd.callPayload(c);
                    if (target < 4) {
                        _push(o, _sneakAttack(self, ((1 - side) << 2) | target, FrameLib.recPower(rec), side));
                    }
                    _push(o, Cmd.effectAdd(KitIds.SNEAK_ATTACK, 1 << Cmd.STEP_SWITCH_OUT, self, 0));
                    return o;
                }
            } else if (id == KitIds.SNEAK_ATTACK) {
                if (hook == Cmd.HOOK_MOVE_STAMINA) {
                    _setInflight(o, SNEAK_STAMINA);
                    return o;
                }
                if (hook == Cmd.HOOK_STEP_BASE + Cmd.STEP_SWITCH_OUT) {
                    _removeSelf(o);
                    return o;
                }
            } else if (id == KitIds.SAVIOR_COMPLEX && hook == Cmd.HOOK_ABILITY) {
                (, uint256 d) = _findEffect(KitIds.EKINEKI_SIDE_MARKER, FrameLib.TARGET_SIDE0 + side);
                if (d & SAVIOR_BIT != 0) {
                    return o;
                }
                uint256 kos;
                for (uint256 m; m < 4; ++m) {
                    if (FrameLib.isKo(_lane((side << 2) | m))) {
                        ++kos;
                    }
                }
                if (kos == 0) {
                    return o;
                }
                uint256 pct = kos >= 3 ? 30 : (kos == 2 ? 25 : 15);
                _push(o, Cmd.boostAdd(self, false, Cmd.boostLane(pct, true) << 32));
                _push(o, Cmd.effectUpsert(KitIds.EKINEKI_SIDE_MARKER, 0, FrameLib.TARGET_SIDE0 + side, d | SAVIOR_BIT));
                return o;
            }
            revert UnknownMechanic(id, hook);
        }
    }

    /// @dev NineNineNineLib._getEffectiveCritRate: 90 on the turn the side's marker names.
    function _critRate(uint256 side) private pure returns (uint256) {
        unchecked {
            (, uint256 d) = _findEffect(KitIds.EKINEKI_SIDE_MARKER, FrameLib.TARGET_SIDE0 + side);
            uint256 boostTurn = d & 0xFFFF;
            return boostTurn > 0 && boostTurn == FrameLib.turnIdOf(_core()) ? CRIT_999 : CRIT_DEFAULT;
        }
    }

    /// @dev keccak256(abi.encode(rng, "SECOND_HIT")): the word, the string's offset, length and bytes.
    function _secondHitRng(uint256 r) private pure returns (uint256 h) {
        assembly ("memory-safe") {
            let p := mload(0x40)
            mstore(p, r)
            mstore(add(p, 0x20), 0x40)
            mstore(add(p, 0x40), 10)
            mstore(add(p, 0x60), "SECOND_HIT")
            h := keccak256(p, 0x80)
        }
    }

    /// @dev Legacy SneakAttack: AttackCalculator._calculateDamageFromContext over the attacker's and
    ///      the (possibly benched) target's stats, then dealDamage: a lane-target ATTACK hashed as
    ///      keccak256(abi.encode(rng)), with no attacker mix. Liquid / Special, accuracy 100 (never
    ///      misses), volatility 10.
    function _sneakAttack(uint256 self, uint256 defLane, uint256 power, uint256 side) private pure returns (uint256) {
        unchecked {
            uint256 r = _rng();
            uint256 h;
            assembly ("memory-safe") {
                mstore(0x00, r)
                h := keccak256(0x00, 0x20)
            }
            return Cmd.withRolls(
                Cmd.attack(self, defLane, power, 100, 10, LIQUID, SPECIAL, _critRate(side), 0, 0)
                    | Cmd.ATTACK_TARGET_LANE,
                h
            );
        }
    }
}
