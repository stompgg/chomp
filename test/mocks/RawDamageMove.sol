// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import "../../src/Constants.sol";
import "../../src/Enums.sol";
import "../../src/Structs.sol";

import {IEngine} from "../../src/IEngine.sol";
import {TargetLib} from "../../src/lib/TargetLib.sol";

import {MockMove} from "./MockMove.sol";

/// Deals an exact `int32` to the target via `dealDamage` — lets a test drive the raw damage value
/// the engine has to absorb, including the clamped `type(int32).max` the damage formula can produce.
contract RawDamageMove is MockMove(Type.Fire, MoveClass.Physical, 0, DEFAULT_PRIORITY) {
    int32 immutable DAMAGE;

    constructor(int32 damage) {
        DAMAGE = damage;
    }

    function move(IEngine engine, bytes32, uint256 attackerPlayerIndex, uint256, uint256 targetBits, uint256 activesPacked, uint16, uint256)
        external
    {
        uint256 defenderMonIndex = TargetLib.activeAt(activesPacked, TargetLib.lowestSlot(targetBits));
        engine.dealDamage((attackerPlayerIndex + 1) % 2, defenderMonIndex, DAMAGE);
    }
}
