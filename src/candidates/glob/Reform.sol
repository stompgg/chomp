// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import {DEFAULT_PRIORITY} from "../../Constants.sol";
import {MoveClass, Type} from "../../Enums.sol";
import {IEngine} from "../../IEngine.sol";
import {CandidateMove} from "../CandidateMove.sol";

/// Liquid Self, 2 stamina. If Glob is below half HP, it heals back up to exactly half.
/// Otherwise nothing happens.
contract Reform is CandidateMove {
    constructor() CandidateMove(Type.Liquid, MoveClass.Self, DEFAULT_PRIORITY, 2, 0) {}

    function move(
        IEngine engine,
        bytes32 battleKey,
        uint256 attackerPlayerIndex,
        uint256 attackerMonIndex,
        uint256,
        uint256,
        uint16,
        uint256
    ) external {
        (uint32 maxHp, int32 delta) = engine.getMonHpState(battleKey, attackerPlayerIndex, attackerMonIndex);
        int32 half = int32(maxHp) / 2;
        int32 cur = int32(maxHp) + delta;
        if (cur < half) {
            _heal(engine, battleKey, attackerPlayerIndex, attackerMonIndex, half - cur);
        }
    }
}
