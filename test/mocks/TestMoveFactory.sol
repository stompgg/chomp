// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {MoveClass, Type} from "../../src/Enums.sol";
import {IEngine} from "../../src/IEngine.sol";
import {TargetLib} from "../../src/lib/TargetLib.sol";
import {IMoveSet} from "../../src/moves/IMoveSet.sol";

import {MockMove} from "./MockMove.sol";

contract TestMove is MockMove {
    int32 private _damage;

    constructor(MoveClass moveClassToUse, Type moveTypeToUse, uint32 staminaCost, int32 damage)
        MockMove(moveTypeToUse, moveClassToUse, staminaCost, 1)
    {
        _damage = damage;
    }

    function move(
        IEngine engine,
        bytes32,
        uint256 attackerPlayerIndex,
        uint256,
        uint256 targetBits,
        uint256 activesPacked,
        uint16,
        uint256
    ) external {
        uint256 defenderMonIndex = TargetLib.activeAt(activesPacked, TargetLib.lowestSlot(targetBits));
        uint256 opponentIndex = (attackerPlayerIndex + 1) % 2;
        engine.dealDamage(opponentIndex, defenderMonIndex, _damage);
    }
}

contract TestMoveFactory {
    function createMove(MoveClass moveClassToUse, Type moveTypeToUse, uint32 staminaCost, int32 damage)
        external
        returns (IMoveSet)
    {
        return new TestMove(moveClassToUse, moveTypeToUse, staminaCost, damage);
    }
}
