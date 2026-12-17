// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {Cmd} from "../Cmd.sol";
import {FrameLib} from "../FrameLib.sol";
import {KitBase} from "./KitBase.sol";
import {KitIds} from "./KitIds.sol";

/// @notice Sofabbi: Gachachacha, Guest Feature, Snack Break, All In (dynamic stamina record) and Carrot
///         Harvest. Unexpected Carrot is an in-lane attack.
contract SofabbiKit is KitBase {
    uint256 private constant CYBER = 12;
    uint256 private constant PHYSICAL = 0;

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
                        _push(o, Cmd.attack(self, _oppSlot(self), chance, 100, 10, CYBER, PHYSICAL, 5, 0, 0));
                    } else if (chance <= 205) {
                        // The opponent's stats drive a max-HP hit on Sofabbi's own slot.
                        uint256 power = FrameLib.maxHpOf(_staticS(self));
                        _push(o, Cmd.attack(opp, _slotOfMon(side, self & 3), power, 100, 10, CYBER, PHYSICAL, 5, 0, 0));
                    } else {
                        uint256 power = FrameLib.maxHpOf(_staticS(opp));
                        _push(o, Cmd.attack(self, _oppSlot(self), power, 100, 10, CYBER, PHYSICAL, 5, 0, 0));
                    }
                    return o;
                }
                if (id == KitIds.GUEST_FEATURE) {
                    uint256 guest = Cmd.callPayload(c);
                    uint256 guestType = guest < 4 ? FrameLib.type1Of(_staticS((side << 2) | guest)) : 0;
                    _push(
                        o,
                        Cmd.attack(self, _oppSlot(self), FrameLib.recPower(rec), 100, 10, guestType, PHYSICAL, 5, 0, 0)
                    );
                    return o;
                }
                if (id == KitIds.ALL_IN) {
                    // Nominal cost 1 is already paid; drain the rest for 30 power per stamina spent.
                    uint256 remaining = FrameLib.staminaOf(_lane(self));
                    if (remaining > 0) {
                        _push(o, Cmd.stamina(self, -int256(remaining)));
                    }
                    _push(o, Cmd.attack(self, _oppSlot(self), (remaining + 1) * 30, 100, 10, CYBER, PHYSICAL, 5, 0, 0));
                    return o;
                }
                if (id == KitIds.SNACK_BREAK) {
                    (, uint256 level) = _findEffect(KitIds.SNACK_LEVEL, self);
                    uint256 maxHp = FrameLib.maxHpOf(_staticS(self));
                    // Legacy: heal max HP / 2^(level+1), capped so the delta does not go above zero.
                    int256 delta = FrameLib.hpDeltaOf(_lane(self));
                    int256 heal = int256(maxHp / (2 * (2 ** level)));
                    if (delta + heal > 0) {
                        heal = -delta;
                    }
                    _push(o, Cmd.hpDelta(self, heal));
                    if (level < 3) {
                        _push(o, Cmd.effectUpsert(KitIds.SNACK_LEVEL, 0, self, level + 1));
                    }
                    return o;
                }
            } else if (id == KitIds.ALL_IN && hook == Cmd.HOOK_MOVE_STAMINA) {
                _setInflight(o, 1); // legacy AllIn.stamina()
                return o;
            } else if (id == KitIds.CARROT_HARVEST && hook == Cmd.HOOK_STEP_BASE + Cmd.STEP_ROUND_END) {
                // keccak(abi.encode(rng, side, mon, "CARROT_HARVEST")): three words, the string's offset,
                // its length and its padded bytes.
                uint256 r = _rng();
                uint256 h;
                assembly ("memory-safe") {
                    let p := mload(0x40)
                    mstore(p, r)
                    mstore(add(p, 0x20), side)
                    mstore(add(p, 0x40), and(self, 3))
                    mstore(add(p, 0x60), 0x80)
                    mstore(add(p, 0x80), 14)
                    mstore(add(p, 0xa0), "CARROT_HARVEST")
                    h := keccak256(p, 0xc0)
                }
                if (h % 2 == 1) {
                    _push(o, Cmd.stamina(self, 1));
                }
                return o;
            }
            revert UnknownMechanic(id, hook);
        }
    }
}
