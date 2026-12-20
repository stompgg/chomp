// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import "../../src/Constants.sol";
import "../../src/Enums.sol";
import "../../src/Structs.sol";

import {IEngine} from "../../src/IEngine.sol";
import {TargetLib} from "../../src/lib/TargetLib.sol";

import {MockMove} from "./MockMove.sol";

contract SelfSwitchAndDamageMove is MockMove(Type.Fire, MoveClass.Physical, 0, 0) {
    int32 immutable DAMAGE;

    constructor(int32 power) {
        DAMAGE = power;
    }

    function move(
        IEngine engine,
        bytes32,
        uint256 attackerPlayerIndex,
        uint256,
        uint256 targetBits,
        uint256 activesPacked,
        uint16 extraData,
        uint256
    ) external {
        uint256 defenderMonIndex = TargetLib.activeAt(activesPacked, TargetLib.lowestSlot(targetBits));
        uint256 monToSwitchIndex = uint256(extraData);

        // Deal damage first to opponent
        uint256 otherPlayerIndex = (attackerPlayerIndex + 1) % 2;
        engine.dealDamage(otherPlayerIndex, defenderMonIndex, DAMAGE);

        // Use the new switchActiveMon function
        engine.switchActiveMon(attackerPlayerIndex, monToSwitchIndex);
    }
}
