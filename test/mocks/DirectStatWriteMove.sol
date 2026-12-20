// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import "../../src/Enums.sol";
import "../../src/Structs.sol";

import {IEngine} from "../../src/IEngine.sol";

import {MockMove} from "./MockMove.sol";

/**
 * @title DirectStatWriteMove
 * @notice Move that attempts to write a stat delta directly via updateMonState. Used to assert the
 *         Engine rejects direct stat writes (stats are owned by the inlined stat-boost system).
 */
contract DirectStatWriteMove is MockMove(Type.Math, MoveClass.Other, 0, 0) {
    function move(
        IEngine engine,
        bytes32,
        uint256 attackerPlayerIndex,
        uint256 attackerMonIndex,
        uint256 targetBits,
        uint256 activesPacked,
        uint16,
        uint256
    ) external {
        // Forbidden: stat deltas may only be changed through add/removeStatBoost.
        engine.updateMonState(attackerPlayerIndex, attackerMonIndex, MonStateIndexName.Attack, 1);
    }
}
