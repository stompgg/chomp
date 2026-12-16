// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {ALWAYS_APPLIES_BIT, EMPTY_ACTIVE_LANE} from "../../Constants.sol";
import {MonStateIndexName} from "../../Enums.sol";
import {IEngine} from "../../IEngine.sol";
import {TargetLib} from "../../lib/TargetLib.sol";
import {BasicEffect} from "../BasicEffect.sol";

/// @notice Battlefield field: from turn 1 on, each live active at or above a quarter of its max HP
///         loses a quarter of its current HP at round end. The loss is a direct HP write, not
///         damage, so nothing absorbs or reacts to it as damage.
contract WitheringField is BasicEffect {
    // Steps: RoundEnd + ALWAYS_APPLIES.
    function getStepsBitmap() external pure override returns (uint32) {
        return 0x0004 | uint32(ALWAYS_APPLIES_BIT);
    }

    function onRoundEnd(
        IEngine engine,
        bytes32 battleKey,
        uint256,
        bytes32 extraData,
        uint256,
        uint256,
        uint256 activesPacked
    ) external override returns (bytes32, bool) {
        // Turn-0 latch in this effect's own extraData: the leads only just arrived.
        if (extraData == bytes32(0)) {
            return (bytes32(uint256(1)), false);
        }

        uint256 p0KOs = engine.getKOBitmap(battleKey, 0);
        uint256 p1KOs = engine.getKOBitmap(battleKey, 1);

        for (uint256 slot; slot < 4; ++slot) {
            uint256 monIndex = TargetLib.activeAt(activesPacked, slot);
            if (monIndex == EMPTY_ACTIVE_LANE) {
                continue;
            }
            uint256 side = TargetLib.sideOf(slot);
            if ((((side == 0 ? p0KOs : p1KOs) >> monIndex) & 1) != 0) {
                continue;
            }
            (uint32 maxHp, int32 hpDelta) = engine.getMonHpState(battleKey, side, monIndex);
            int32 currentHp = int32(maxHp) + hpDelta;
            if (int256(currentHp) * 4 < int256(uint256(maxHp))) {
                continue;
            }
            int32 drain = currentHp / 4;
            if (drain != 0) {
                engine.updateMonState(side, monIndex, MonStateIndexName.Hp, -drain);
            }
        }
        return (extraData, false);
    }
}
