// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import "../../src/Constants.sol";
import "../../src/Enums.sol";
import "../../src/Structs.sol";

import {IEngine} from "../../src/IEngine.sol";

import {MockMove} from "./MockMove.sol";

/// Shared log of who acted each turn: the first player (index + 1; 0 = nobody yet), the full
/// (side << 8 | mon) sequence, and the actives word the first mover saw.
contract OrderLog {
    mapping(uint256 => uint256) public firstMover;
    mapping(uint256 => uint256) public firstActives;
    mapping(uint256 => uint256[]) internal sequence;

    function record(uint256 turn, uint256 playerIndex, uint256 monIndex, uint256 activesPacked) external {
        if (firstMover[turn] == 0) {
            firstMover[turn] = playerIndex + 1;
            firstActives[turn] = activesPacked;
        }
        sequence[turn].push((playerIndex << 8) | monIndex);
    }

    function orderOf(uint256 turn) external view returns (uint256[] memory) {
        return sequence[turn];
    }
}

/// Free move that writes the acting player and mon into an OrderLog.
contract OrderProbeMove is MockMove {
    OrderLog immutable LOG;

    constructor(uint32 priority_, OrderLog log_) MockMove(Type.None, MoveClass.Other, 0, priority_) {
        LOG = log_;
    }

    function move(
        IEngine engine,
        bytes32 battleKey,
        uint256 attackerPlayerIndex,
        uint256 attackerMonIndex,
        uint256,
        uint256 activesPacked,
        uint16,
        uint256
    ) external virtual {
        LOG.record(engine.getTurnIdForBattleState(battleKey), attackerPlayerIndex, attackerMonIndex, activesPacked);
    }
}
