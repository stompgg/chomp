// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {IEngine} from "../IEngine.sol";
import {RNGLib} from "./RNGLib.sol";

library SwitchTargetLib {
    /// The living benched mons a slot may switch to, as a bitmask over the roster, and the slot's roster
    /// range (in Multi, its seat's quarter). `activeA` / `activeB` are the side's two lanes, in any order;
    /// pass EMPTY_ACTIVE_LANE for a vacant one.
    function benchMask(
        IEngine engine,
        bytes32 battleKey,
        uint256 playerIndex,
        uint256 slotIndex,
        uint256 activeA,
        uint256 activeB
    ) internal view returns (uint256 mask, uint256 lo, uint256 hi) {
        uint256 koBitmap;
        (lo, hi, koBitmap) = engine.getSlotSwitchWindow(battleKey, playerIndex, slotIndex);
        mask = ((1 << hi) - (1 << lo)) & ~(koBitmap | (1 << activeA) | (1 << activeB));
    }

    /// A random member of `benchMask` for the given slot, found by walking its roster range from a random
    /// offset, or -1 if the bench is empty.
    function findRandomNonKOed(
        IEngine engine,
        bytes32 battleKey,
        uint256 playerIndex,
        uint256 slotIndex,
        uint256 currentMonIndex,
        uint256 allyMonIndex,
        uint256 rng
    ) internal view returns (int32) {
        // Mix in target player index to break symmetry on mirror matchups
        uint256 offset = RNGLib.mixForAttacker(rng, playerIndex);
        (uint256 mask, uint256 lo, uint256 hi) =
            benchMask(engine, battleKey, playerIndex, slotIndex, currentMonIndex, allyMonIndex);
        uint256 span = hi - lo;
        for (uint256 i; i < span; ++i) {
            uint256 candidate = lo + ((i + offset) % span);
            if ((mask >> candidate) & 1 != 0) {
                return int32(int256(candidate));
            }
        }
        return -1;
    }
}
