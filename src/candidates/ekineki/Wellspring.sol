// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import {DEFAULT_PRIORITY} from "../../Constants.sol";
import {MonStateIndexName, MoveClass, Type} from "../../Enums.sol";
import {IEngine} from "../../IEngine.sol";
import {CandidateMove} from "../CandidateMove.sol";

/// Liquid Other, 2 stamina (self-mon input). A benched, living teammate regains up to 2 missing
/// stamina and heals 1/8 of its max HP. Fails on Ekineki itself or a KO'd mon.
contract Wellspring is CandidateMove {
    int32 public constant STAMINA_RESTORE = 2;
    int32 public constant HEAL_DENOM = 8;

    constructor() CandidateMove(Type.Liquid, MoveClass.Other, DEFAULT_PRIORITY, 2, 0) {}

    function move(
        IEngine engine,
        bytes32 battleKey,
        uint256 attackerPlayerIndex,
        uint256 attackerMonIndex,
        uint256,
        uint256,
        uint16 extraData,
        uint256
    ) external {
        uint256 ally = uint256(extraData) & 0x7;
        if (ally == attackerMonIndex || ally >= 4) return;
        if ((engine.getKOBitmap(battleKey, attackerPlayerIndex) >> ally) & 1 == 1) return;
        int32 cur = engine.getMonCurrentValue(battleKey, attackerPlayerIndex, ally, MonStateIndexName.Stamina);
        int32 base = int32(engine.getMonValueForBattle(battleKey, attackerPlayerIndex, ally, MonStateIndexName.Stamina));
        int32 missing = base - cur;
        if (missing > STAMINA_RESTORE) missing = STAMINA_RESTORE;
        if (missing > 0) {
            engine.updateMonState(attackerPlayerIndex, ally, MonStateIndexName.Stamina, missing);
        }
        _heal(engine, battleKey, attackerPlayerIndex, ally, _maxHp(engine, battleKey, attackerPlayerIndex, ally) / HEAL_DENOM);
    }
}
