// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import {DEFAULT_PRIORITY} from "../../Constants.sol";
import {MoveClass, Type} from "../../Enums.sol";
import {IEngine} from "../../IEngine.sol";
import {SneakAttack} from "../../mons/ekineki/SneakAttack.sol";
import {CandidateMove} from "../CandidateMove.sol";

/// Math Self, 1 stamina. Re-arms Sneak Attack for this switch-in (clears its used marker).
contract Recount is CandidateMove {
    SneakAttack immutable SNEAK_ATTACK;

    constructor(SneakAttack _SNEAK_ATTACK) CandidateMove(Type.Math, MoveClass.Self, DEFAULT_PRIORITY, 1, 0) {
        SNEAK_ATTACK = _SNEAK_ATTACK;
    }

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
        (bool used, uint256 idx,) =
            engine.getEffectData(battleKey, attackerPlayerIndex, attackerMonIndex, address(SNEAK_ATTACK));
        if (used) engine.removeEffect(attackerPlayerIndex, attackerMonIndex, idx);
    }
}
