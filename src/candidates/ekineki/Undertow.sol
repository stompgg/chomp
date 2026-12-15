// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import {DEFAULT_PRIORITY, NO_SLOT} from "../../Constants.sol";
import {MoveClass, Type} from "../../Enums.sol";
import {IEngine} from "../../IEngine.sol";
import {TargetLib} from "../../lib/TargetLib.sol";
import {CandidateMove} from "../CandidateMove.sol";

/// Liquid Special, 2 stamina. 50 BP, or 100 BP against a mon that switched in this turn.
contract Undertow is CandidateMove {
    uint32 public constant BASE_POWER = 50;

    constructor() CandidateMove(Type.Liquid, MoveClass.Special, DEFAULT_PRIORITY, 2, BASE_POWER) {}

    function move(
        IEngine engine,
        bytes32 battleKey,
        uint256 attackerPlayerIndex,
        uint256 attackerMonIndex,
        uint256 targetBits,
        uint256,
        uint16,
        uint256 rng
    ) external {
        uint256 slot = TargetLib.lowestSlot(targetBits);
        if (slot == NO_SLOT) return;
        uint32 power = _choseSwitch(engine, battleKey, slot) ? BASE_POWER * 2 : BASE_POWER;
        _attack(engine, attackerPlayerIndex, attackerMonIndex, targetBits, power, rng);
    }
}
