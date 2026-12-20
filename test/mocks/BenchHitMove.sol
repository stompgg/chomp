// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {DEFAULT_PRIORITY} from "../../src/Constants.sol";
import {MonStateIndexName, MoveClass, Type} from "../../src/Enums.sol";
import {IEngine} from "../../src/IEngine.sol";

import {MockMove} from "./MockMove.sol";

/// @dev Deals DAMAGE to the opposing roster mon named by `extraData`, on the field or not, then takes one
///      of its stamina.
contract BenchHitMove is MockMove(Type.Fire, MoveClass.Physical, 0, DEFAULT_PRIORITY) {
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
}
