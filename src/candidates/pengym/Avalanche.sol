// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import {DEFAULT_PRIORITY, NO_SLOT} from "../../Constants.sol";
import {MoveClass, Type} from "../../Enums.sol";
import {IEngine} from "../../IEngine.sol";
import {TargetLib} from "../../lib/TargetLib.sol";
import {CandidateMove} from "../CandidateMove.sol";

/// Ice Physical, -1 priority, 2 stamina. 60 BP, doubled to 120 if the target already attacked
/// this round (chose a damaging move and has acted).
contract Avalanche is CandidateMove {
    uint32 public constant BASE_POWER = 60;

    constructor() CandidateMove(Type.Ice, MoveClass.Physical, DEFAULT_PRIORITY - 1, 2, 0) {}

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
        uint32 power = BASE_POWER;
        if (
            engine.hasSlotActedThisTurn(slot)
                && _choseDamagingMove(engine, battleKey, slot, TargetLib.activeAt(activesPacked, slot))
        ) {
            power = BASE_POWER * 2;
        }
        _attack(engine, attackerPlayerIndex, attackerMonIndex, targetBits, power, rng);
    }
}
