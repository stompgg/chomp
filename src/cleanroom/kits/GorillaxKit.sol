// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {Cmd} from "../Cmd.sol";
import {FrameLib} from "../FrameLib.sol";
import {KitBase} from "./KitBase.sol";
import {KitIds} from "./KitIds.sol";

/// @notice Gorillax: Angery. Pound Ground, Blow and Throw Pebble are in-lane; Rock Pull is not part
///         of milestone 1.
contract GorillaxKit is KitBase {
    function _resolve(uint256 c) internal pure override returns (Out memory o) {
        unchecked {
            uint256 id = (KitIds.GORILLAX << 6) | Cmd.callLocalId(c);
            uint256 hook = Cmd.callHook(c);
            if (id == KitIds.ANGERY) {
                uint256 charges = Cmd.callData(c);
                if (hook == Cmd.HOOK_STEP_BASE + Cmd.STEP_AFTER_DAMAGE) {
                    _setData(o, charges + 1);
                    return o;
                }
                if (hook == Cmd.HOOK_STEP_BASE + Cmd.STEP_ROUND_END) {
                    if (charges >= 3) {
                        uint256 self = Cmd.callSelfLane(c);
                        _push(o, Cmd.hpDelta(self, int256(FrameLib.maxHpOf(_staticS(self)) / 6)));
                        _setData(o, 0);
                    }
                    return o;
                }
            }
            revert UnknownMechanic(id, hook);
        }
    }
}
