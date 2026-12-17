// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {DEFAULT_CRIT_RATE, DEFAULT_VOL} from "../../Constants.sol";
import {MoveClass, Type} from "../../Enums.sol";
import {Cmd} from "../Cmd.sol";
import {FrameLib} from "../FrameLib.sol";
import {KitBase} from "./KitBase.sol";
import {KitIds} from "./KitIds.sol";

/// @notice Ekineki: Bubble Bop (two hits, the second on keccak(rng, "SECOND_HIT")), Sneak Attack
///         (a lane-target attack on any opposing party member, once per switch-in; move and its
///         switch-out effect share one id as in the legacy contract), Nine Nine Nine (the per-side
///         crit-turn KV), Overflow, and Savior Complex (once-per-game side marker).
abstract contract EkinekiKit is KitBase {
    uint256 private constant CRIT_999 = 90;
    uint256 private constant SNEAK_STAMINA = 2;
    uint256 private constant SAVIOR_BIT = 1 << 16;

    /// @custom:solar-inline always
    function _resolveEkineki(uint256 c, Out memory o) internal pure {
        unchecked {
            uint256 id = (KitIds.EKINEKI << 6) | Cmd.callLocalId(c);
            uint256 hook = Cmd.callHook(c);
            uint256 self = Cmd.callSelfLane(c);
            uint256 side = self >> 2;
            if (hook == Cmd.HOOK_MOVE) {
                uint256 rec = Cmd.callRecord(c);
                if (id == KitIds.BUBBLE_BOP) {
                    uint256 hit = _recAttackCrit(self, _oppSlot(self), rec, _critRate(side), 0, 0);
                    _push(o, hit);
                    // The second hit's damage hash: keccak(abi.encode(secondHitRng, side)), where
                    // secondHitRng = keccak(abi.encode(rng, "SECOND_HIT")).
                    _push(o, Cmd.withRolls(hit, _hash2(_hashTag1(_rng(), "SECOND_HIT", 10), side)));
                    return;
                }
                if (id == KitIds.OVERFLOW) {
                    _push(o, _recAttackCrit(self, _oppSlot(self), rec, _critRate(side), 0, 0));
                    return;
                }
                if (id == KitIds.NINE_NINE_NINE) {
                    uint256 turn = FrameLib.turnIdOf(_core());
                    uint256 marker = FrameLib.TARGET_SIDE0 + side;
                    (, uint256 d) = _findEffect(KitIds.EKINEKI_SIDE_MARKER, marker);
                    _push(o, Cmd.effectUpsert(KitIds.EKINEKI_SIDE_MARKER, 0, marker, (d & SAVIOR_BIT) | (turn + 1)));
                    return;
                }
                if (id == KitIds.SNEAK_ATTACK) {
                    (bool used,) = _findEffect(KitIds.SNEAK_ATTACK, self);
                    if (used) {
                        return;
                    }
                    uint256 target = Cmd.callPayload(c);
                    if (target < 4) {
                        _push(o, _sneakAttack(self, ((1 - side) << 2) | target, FrameLib.recPower(rec), side));
                    }
                    _push(o, Cmd.effectAdd(KitIds.SNEAK_ATTACK, 1 << Cmd.STEP_SWITCH_OUT, self, 0));
                    return;
                }
            } else if (id == KitIds.SNEAK_ATTACK) {
                if (hook == Cmd.HOOK_MOVE_STAMINA) {
                    _setInflight(o, SNEAK_STAMINA);
                    return;
                }
                if (hook == Cmd.HOOK_STEP_BASE + Cmd.STEP_SWITCH_OUT) {
                    _removeSelf(o);
                    return;
                }
            } else if (id == KitIds.SAVIOR_COMPLEX && hook == Cmd.HOOK_ABILITY) {
                (, uint256 d) = _findEffect(KitIds.EKINEKI_SIDE_MARKER, FrameLib.TARGET_SIDE0 + side);
                if (d & SAVIOR_BIT != 0) {
                    return;
                }
                uint256 kos;
                for (uint256 m; m < 4; ++m) {
                    if (FrameLib.isKo(_lane((side << 2) | m))) {
                        ++kos;
                    }
                }
                if (kos == 0) {
                    return;
                }
                uint256 pct = kos >= 3 ? 30 : (kos == 2 ? 25 : 15);
                _push(o, Cmd.boostAdd(self, false, Cmd.boostLane(pct, true) << 32));
                _push(o, Cmd.effectUpsert(KitIds.EKINEKI_SIDE_MARKER, 0, FrameLib.TARGET_SIDE0 + side, d | SAVIOR_BIT));
                return;
            }
            revert UnknownMechanic(id, hook);
        }
    }

    /// @dev NineNineNineLib._getEffectiveCritRate: 90 on the turn the side's marker names.
    function _critRate(uint256 side) private pure returns (uint256) {
        unchecked {
            (, uint256 d) = _findEffect(KitIds.EKINEKI_SIDE_MARKER, FrameLib.TARGET_SIDE0 + side);
            uint256 boostTurn = d & 0xFFFF;
            return boostTurn > 0 && boostTurn == FrameLib.turnIdOf(_core()) ? CRIT_999 : DEFAULT_CRIT_RATE;
        }
    }

    /// @dev Legacy SneakAttack: AttackCalculator._calculateDamageFromContext over the attacker's and
    ///      the (possibly benched) target's stats, then dealDamage: a lane-target ATTACK hashed as
    ///      keccak256(abi.encode(rng)), with no attacker mix. Liquid / Special, accuracy 100 (never
    ///      misses), volatility 10.
    function _sneakAttack(uint256 self, uint256 defLane, uint256 power, uint256 side) private pure returns (uint256) {
        unchecked {
            return Cmd.withRolls(
                Cmd.attack(
                    self,
                    defLane,
                    power,
                    100,
                    DEFAULT_VOL,
                    uint256(Type.Liquid),
                    uint256(MoveClass.Special),
                    _critRate(side),
                    0,
                    0
                ) | Cmd.ATTACK_TARGET_LANE,
                _hash1(_rng())
            );
        }
    }
}
