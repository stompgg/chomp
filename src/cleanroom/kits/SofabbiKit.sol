// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {DEFAULT_CRIT_RATE, DEFAULT_VOL} from "../../Constants.sol";
import {MoveClass, Type} from "../../Enums.sol";
import {Cmd} from "../Cmd.sol";
import {FrameLib} from "../FrameLib.sol";
import {KitBase} from "./KitBase.sol";
import {KitIds} from "./KitIds.sol";

/// @notice Sofabbi: Gachachacha, Guest Feature, Snack Break, All In (dynamic stamina record) and Carrot
///         Harvest. Unexpected Carrot is an in-lane attack.
contract SofabbiKit is KitBase {
    uint256 private constant ALL_IN_POWER_PER_STAMINA = 30;

    function _resolve(uint256 c) internal pure override returns (Out memory o) {
        unchecked {
            uint256 id = (KitIds.SOFABBI << 6) | Cmd.callLocalId(c);
            uint256 hook = Cmd.callHook(c);
            uint256 self = Cmd.callSelfLane(c);
            uint256 side = self >> 2;
            if (hook == Cmd.HOOK_MOVE) {
                uint256 rec = Cmd.callRecord(c);
                if (id == KitIds.GACHACHACHA) {
                    // Power table (mod 210): [0..200] damage | [201..205] self-KO | [206..209] opponent KO.
                    uint256 chance = _hash2(_rng(), side) % 210;
                    uint256 opp = _oppLane(self);
                    if (opp == NO_LANE) {
                        return o; // legacy: no target slot, no move
                    }
                    if (chance <= 200) {
                        _push(o, _hit(self, _oppSlot(self), chance, uint256(Type.Cyber)));
                    } else if (chance <= 205) {
                        // The opponent's stats drive a max-HP hit on Sofabbi's own slot.
                        _push(o, _hit(opp, _ownSlot(self), FrameLib.maxHpOf(_staticS(self)), uint256(Type.Cyber)));
                    } else {
                        _push(o, _hit(self, _oppSlot(self), FrameLib.maxHpOf(_staticS(opp)), uint256(Type.Cyber)));
                    }
                    return o;
                }
                if (id == KitIds.GUEST_FEATURE) {
                    uint256 guest = Cmd.callPayload(c);
                    uint256 guestType = guest < 4 ? FrameLib.type1Of(_staticS((side << 2) | guest)) : 0;
                    _push(o, _hit(self, _oppSlot(self), FrameLib.recPower(rec), guestType));
                    return o;
                }
                if (id == KitIds.ALL_IN) {
                    // Nominal cost 1 is already paid; drain the rest for 30 power per stamina spent.
                    uint256 remaining = FrameLib.staminaOf(_lane(self));
                    if (remaining > 0) {
                        _push(o, Cmd.stamina(self, -int256(remaining)));
                    }
                    _push(
                        o, _hit(self, _oppSlot(self), (remaining + 1) * ALL_IN_POWER_PER_STAMINA, uint256(Type.Cyber))
                    );
                    return o;
                }
                if (id == KitIds.SNACK_BREAK) {
                    (, uint256 level) = _findEffect(KitIds.SNACK_LEVEL, self);
                    uint256 maxHp = FrameLib.maxHpOf(_staticS(self));
                    // Legacy: heal max HP / 2^(level+1), capped at full.
                    _push(o, Cmd.hpDelta(self, _cappedHeal(self, int256(maxHp / (2 * (2 ** level))))));
                    if (level < 3) {
                        _push(o, Cmd.effectUpsert(KitIds.SNACK_LEVEL, 0, self, level + 1));
                    }
                    return o;
                }
            } else if (id == KitIds.ALL_IN && hook == Cmd.HOOK_MOVE_STAMINA) {
                _setInflight(o, 1); // legacy AllIn.stamina()
                return o;
            } else if (id == KitIds.CARROT_HARVEST && hook == Cmd.HOOK_STEP_BASE + Cmd.STEP_ROUND_END) {
                uint256 h = _hashTag3(_rng(), side, self & 3, "CARROT_HARVEST", 14);
                if (h % 2 == 1) {
                    _push(o, Cmd.stamina(self, 1));
                }
                return o;
            }
            revert UnknownMechanic(id, hook);
        }
    }

    /// @dev A Sofabbi hit: accuracy 100, Physical, default volatility and crit rate.
    function _hit(uint256 attacker, uint256 slot, uint256 power, uint256 moveType) private pure returns (uint256) {
        return Cmd.attack(
            attacker, slot, power, 100, DEFAULT_VOL, moveType, uint256(MoveClass.Physical), DEFAULT_CRIT_RATE, 0, 0
        );
    }
}
