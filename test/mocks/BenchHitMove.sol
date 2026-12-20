// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {DEFAULT_PRIORITY} from "../../src/Constants.sol";
import {MonStateIndexName, MoveClass, Type} from "../../src/Enums.sol";
import {IEngine} from "../../src/IEngine.sol";
import {MoveMeta} from "../../src/Structs.sol";
import {IMoveSet} from "../../src/moves/IMoveSet.sol";

/// @dev Deals DAMAGE to the opposing roster mon named by `extraData`, on the field or not, then takes one
///      of its stamina.
contract BenchHitMove is IMoveSet {
    int32 immutable DAMAGE;

    constructor(int32 damage) {
        DAMAGE = damage;
    }

    function move(IEngine engine, bytes32, uint256 side, uint256, uint256, uint256, uint16 extraData, uint256)
        external
    {
        engine.dealDamage(side ^ 1, extraData, DAMAGE);
        engine.updateMonState(side ^ 1, extraData, MonStateIndexName.Stamina, -1);
    }

    function priority(IEngine, bytes32, uint256) public pure returns (uint32) {
        return DEFAULT_PRIORITY;
    }

    function stamina(IEngine, bytes32, uint256, uint256) public pure returns (uint32) {
        return 0;
    }

    function moveType(IEngine, bytes32) public pure returns (Type) {
        return Type.Fire;
    }

    function moveClass(IEngine, bytes32) public pure returns (MoveClass) {
        return MoveClass.Physical;
    }

    function getMeta(IEngine, bytes32, uint256, uint256) external pure returns (MoveMeta memory) {
        return MoveMeta({
            moveType: Type.Fire, moveClass: MoveClass.Physical, priority: DEFAULT_PRIORITY, stamina: 0, basePower: 0
        });
    }
}
