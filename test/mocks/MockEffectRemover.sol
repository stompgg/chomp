// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import "../../src/Constants.sol";
import "../../src/Enums.sol";
import "../../src/Structs.sol";

import {IEngine} from "../../src/IEngine.sol";
import {TargetLib} from "../../src/lib/TargetLib.sol";

import {MockMove} from "./MockMove.sol";

/**
 * Mock move that removes an effect from a target mon.
 * The effect's slot index is passed as extraData. Targets the opponent's active mon.
 */
contract MockEffectRemover is MockMove(Type.None, MoveClass.Other, 0, DEFAULT_PRIORITY) {
    function move(
        IEngine engine,
        bytes32 battleKey,
        uint256 attackerPlayerIndex,
        uint256,
        uint256 targetBits,
        uint256 activesPacked,
        uint16 extraData,
        uint256
    ) external {
        uint256 defenderMonIndex = TargetLib.activeAt(activesPacked, TargetLib.lowestSlot(targetBits));
        // extraData is the slot index of the effect to remove (from getEffects).
        uint256 slotIndex = uint256(extraData);

        // Target the opponent's active mon
        uint256 targetPlayerIndex = 1 - attackerPlayerIndex;

        // Verify the slot is still occupied at this index before removing
        (EffectInstance[] memory effects, uint256[] memory indices) =
            engine.getEffects(battleKey, targetPlayerIndex, defenderMonIndex);
        for (uint256 i = 0; i < indices.length; i++) {
            if (indices[i] == slotIndex) {
                if (address(effects[i].effect) != address(0)) {
                    engine.removeEffect(targetPlayerIndex, defenderMonIndex, slotIndex);
                }
                break;
            }
        }
    }
}
