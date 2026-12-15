// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import {DEFAULT_PRIORITY, NO_SLOT} from "../../Constants.sol";
import {MoveClass, Type} from "../../Enums.sol";
import {IEngine} from "../../IEngine.sol";
import {TargetLib} from "../../lib/TargetLib.sol";
import {CandidateMove} from "../CandidateMove.sol";

/// Math Special, 3 stamina. Deals 1/3 of the target's CURRENT HP, ignoring stats and types.
contract LongDivision is CandidateMove {
    int32 public constant DIVISOR = 3;

    constructor() CandidateMove(Type.Math, MoveClass.Special, DEFAULT_PRIORITY, 3, 0) {}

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
        int32 dmg = (int32(maxHp) + delta) / DIVISOR;
        if (dmg > 0) engine.dealDamage(side, mon, dmg);
    }
}
