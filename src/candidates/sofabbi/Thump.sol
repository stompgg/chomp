// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import {DEFAULT_PRIORITY, NO_SLOT} from "../../Constants.sol";
import {MonStateIndexName, MoveClass, Type} from "../../Enums.sol";
import {IEngine} from "../../IEngine.sol";
import {TargetLib} from "../../lib/TargetLib.sol";
import {CandidateMove} from "../CandidateMove.sol";

/// Nature Physical, 3 stamina. 60 BP, +30 per stamina Sofabbi holds above the target (after
/// paying for Thump), capped at 150.
contract Thump is CandidateMove {
    uint32 public constant BASE_POWER = 60;
    uint32 public constant PER_STAMINA = 30;
    uint32 public constant MAX_POWER = 150;

    constructor() CandidateMove(Type.Nature, MoveClass.Physical, DEFAULT_PRIORITY, 3, 0) {}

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
        int32 mine = engine.getMonCurrentValue(battleKey, attackerPlayerIndex, attackerMonIndex, MonStateIndexName.Stamina);
        int32 theirs = engine.getMonCurrentValue(
            battleKey, TargetLib.sideOf(slot), TargetLib.activeAt(activesPacked, slot), MonStateIndexName.Stamina
        );
        uint32 power = BASE_POWER;
        if (mine > theirs) {
            power += uint32(mine - theirs) * PER_STAMINA;
            if (power > MAX_POWER) power = MAX_POWER;
        }
        _attack(engine, attackerPlayerIndex, attackerMonIndex, targetBits, power, rng);
    }
}
