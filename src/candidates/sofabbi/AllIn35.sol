// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import {DEFAULT_PRIORITY} from "../../Constants.sol";
import {MonStateIndexName, MoveClass, Type} from "../../Enums.sol";
import {IEngine} from "../../IEngine.sol";
import {CandidateMove} from "../CandidateMove.sol";

/// Cyber Physical. Spends ALL of Sofabbi's stamina for 35 power per stamina spent. The Engine
/// deducts a move's stamina before it runs, so All In nominally costs 1 and drains the rest itself.
contract AllIn35 is CandidateMove {
    uint32 public constant POWER_PER_STAMINA = 35;

    constructor() CandidateMove(Type.Cyber, MoveClass.Physical, DEFAULT_PRIORITY, 1, 0) {}

    function _metaBasePower(IEngine engine, bytes32 battleKey, uint256 p, uint256 m)
        internal
        view
        override
        returns (uint32)
    {
        int32 cur = engine.getMonCurrentValue(battleKey, p, m, MonStateIndexName.Stamina);
        return cur > 0 ? uint32(cur) * POWER_PER_STAMINA : 0;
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
        int32 rest = engine.getMonCurrentValue(battleKey, attackerPlayerIndex, attackerMonIndex, MonStateIndexName.Stamina);
        if (rest > 0) {
            engine.updateMonState(attackerPlayerIndex, attackerMonIndex, MonStateIndexName.Stamina, -rest);
        } else {
            rest = 0;
        }
        _attack(engine, attackerPlayerIndex, attackerMonIndex, targetBits, uint32(rest + 1) * POWER_PER_STAMINA, rng);
    }
}
