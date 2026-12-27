// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import "../../Constants.sol";
import "../../Enums.sol";

import {IEngine} from "../../IEngine.sol";
import {MoveMeta} from "../../Structs.sol";
import {IEffect} from "../../effects/IEffect.sol";
import {TargetLib} from "../../lib/TargetLib.sol";
import {IMoveSet} from "../../moves/IMoveSet.sol";

/// @notice Clears the target's stat boosts, then hits harder for each boost stack it had.
/// @dev Clearing also wipes the target's stat drops; a target with only drops keeps them.
contract Misappropriate is IMoveSet {
    uint32 public constant BASE_POWER = 60;
    uint32 public constant POWER_PER_STACK = 20;
    uint32 public constant MAX_STACKS = 3;

    function move(
        IEngine engine,
        bytes32 battleKey,
        uint256 attackerPlayerIndex,
        uint256 attackerMonIndex,
        uint256 targetBits,
        uint256 activesPacked,
        uint16,
        uint256 rng
    ) external {
        uint256 slot = TargetLib.lowestSlot(targetBits);
        if (slot == NO_SLOT) {
            return;
        }
        uint256 defMon = TargetLib.activeAt(activesPacked, slot);
        if (defMon == EMPTY_ACTIVE_LANE) {
            return;
        }
        uint256 defSide = TargetLib.sideOf(slot);
        uint256 stacks = engine.getBoostStacks(battleKey, defSide, defMon);
        if (stacks != 0) {
            engine.clearAllStatBoosts(defSide, defMon);
        }
        if (stacks > MAX_STACKS) {
            stacks = MAX_STACKS;
        }
        engine.dispatchStandardAttack(
            attackerPlayerIndex,
            attackerMonIndex,
            targetBits,
            BASE_POWER + POWER_PER_STACK * uint32(stacks),
            DEFAULT_ACCURACY,
            DEFAULT_VOL,
            Type.Math,
            MoveClass.Physical,
            DEFAULT_CRIT_RATE,
            0,
            IEffect(address(0)),
            rng
        );
    }

    function stamina(IEngine, bytes32, uint256, uint256) public pure returns (uint32) {
        return 2;
    }

    function priority(IEngine, bytes32, uint256) public pure returns (uint32) {
        return DEFAULT_PRIORITY;
    }

    function moveType(IEngine, bytes32) public pure returns (Type) {
        return Type.Math;
    }

    function moveClass(IEngine, bytes32) public pure returns (MoveClass) {
        return MoveClass.Physical;
    }

    function getMeta(IEngine engine, bytes32 battleKey, uint256 attackerPlayerIndex, uint256 attackerMonIndex)
        external
        pure
        returns (MoveMeta memory)
    {
        return MoveMeta({
            moveType: moveType(engine, battleKey),
            moveClass: moveClass(engine, battleKey),
            priority: priority(engine, battleKey, attackerPlayerIndex),
            stamina: stamina(engine, battleKey, attackerPlayerIndex, attackerMonIndex),
            basePower: BASE_POWER
        });
    }
}
