// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import {DEFAULT_PRIORITY} from "../../Constants.sol";
import {MonStateIndexName, MoveClass, StatBoostFlag, StatBoostType, Type} from "../../Enums.sol";
import {IEngine} from "../../IEngine.sol";
import {CandidateMove} from "../CandidateMove.sol";

/// Liquid Special, 120 BP, 3 stamina. Afterwards Ekineki's SpATK drops 33% (Temp, stacks).
contract PressureBurst is CandidateMove {
    uint32 public constant BASE_POWER = 120;
    uint8 public constant SP_ATK_DROP_PERCENT = 33;

    constructor() CandidateMove(Type.Liquid, MoveClass.Special, DEFAULT_PRIORITY, 3, BASE_POWER) {}

    function move(
        IEngine engine,
        bytes32,
        uint256 attackerPlayerIndex,
        uint256 attackerMonIndex,
        uint256 targetBits,
        uint256,
        uint16,
        uint256 rng
    ) external {
        _attack(engine, attackerPlayerIndex, attackerMonIndex, targetBits, BASE_POWER, rng);
        _boost(
            engine,
            attackerPlayerIndex,
            attackerMonIndex,
            MonStateIndexName.SpecialAttack,
            SP_ATK_DROP_PERCENT,
            StatBoostType.Divide,
            StatBoostFlag.Temp
        );
    }
}
