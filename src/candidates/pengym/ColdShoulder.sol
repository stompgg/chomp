// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import {DEFAULT_PRIORITY, NO_SLOT} from "../../Constants.sol";
import {MonStateIndexName, MoveClass, Type} from "../../Enums.sol";
import {IEngine} from "../../IEngine.sol";
import {TargetLib} from "../../lib/TargetLib.sol";
import {CandidateMove} from "../CandidateMove.sol";

/// Ice Physical, 50 BP, 1 stamina. If the target is Frostbitten, it also loses 1 stamina
/// (Frostbite is kept, unlike Deep Freeze).
contract ColdShoulder is CandidateMove {
    uint32 public constant BASE_POWER = 50;
    uint256 constant CS_FROSTBITE_CLASS_ID = 2;

    constructor() CandidateMove(Type.Ice, MoveClass.Physical, DEFAULT_PRIORITY, 1, BASE_POWER) {}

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
        uint256 side = TargetLib.sideOf(slot);
        uint256 mon = TargetLib.activeAt(activesPacked, slot);
        int32 dmg = _attack(engine, attackerPlayerIndex, attackerMonIndex, targetBits, BASE_POWER, rng);
        if (dmg > 0 && engine.getMonStatusClass(battleKey, side, mon) == CS_FROSTBITE_CLASS_ID) {
            if (engine.getMonCurrentValue(battleKey, side, mon, MonStateIndexName.Stamina) > 0) {
                engine.updateMonState(side, mon, MonStateIndexName.Stamina, -1);
            }
        }
    }
}
