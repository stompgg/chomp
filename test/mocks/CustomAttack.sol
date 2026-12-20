// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import "../../src/Constants.sol";
import "../../src/Enums.sol";
import "../../src/Structs.sol";

import {IEffect} from "../../src/effects/IEffect.sol";
import {ITypeCalculator} from "../../src/types/ITypeCalculator.sol";

import {StandardAttack} from "../../src/moves/StandardAttack.sol";
import {ATTACK_PARAMS} from "../../src/moves/StandardAttackStructs.sol";

/// @dev A physical StandardAttack with no crits, volatility or effect.
contract CustomAttack is StandardAttack {
    struct Args {
        Type TYPE;
        uint32 BASE_POWER;
        uint32 ACCURACY;
        uint32 STAMINA_COST;
        uint32 PRIORITY;
    }

    constructor(ITypeCalculator typeCalculator, Args memory args)
        StandardAttack(
            address(0xdead),
            typeCalculator,
            ATTACK_PARAMS({
                BASE_POWER: args.BASE_POWER,
                STAMINA_COST: args.STAMINA_COST,
                ACCURACY: args.ACCURACY,
                PRIORITY: args.PRIORITY,
                MOVE_TYPE: args.TYPE,
                EFFECT_ACCURACY: 0,
                MOVE_CLASS: MoveClass.Physical,
                CRIT_RATE: 0,
                VOLATILITY: 0,
                NAME: "CustomAttack",
                EFFECT: IEffect(address(0))
            })
        )
    {}
}
