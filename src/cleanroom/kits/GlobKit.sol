// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {Cmd} from "../Cmd.sol";
import {FrameLib} from "../FrameLib.sol";
import {KitBase} from "./KitBase.sol";
import {KitIds} from "./KitIds.sol";

/// @notice Glob: Holy Molt (dynamic stamina from its per-mon cast counter), Get Slippery and Chosen One
///         (a once-per-battle bless at switch-in). Water Claw and Holy Water Claw are in-lane attacks.
contract GlobKit is KitBase {
    uint256 private constant MAX_STAMINA_COST = 3;
    int256 private constant HP_DENOM = 2;

    function _resolve(uint256 c) internal pure override returns (Out memory o) {
        unchecked {
            uint256 id = (KitIds.GLOB << 6) | Cmd.callLocalId(c);
            uint256 hook = Cmd.callHook(c);
            uint256 self = Cmd.callSelfLane(c);
            if (id == KitIds.HOLY_MOLT) {
                (, uint256 casts) = _findEffect(KitIds.MOLT_COUNT, self);
                if (hook == Cmd.HOOK_MOVE_STAMINA) {
                    // Read before the deduction: the count of prior casts.
                    _setInflight(o, casts);
                    return o;
                }
                if (hook == Cmd.HOOK_MOVE) {
                    // HP loss (updateMonState), not damage, so the blessing cannot absorb it.
                    int256 currentHp = int256(FrameLib.maxHpOf(_staticS(self))) + FrameLib.hpDeltaOf(_lane(self));
                    _push(o, Cmd.hpDelta(self, -(currentHp / HP_DENOM)));
                    _push(o, Cmd.effectAdd(Cmd.BLESSED, 0, self, 0));
                    if (casts < MAX_STAMINA_COST) {
                        _push(o, Cmd.effectUpsert(KitIds.MOLT_COUNT, 0, self, casts + 1));
                    }
                    return o;
                }
            } else if (id == KitIds.GET_SLIPPERY && hook == Cmd.HOOK_MOVE) {
                // Temp x1.5 attack and speed.
                _push(o, Cmd.boostAdd(self, false, Cmd.boostLane(50, true) | (Cmd.boostLane(50, true) << 64)));
                return o;
            } else if (id == KitIds.CHOSEN_ONE && hook == Cmd.HOOK_ABILITY) {
                (bool done,) = _findEffect(KitIds.CHOSEN_ONE_MARKER, self);
                if (!done) {
                    _push(o, Cmd.effectAdd(Cmd.BLESSED, 0, self, 0));
                    _push(o, Cmd.effectUpsert(KitIds.CHOSEN_ONE_MARKER, 0, self, 1));
                }
                return o;
            }
            revert UnknownMechanic(id, hook);
        }
    }
}
