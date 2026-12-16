// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import {DEFAULT_PRIORITY} from "../../Constants.sol";
import {MoveClass, Type} from "../../Enums.sol";
import {IEngine} from "../../IEngine.sol";
import {Baselight} from "../../mons/iblivion/Baselight.sol";
import {CandidateMove} from "../CandidateMove.sol";

/// Yang Self, 1 stamina. Consumes ALL Baselight to heal 15% of max HP per stack spent.
contract Eclipse is CandidateMove {
    int32 public constant HEAL_PERCENT_PER_STACK = 15;
    Baselight immutable BASELIGHT;

    constructor(Baselight _BASELIGHT) CandidateMove(Type.Yang, MoveClass.Self, DEFAULT_PRIORITY, 1, 0) {
        BASELIGHT = _BASELIGHT;
    }

    function move(IEngine engine, bytes32 battleKey, uint256 p, uint256 m, uint256, uint256, uint16, uint256) external {
        uint256 level = BASELIGHT.getBaselightLevel(engine, battleKey, p, m);
        if (level == 0) return;
        BASELIGHT.setBaselightLevel(engine, battleKey, p, m, 0);
        _heal(engine, battleKey, p, m, _maxHp(engine, battleKey, p, m) * HEAL_PERCENT_PER_STACK * int32(uint32(level)) / 100);
    }
}
