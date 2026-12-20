// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import "../../src/Constants.sol";
import "../../src/Enums.sol";
import "../../src/Structs.sol";

import {IEngine} from "../../src/IEngine.sol";
import {SwitchTargetLib} from "../../src/lib/SwitchTargetLib.sol";
import {TargetLib} from "../../src/lib/TargetLib.sol";

import {MockMove} from "./MockMove.sol";

/// @dev Forces the targeted slot to swap to a random legal replacement (the PistolSquat /
///      HardReset force-out shape, minus the damage).
contract RandomForceOutMove is MockMove(Type.Air, MoveClass.Other, 1, DEFAULT_PRIORITY) {
    function move(
        IEngine engine,
        bytes32 battleKey,
        uint256,
        uint256,
        uint256 targetBits,
        uint256 activesPacked,
        uint16,
        uint256 rng
    ) external {
        uint256 targetSlot = TargetLib.lowestSlot(targetBits);
        if (targetSlot == NO_SLOT) {
            return;
        }
        uint256 targetSide = TargetLib.sideOf(targetSlot);
        uint256 targetMon = TargetLib.activeAt(activesPacked, targetSlot);
        int32 pick = SwitchTargetLib.findRandomNonKOed(
            engine, battleKey, targetSide, targetSlot & 1, targetMon, TargetLib.activeAt(activesPacked, targetSlot ^ 1), rng
        );
        if (pick != -1) {
            engine.switchActiveMonForSlot(targetSide, targetSlot & 1, uint256(uint32(pick)));
        }
    }
}
