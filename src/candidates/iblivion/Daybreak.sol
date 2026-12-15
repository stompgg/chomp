// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import {DEFAULT_PRIORITY} from "../../Constants.sol";
import {MoveClass, Type} from "../../Enums.sol";
import {IEngine} from "../../IEngine.sol";
import {Baselight} from "../../mons/iblivion/Baselight.sol";
import {CandidateMove} from "../CandidateMove.sol";

/// Air Physical, 70 BP, 2 stamina. On hit, Iblivion gains 1 Baselight (the "gain" twin of
/// Brightback, which spends one).
contract Daybreak is CandidateMove {
    uint32 public constant BASE_POWER = 70;

    Baselight immutable BASELIGHT;

    constructor(Baselight _BASELIGHT) CandidateMove(Type.Air, MoveClass.Physical, DEFAULT_PRIORITY, 2, BASE_POWER) {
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
        if (_attack(engine, attackerPlayerIndex, attackerMonIndex, targetBits, BASE_POWER, rng) > 0) {
            uint256 level = BASELIGHT.getBaselightLevel(engine, battleKey, attackerPlayerIndex, attackerMonIndex);
            BASELIGHT.setBaselightLevel(engine, battleKey, attackerPlayerIndex, attackerMonIndex, level + 1);
        }
    }
}
