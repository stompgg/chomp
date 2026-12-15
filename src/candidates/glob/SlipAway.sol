// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import {DEFAULT_PRIORITY} from "../../Constants.sol";
import {MoveClass, Type} from "../../Enums.sol";
import {IEngine} from "../../IEngine.sol";
import {TargetLib} from "../../lib/TargetLib.sol";
import {CandidateMove} from "../CandidateMove.sol";

/// Liquid Self, +1 priority, 2 stamina (self-mon input). Glob switches out to the chosen teammate.
contract SlipAway is CandidateMove {
    constructor() CandidateMove(Type.Liquid, MoveClass.Self, DEFAULT_PRIORITY + 1, 2, 0) {}

    function move(
        IEngine engine,
        bytes32 battleKey,
        uint256 attackerPlayerIndex,
        uint256 attackerMonIndex,
        uint256,
        uint256 activesPacked,
        uint16 extraData,
        uint256
    ) external {
        uint256 target = uint256(extraData);
        if (target == attackerMonIndex || target >= 4) return;
        if ((engine.getKOBitmap(battleKey, attackerPlayerIndex) >> target) & 1 == 1) return;
        engine.switchActiveMonForSlot(
            attackerPlayerIndex, TargetLib.slotOfMon(activesPacked, attackerPlayerIndex, attackerMonIndex) & 1, target
        );
    }
}
