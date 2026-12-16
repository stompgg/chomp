// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import {DEFAULT_PRIORITY, NO_SLOT} from "../../Constants.sol";
import {MoveClass, Type} from "../../Enums.sol";
import {IEngine} from "../../IEngine.sol";
import {TargetLib} from "../../lib/TargetLib.sol";
import {CandidateMove} from "../CandidateMove.sol";

/// Liquid Special, 60 BP, 2 stamina. +1 priority when any opposing mon is switching this turn.
contract Riptide is CandidateMove {
    uint32 public constant BASE_POWER = 60;

    constructor() CandidateMove(Type.Liquid, MoveClass.Special, DEFAULT_PRIORITY, 2, BASE_POWER) {}

    function priority(IEngine engine, bytes32 battleKey, uint256 attackerPlayerIndex) public view override returns (uint32) {
        uint256 opp = 1 - attackerPlayerIndex;
        if (_choseSwitch(engine, battleKey, TargetLib.toAbsSlot(opp, 0))) return DEFAULT_PRIORITY + 1;
        return DEFAULT_PRIORITY;
    }

    function move(IEngine engine, bytes32, uint256 p, uint256 m, uint256 targetBits, uint256, uint16, uint256 rng) external {
        if (TargetLib.lowestSlot(targetBits) == NO_SLOT) return;
        _attack(engine, p, m, targetBits, BASE_POWER, rng);
    }
}
