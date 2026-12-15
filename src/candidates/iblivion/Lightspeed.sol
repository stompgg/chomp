// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import {DEFAULT_PRIORITY} from "../../Constants.sol";
import {MoveClass, Type} from "../../Enums.sol";
import {IEngine} from "../../IEngine.sol";
import {Baselight} from "../../mons/iblivion/Baselight.sol";
import {CandidateMove} from "../CandidateMove.sol";

/// Air Physical, +1 priority, 2 stamina. Consumes 1 Baselight for 60 BP; with no Baselight, 30 BP.
contract Lightspeed is CandidateMove {
    uint32 public constant EMPOWERED_POWER = 60;
    uint32 public constant BASE_POWER = 30;

    Baselight immutable BASELIGHT;

    constructor(Baselight _BASELIGHT) CandidateMove(Type.Air, MoveClass.Physical, DEFAULT_PRIORITY + 1, 2, 0) {
        BASELIGHT = _BASELIGHT;
    }

    function _metaBasePower(IEngine engine, bytes32 battleKey, uint256 p, uint256 m)
        internal
        view
        override
        returns (uint32)
    {
        return BASELIGHT.getBaselightLevel(engine, battleKey, p, m) > 0 ? EMPOWERED_POWER : BASE_POWER;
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
        uint32 power = BASE_POWER;
        if (BASELIGHT.getBaselightLevel(engine, battleKey, attackerPlayerIndex, attackerMonIndex) > 0) {
            BASELIGHT.decreaseBaselightLevel(engine, battleKey, attackerPlayerIndex, attackerMonIndex, 1);
            power = EMPOWERED_POWER;
        }
        _attack(engine, attackerPlayerIndex, attackerMonIndex, targetBits, power, rng);
    }
}
