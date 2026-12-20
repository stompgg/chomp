// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import "../../src/Constants.sol";
import "../../src/Enums.sol";
import "../../src/Structs.sol";

import {IEngine} from "../../src/IEngine.sol";

import {MockMove} from "./MockMove.sol";

/// @dev Routes the target nibble straight to the engine, through either the single-target or the
///      spread dispatch, so both paths can be driven with identical inputs.
contract SpreadAttack is MockMove {
    struct Args {
        Type TYPE;
        MoveClass MOVE_CLASS;
        uint32 BASE_POWER;
        uint32 ACCURACY;
        uint256 VOLATILITY;
        uint256 CRIT_RATE;
        uint32 STAMINA_COST;
        bool USE_MULTI;
    }

    Args private _a;

    constructor(Args memory args) MockMove(args.TYPE, args.MOVE_CLASS, args.STAMINA_COST, DEFAULT_PRIORITY) {
        _a = args;
    }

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
        Args memory a = _a;
        if (a.USE_MULTI) {
            engine.dispatchCustomAttackMulti(
                attackerPlayerIndex,
                attackerMonIndex,
                targetBits,
                a.BASE_POWER,
                a.ACCURACY,
                a.VOLATILITY,
                a.TYPE,
                a.MOVE_CLASS,
                rng,
                a.CRIT_RATE
            );
        } else {
            engine.dispatchCustomAttack(
                attackerPlayerIndex,
                attackerMonIndex,
                targetBits,
                a.BASE_POWER,
                a.ACCURACY,
                a.VOLATILITY,
                a.TYPE,
                a.MOVE_CLASS,
                rng,
                a.CRIT_RATE
            );
        }
    }
}
