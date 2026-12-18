// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import "../../src/Constants.sol";
import {FrameLib} from "../../src/cleanroom/FrameLib.sol";
import {IMatchmaker} from "../../src/matchmaker/IMatchmaker.sol";
import {DifferentialBase} from "./DifferentialBase.sol";
import {ReplaySnapshot} from "./LegacyReplayBase.sol";

/// @notice What the doubles differentials share: the legacy doubles start, slot views of both engines
///         and the random per-slot move picker (CleanroomDoublesDifferential, CleanroomPvpRegionDifferential).
abstract contract DoublesDifferentialBase is DifferentialBase, IMatchmaker {
    // Move mix per slot: switch below 10%, rest below 20%, else a move slot at a random target.
    uint256 constant SWITCH_PCT = 10;
    uint256 constant REST_PCT = 20;

    function _startLegacyDoubles() internal returns (bytes32 key) {
        _approveMatchmaker(address(this));
        (key,) = legacy.computeBattleKey(p0, p1);
        legacy.startBattleWithMode(_doublesBattle(), BATTLE_MODE_DOUBLES);
    }

    struct Slots {
        uint256[4] actives;
        uint256 flag;
    }

    function _legacySlots(bytes32 key) internal view returns (Slots memory s) {
        uint256[4] memory a = legacy.getActiveSlots(key);
        for (uint256 i; i < 4; i++) {
            s.actives[i] = a[i] == 0xFF ? 0xF : a[i];
        }
        s.flag = legacy.getBattleContext(key).playerSwitchForTurnFlag;
    }

    function _crSlots(uint256[69] memory fr) internal pure returns (Slots memory s) {
        for (uint256 i; i < 4; i++) {
            s.actives[i] = (fr[FrameLib.W_P1] >> (FrameLib.ACTIVES_SHIFT + 4 * i)) & 0xF;
        }
        s.flag = FrameLib.flagOf(fr[FrameLib.W_CORE]);
    }

    /// @dev One slot's limb (move 8 | extra 16) for the coming turn.
    function _pickSlot(uint256 r, ReplaySnapshot memory st, Slots memory sl, uint256 slot, bool mustSwitch)
        internal
        pure
        returns (uint256)
    {
        uint256 side = slot >> 1;
        uint256 roll = r % 100;
        if (mustSwitch || roll < SWITCH_PCT) {
            uint256 target = (r >> 8) % 4;
            for (uint256 k; k < 4; k++) {
                uint256 t = (target + k) % 4;
                if (!st.ko[side * 4 + t] && t != sl.actives[slot] && t != sl.actives[slot ^ 1]) {
                    target = t;
                    break;
                }
            }
            return SWITCH_MOVE_INDEX | (target << 8);
        }
        if (roll < REST_PCT) {
            return NO_OP_MOVE_INDEX;
        }
        uint256 payload = (r >> 24) % 4;
        uint256 tr = (r >> 32) % 16;
        uint256 targetBits;
        if (tr < 9) {
            targetBits = 1 << ((side ^ 1) * 2 + (tr & 1)); // an opposing slot
        } else if (tr < 12) {
            targetBits = 1 << (slot ^ 1); // the ally
        } else if (tr < 13) {
            targetBits = 1 << slot; // self
        }
        return ((r >> 16) % 4) | ((payload | (targetBits << 12)) << 8);
    }

    /// @dev One turn's two side wire words from the current state: each slot's limb from `_pickSlot` (a
    ///      forced switch, or the opening send-in, when the slot must switch), the 80-bit salts from `r`.
    function _pairFor(uint256 r, ReplaySnapshot memory st, Slots memory sl) internal pure returns (uint256[] memory pair) {
        pair = new uint256[](2);
        for (uint256 s; s < 4; s++) {
            bool forced = sl.flag != 2 && (sl.flag & (1 << s)) != 0;
            pair[s >> 1] |= _pickSlot(_rand(r, s), st, sl, s, forced || st.turnId == 0) << ((s & 1) * 24);
        }
        pair[0] |= uint256(uint80(r >> 48)) << 48;
        pair[1] |= uint256(uint80(r >> 160)) << 48;
    }
}
