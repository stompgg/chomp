// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import {DEFAULT_PRIORITY} from "../../Constants.sol";
import {MonStateIndexName, MoveClass, Type} from "../../Enums.sol";
import {IEngine} from "../../IEngine.sol";
import {CandidateMove} from "../CandidateMove.sol";

/// Earth Self, 0 stamina. Gorillax deals 1/8 of its max HP to itself (feeding Angery) and gains
/// 1 stamina (never above its max).
contract VentRage is CandidateMove {
    int32 public constant SELF_DAMAGE_DENOM = 8;

    constructor() CandidateMove(Type.Earth, MoveClass.Self, DEFAULT_PRIORITY, 0, 0) {}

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
        engine.dealDamage(
            attackerPlayerIndex,
            attackerMonIndex,
            _maxHp(engine, battleKey, attackerPlayerIndex, attackerMonIndex) / SELF_DAMAGE_DENOM
        );
        int32 cur = engine.getMonCurrentValue(battleKey, attackerPlayerIndex, attackerMonIndex, MonStateIndexName.Stamina);
        uint32 base = engine.getMonValueForBattle(battleKey, attackerPlayerIndex, attackerMonIndex, MonStateIndexName.Stamina);
        if (cur < int32(base)) {
            engine.updateMonState(attackerPlayerIndex, attackerMonIndex, MonStateIndexName.Stamina, 1);
        }
    }
}
