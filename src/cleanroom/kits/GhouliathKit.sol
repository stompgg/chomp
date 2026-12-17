// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {Cmd} from "../Cmd.sol";
import {FrameLib} from "../FrameLib.sol";
import {KitBase} from "./KitBase.sol";
import {KitIds} from "./KitIds.sol";

/// @notice Ghouliath: Eternal Grudge, Infernal Flame, Wither Away, Grave Affliction and Rise From The
///         Grave. Osteoporosis is an in-lane attack.
/// @dev Rise From The Grave is one legacy contract in three roles: the once-per-game globalKV key
///      (a lane marker), the mon-local AfterDamage watcher (the ability id) and the global revival
///      countdown (data: max HP << 5 | turns left << 3 | lane). The countdown carries the mon's max
///      HP because the revived mon is benched by then, and a benched STATIC word is not loaded.
contract GhouliathKit is KitBase {
    uint256 private constant REVIVAL_DELAY = 3;

    function _resolve(uint256 c) internal pure override returns (Out memory o) {
        unchecked {
            uint256 id = (KitIds.GHOULIATH << 6) | Cmd.callLocalId(c);
            uint256 hook = Cmd.callHook(c);
            uint256 self = Cmd.callSelfLane(c);
            if (hook == Cmd.HOOK_MOVE) {
                uint256 rec = Cmd.callRecord(c);
                uint256 opp = _oppLane(self);
                if ((id == KitIds.ETERNAL_GRUDGE || id == KitIds.GRAVE_AFFLICTION) && opp == NO_LANE) {
                    return o; // legacy: no target slot, no move
                }
                if (id == KitIds.ETERNAL_GRUDGE) {
                    // Temp /50% attack and special attack on the target, then KO self with exactly
                    // its current HP (max HP + signed delta).
                    _push(o, Cmd.boostAdd(opp, false, Cmd.boostLane(50, false) | (Cmd.boostLane(50, false) << 32)));
                    _push(o, Cmd.damage(self, _currentHp(self)));
                    return o;
                }
                if (id == KitIds.INFERNAL_FLAME || id == KitIds.WITHER_AWAY) {
                    bool wither = id == KitIds.WITHER_AWAY;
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
                            wither ? Cmd.PANIC : Cmd.BURN,
                            wither ? 100 : FrameLib.recEffectChance(rec)
                        )
                    );
                    if (wither) {
                        _push(o, Cmd.effectAdd(Cmd.PANIC, 0, self, 0));
                    }
                    return o;
                }
                if (id == KitIds.GRAVE_AFFLICTION) {
                    if (FrameLib.statusOf(_lane(opp)) == 0) {
                        return o;
                    }
                    // Both current HPs are read before either hit lands.
                    uint256 a = _currentHp(self) / 2;
                    uint256 d = _currentHp(opp) / 2;
                    _push(o, Cmd.damage(self, a));
                    _push(o, Cmd.damage(opp, d));
                    return o;
                }
            } else if (id == KitIds.RISE_FROM_THE_GRAVE) {
                if (hook == Cmd.HOOK_ABILITY) {
                    (bool used,) = _findEffect(KitIds.RISE_FROM_THE_GRAVE_USED, self);
                    if (!used) {
                        _push(o, Cmd.effectAdd(KitIds.RISE_FROM_THE_GRAVE_USED, 0, self, 1));
                        _push(
                            o,
                            Cmd.effectAdd(
                                KitIds.RISE_FROM_THE_GRAVE,
                                (1 << Cmd.STEP_ROUND_END) | (1 << Cmd.STEP_AFTER_DAMAGE),
                                self,
                                0
                            )
                        );
                    }
                    return o;
                }
                if (hook == Cmd.HOOK_STEP_BASE + Cmd.STEP_AFTER_DAMAGE) {
                    // `self` is the damaged side's active mon (the legacy singles pipeline).
                    if (FrameLib.isKo(_lane(self))) {
                        _push(
                            o,
                            Cmd.effectAdd(
                                KitIds.RISE_FROM_THE_GRAVE_REVIVE,
                                1 << Cmd.STEP_ROUND_END,
                                FrameLib.TARGET_GLOBAL,
                                (FrameLib.maxHpOf(_staticS(self)) << 5) | (REVIVAL_DELAY << 3) | self
                            )
                        );
                        _removeSelf(o);
                    }
                    return o;
                }
                if (hook == Cmd.HOOK_STEP_BASE + Cmd.STEP_ROUND_END) {
                    return o; // the mon-local role does nothing at round end
                }
            } else if (id == KitIds.RISE_FROM_THE_GRAVE_REVIVE && hook == Cmd.HOOK_STEP_BASE + Cmd.STEP_ROUND_END) {
                uint256 data = Cmd.callData(c);
                uint256 turnsLeft = (data >> 3) & 3;
                uint256 lane = data & 7;
                if (turnsLeft == 1) {
                    // Revive, then shift HP to exactly 1.
                    int256 cur = int256(data >> 5) + FrameLib.hpDeltaOf(_lane(lane));
                    _push(o, Cmd.setKo(lane, false));
                    _push(o, Cmd.hpDelta(lane, 1 - cur));
                    _removeSelf(o);
                } else {
                    _setData(o, data - (1 << 3));
                }
                return o;
            }
            revert UnknownMechanic(id, hook);
        }
    }

    /// @dev Legacy getMonCurrentValue(Hp), floored at 0 (a live mon's is always positive).
    function _currentHp(uint256 l) private pure returns (uint256) {
        unchecked {
            int256 cur = int256(FrameLib.maxHpOf(_staticS(l))) + FrameLib.hpDeltaOf(_lane(l));
            return cur > 0 ? uint256(cur) : 0;
        }
    }
}
