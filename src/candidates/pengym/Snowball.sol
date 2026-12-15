// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import {DEFAULT_PRIORITY} from "../../Constants.sol";
import {MoveClass, Type} from "../../Enums.sol";
import {IEngine} from "../../IEngine.sol";
import {CandidateMove} from "../CandidateMove.sol";

/// Ice Physical, 1 stamina. 40 BP, doubling on each consecutive-round use (40 / 80 / 160).
/// Any round without Snowball (another move, rest, or a switch) resets it.
contract Snowball is CandidateMove {
    uint32 public constant BASE_POWER = 40;
    uint256 public constant MAX_STREAK = 2;

    constructor() CandidateMove(Type.Ice, MoveClass.Physical, DEFAULT_PRIORITY, 1, 0) {}

    // KV: [lastTurn+1 bits 0-63 | streak bits 64-71]
    function _streak(IEngine engine, bytes32 battleKey, uint256 p, uint256 m) internal view returns (uint256) {
        uint256 v = uint256(engine.getGlobalKV(battleKey, _kvKey(p, m)));
        uint256 lastPlusOne = v & type(uint64).max;
        uint256 turn = engine.getTurnIdForBattleState(battleKey);
        if (lastPlusOne != 0 && lastPlusOne == turn) {
            uint256 s = (v >> 64) + 1;
            return s > MAX_STREAK ? MAX_STREAK : s;
        }
        return 0;
    }

    function _metaBasePower(IEngine engine, bytes32 battleKey, uint256 p, uint256 m)
        internal
        view
        override
        returns (uint32)
    {
        return BASE_POWER << uint32(_streak(engine, battleKey, p, m));
    }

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
        uint256 s = _streak(engine, battleKey, attackerPlayerIndex, attackerMonIndex);
        uint256 turn = engine.getTurnIdForBattleState(battleKey);
        engine.setGlobalKV(_kvKey(attackerPlayerIndex, attackerMonIndex), uint192((s << 64) | (turn + 1)));
        _attack(engine, attackerPlayerIndex, attackerMonIndex, targetBits, BASE_POWER << uint32(s), rng);
    }
}
