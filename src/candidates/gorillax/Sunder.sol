// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import {DEFAULT_PRIORITY, NO_SLOT} from "../../Constants.sol";
import {MonStateIndexName, MoveClass, StatBoostFlag, StatBoostType, Type} from "../../Enums.sol";
import {IEngine} from "../../IEngine.sol";
import {TargetLib} from "../../lib/TargetLib.sol";
import {CandidateMove} from "../CandidateMove.sol";

/// Earth Physical, 60 BP, 2 stamina. On hit, lowers the target's Defense by 25% (Temp, stacks).
contract Sunder is CandidateMove {
    uint32 public constant BASE_POWER = 60;
    uint8 public constant DEF_DROP_PERCENT = 25;

    constructor() CandidateMove(Type.Earth, MoveClass.Physical, DEFAULT_PRIORITY, 2, BASE_POWER) {}

    function move(
        IEngine engine,
        bytes32,
        uint256 attackerPlayerIndex,
        uint256 attackerMonIndex,
        uint256 targetBits,
        uint256 activesPacked,
        uint16,
        uint256 rng
    ) external {
        uint256 slot = TargetLib.lowestSlot(targetBits);
        if (slot == NO_SLOT) return;
        int32 dmg = _attack(engine, attackerPlayerIndex, attackerMonIndex, targetBits, BASE_POWER, rng);
        if (dmg > 0) {
            _boost(
                engine,
                TargetLib.sideOf(slot),
                TargetLib.activeAt(activesPacked, slot),
                MonStateIndexName.Defense,
                DEF_DROP_PERCENT,
                StatBoostType.Divide,
                StatBoostFlag.Temp
            );
        }
    }
}
