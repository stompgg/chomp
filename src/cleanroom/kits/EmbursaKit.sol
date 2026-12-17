// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {Cmd} from "../Cmd.sol";
import {FrameLib} from "../FrameLib.sol";
import {KitBase} from "./KitBase.sol";
import {KitIds} from "./KitIds.sol";

/// @notice Embursa: Set Ablaze, Heat Beacon (both honour the Heat Beacon side marker through the
///         MoveOrder hook) and Tinderclaws. Honey Bribe and Q5 are not part of milestone 1.
contract EmbursaKit is KitBase {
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
            if (id == KitIds.SET_ABLAZE || id == KitIds.HEAT_BEACON) {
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
                if (id == KitIds.SET_ABLAZE) {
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
}
