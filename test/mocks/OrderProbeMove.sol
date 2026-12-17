// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import "../../src/Constants.sol";
import "../../src/Enums.sol";
import "../../src/Structs.sol";

import {IEngine} from "../../src/IEngine.sol";
import {IMoveSet} from "../../src/moves/IMoveSet.sol";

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
contract OrderProbeMove is IMoveSet {
    uint32 immutable PRIORITY;
    OrderLog immutable LOG;

    constructor(uint32 priority_, OrderLog log_) {
        PRIORITY = priority_;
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

    function priority(IEngine, bytes32, uint256) public view returns (uint32) {
        return PRIORITY;
    }

    function stamina(IEngine, bytes32, uint256, uint256) public pure returns (uint32) {
        return 0;
    }

    function moveType(IEngine, bytes32) public pure returns (Type) {
        return Type.None;
    }

    function moveClass(IEngine, bytes32) public pure returns (MoveClass) {
        return MoveClass.Other;
    }

    function getMeta(IEngine engine, bytes32 battleKey, uint256 attackerPlayerIndex, uint256 attackerMonIndex)
        external
        view
        returns (MoveMeta memory)
    {
        return MoveMeta({
            moveType: moveType(engine, battleKey),
            moveClass: moveClass(engine, battleKey),
            priority: priority(engine, battleKey, attackerPlayerIndex),
            stamina: stamina(engine, battleKey, attackerPlayerIndex, attackerMonIndex),
            basePower: 0
        });
    }
}
