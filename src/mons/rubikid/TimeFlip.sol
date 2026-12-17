// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import "../../Constants.sol";
import "../../Enums.sol";
import {MoveMeta} from "../../Structs.sol";

import {IEngine} from "../../IEngine.sol";
import {BasicEffect} from "../../effects/BasicEffect.sol";
import {IEffect} from "../../effects/IEffect.sol";
import {TargetLib} from "../../lib/TargetLib.sol";
import {IMoveSet} from "../../moves/IMoveSet.sol";

/// @notice Reverses the turn order for the next DURATION turns: priority is mirrored and slower mons act
///         first (switches are unaffected). Recasting while it is pending or running ends it.
contract TimeFlip is IMoveSet, BasicEffect {
    uint256 public constant DURATION = 4;

    function move(IEngine engine, bytes32 battleKey, uint256, uint256, uint256, uint256, uint16, uint256) external {
        (bool exists, uint256 effectIndex,) = engine.getEffectData(battleKey, 2, 2, address(this));
        if (exists) {
            engine.removeEffect(2, 2, effectIndex);
            return;
        }
        // One extra tick: the cast turn's RoundEnd leaves DURATION turns, each reversed at its start.
        engine.addEffect(2, 2, IEffect(address(this)), bytes32(DURATION + 1));
    }

    // Steps: OnComputeOrder (by its request bit), RoundEnd, ALWAYS_APPLIES
    function getStepsBitmap() external pure override returns (uint32) {
        return ORDER_HOOK_REQUEST | 0x8004;
    }

    function onComputeOrder(IEngine, bytes32, bytes32, uint256, uint256, uint256, uint256 order)
        external
        pure
        override
        returns (uint256)
    {
        for (uint256 s; s < 4; ++s) {
            if (!TargetLib.orderExempt(order, s)) {
                order = TargetLib.withOrderPriority(order, s, SWITCH_PRIORITY - 1 - TargetLib.orderPriority(order, s));
                order = TargetLib.withOrderSlowerFirst(order, s, !TargetLib.orderSlowerFirst(order, s));
            }
        }
        return order;
    }

    function onRoundEnd(IEngine, bytes32, uint256, bytes32 extraData, uint256, uint256, uint256)
        external
        pure
        override
        returns (bytes32, bool)
    {
        uint256 remaining = uint256(extraData) - 1;
        return (bytes32(remaining), remaining == 0);
    }

    function stamina(IEngine, bytes32, uint256, uint256) public pure returns (uint32) {
        return 2;
    }

    function priority(IEngine, bytes32, uint256) public pure returns (uint32) {
        return DEFAULT_PRIORITY;
    }

    function moveType(IEngine, bytes32) public pure returns (Type) {
        return Type.Cosmic;
    }

    function moveClass(IEngine, bytes32) public pure returns (MoveClass) {
        return MoveClass.Other;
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
            basePower: 0
        });
    }
}
