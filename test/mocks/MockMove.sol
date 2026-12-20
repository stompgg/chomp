// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {MoveClass, Type} from "../../src/Enums.sol";
import {IEngine} from "../../src/IEngine.sol";
import {MoveMeta} from "../../src/Structs.sol";
import {IMoveSet} from "../../src/moves/IMoveSet.sol";

/// @dev Fixed move metadata, so a mock only writes its `move`. Quotes no base power.
abstract contract MockMove is IMoveSet {
    Type private immutable MOVE_TYPE;
    MoveClass private immutable MOVE_CLASS;
    uint32 private immutable STAMINA;
    uint32 private immutable MOVE_PRIORITY;

    constructor(Type moveType_, MoveClass moveClass_, uint32 stamina_, uint32 priority_) {
        MOVE_TYPE = moveType_;
        MOVE_CLASS = moveClass_;
        STAMINA = stamina_;
        MOVE_PRIORITY = priority_;
    }

    function priority(IEngine, bytes32, uint256) public view returns (uint32) {
        return MOVE_PRIORITY;
    }

    function stamina(IEngine, bytes32, uint256, uint256) public view returns (uint32) {
        return STAMINA;
    }

    function moveType(IEngine, bytes32) public view returns (Type) {
        return MOVE_TYPE;
    }

    function moveClass(IEngine, bytes32) public view returns (MoveClass) {
        return MOVE_CLASS;
    }

    function getMeta(IEngine, bytes32, uint256, uint256) external view returns (MoveMeta memory) {
        return MoveMeta({
            moveType: MOVE_TYPE, moveClass: MOVE_CLASS, priority: MOVE_PRIORITY, stamina: STAMINA, basePower: 0
        });
    }
}
