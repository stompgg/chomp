// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import {DEFAULT_PRIORITY} from "../../Constants.sol";
import {MoveClass, Type} from "../../Enums.sol";
import {IEngine} from "../../IEngine.sol";
import {CandidateMove} from "../CandidateMove.sol";

/// Air Physical, 90 BP, 2 stamina. Iblivion takes 1/4 of the damage dealt as recoil; the
/// recoil is damage taken, so Baselight's after-damage hook grants a stack (unless it KOs).
contract FlareDive is CandidateMove {
    uint32 public constant BASE_POWER = 90;
    int32 public constant RECOIL_DENOM = 4;

    constructor() CandidateMove(Type.Air, MoveClass.Physical, DEFAULT_PRIORITY, 2, BASE_POWER) {}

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
        int32 dmg = _attack(engine, attackerPlayerIndex, attackerMonIndex, targetBits, BASE_POWER, rng);
        if (dmg >= RECOIL_DENOM) {
            engine.dealDamage(attackerPlayerIndex, attackerMonIndex, dmg / RECOIL_DENOM);
        }
    }
}
