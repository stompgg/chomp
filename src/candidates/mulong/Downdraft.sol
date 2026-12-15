// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import {DEFAULT_PRIORITY, NO_SLOT} from "../../Constants.sol";
import {MonStateIndexName, MoveClass, Type} from "../../Enums.sol";
import {IEngine} from "../../IEngine.sol";
import {TargetLib} from "../../lib/TargetLib.sol";
import {CandidateMove} from "../CandidateMove.sol";

/// Air Special, 3 stamina. 80 BP, rising to 120 if the target is currently faster than Mulong.
contract Downdraft is CandidateMove {
    uint32 public constant BASE_POWER = 80;
    uint32 public constant BOOSTED_POWER = 120;

    constructor() CandidateMove(Type.Air, MoveClass.Special, DEFAULT_PRIORITY, 3, BASE_POWER) {}

    function move(
        IEngine engine,
        bytes32 battleKey,
        uint256 attackerPlayerIndex,
        uint256 attackerMonIndex,
        uint256 targetBits,
        uint256 activesPacked,
        uint16,
        uint256 rng
    ) external {
        uint256 slot = TargetLib.lowestSlot(targetBits);
        if (slot == NO_SLOT) return;
        int32 mine = engine.getMonCurrentValue(battleKey, attackerPlayerIndex, attackerMonIndex, MonStateIndexName.Speed);
        int32 theirs = engine.getMonCurrentValue(
            battleKey, TargetLib.sideOf(slot), TargetLib.activeAt(activesPacked, slot), MonStateIndexName.Speed
        );
        _attack(
            engine, attackerPlayerIndex, attackerMonIndex, targetBits, theirs > mine ? BOOSTED_POWER : BASE_POWER, rng
        );
    }
}
