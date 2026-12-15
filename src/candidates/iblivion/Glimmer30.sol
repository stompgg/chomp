// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import {DEFAULT_PRIORITY} from "../../Constants.sol";
import {MoveClass, Type} from "../../Enums.sol";
import {IEngine} from "../../IEngine.sol";
import {Baselight} from "../../mons/iblivion/Baselight.sol";
import {CandidateMove} from "../CandidateMove.sol";

/// Yang Physical, 30 BP, 1 stamina. On hit, Iblivion gains 1 Baselight (capped at max), so it
/// can build stacks without being hit. Tuning variant of "Glimmer".
contract Glimmer30 is CandidateMove {
    uint32 public constant BASE_POWER = 30;

    Baselight immutable BASELIGHT;

    constructor(Baselight _BASELIGHT) CandidateMove(Type.Yang, MoveClass.Physical, DEFAULT_PRIORITY, 1, BASE_POWER) {
        BASELIGHT = _BASELIGHT;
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
        int32 dmg = _attack(engine, attackerPlayerIndex, attackerMonIndex, targetBits, BASE_POWER, rng);
        if (dmg > 0) {
            uint256 level = BASELIGHT.getBaselightLevel(engine, battleKey, attackerPlayerIndex, attackerMonIndex);
            BASELIGHT.setBaselightLevel(engine, battleKey, attackerPlayerIndex, attackerMonIndex, level + 1);
        }
    }
}
