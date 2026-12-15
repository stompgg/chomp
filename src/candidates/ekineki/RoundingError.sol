// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import {DEFAULT_PRIORITY, NO_SLOT} from "../../Constants.sol";
import {MoveClass, Type} from "../../Enums.sol";
import {IEngine} from "../../IEngine.sol";
import {TargetLib} from "../../lib/TargetLib.sol";
import {CandidateMove} from "../CandidateMove.sol";

/// Math Other, 2 stamina. If the target is below 20% of its max HP, it is KO'd. Otherwise nothing.
contract RoundingError is CandidateMove {
    int32 public constant THRESHOLD_PERCENT = 20;

    constructor() CandidateMove(Type.Math, MoveClass.Other, DEFAULT_PRIORITY, 2, 0) {}

    function move(
        IEngine engine,
        bytes32 battleKey,
        uint256,
        uint256,
        uint256 targetBits,
        uint256 activesPacked,
        uint16,
        uint256
    ) external {
        uint256 slot = TargetLib.lowestSlot(targetBits);
        if (slot == NO_SLOT) return;
        uint256 side = TargetLib.sideOf(slot);
        uint256 mon = TargetLib.activeAt(activesPacked, slot);
        (uint32 maxHp, int32 delta) = engine.getMonHpState(battleKey, side, mon);
        int32 cur = int32(maxHp) + delta;
        if (cur > 0 && cur * 100 < int32(maxHp) * THRESHOLD_PERCENT) {
            engine.dealDamage(side, mon, cur);
        }
    }
}
