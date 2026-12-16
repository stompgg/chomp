// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import {DEFAULT_PRIORITY} from "../../Constants.sol";
import {MoveClass, Type} from "../../Enums.sol";
import {IEngine} from "../../IEngine.sol";
import {Baselight} from "../../mons/iblivion/Baselight.sol";
import {CandidateMove} from "../CandidateMove.sol";

/// Yang Special, 2 stamina. 30 BP + 20 per Baselight held (max 90). Does not consume Baselight.
contract Radiance is CandidateMove {
    uint32 public constant BASE_POWER = 30;
    uint32 public constant PER_STACK = 20;
    Baselight immutable BASELIGHT;

    constructor(Baselight _BASELIGHT) CandidateMove(Type.Yang, MoveClass.Special, DEFAULT_PRIORITY, 2, 0) {
        BASELIGHT = _BASELIGHT;
    }

    function _power(IEngine engine, bytes32 battleKey, uint256 p, uint256 m) internal view returns (uint32) {
        return BASE_POWER + uint32(BASELIGHT.getBaselightLevel(engine, battleKey, p, m)) * PER_STACK;
    }

    function _metaBasePower(IEngine engine, bytes32 battleKey, uint256 p, uint256 m)
        internal
        view
        override
        returns (uint32)
    {
        return _power(engine, battleKey, p, m);
    }

    function move(IEngine engine, bytes32 battleKey, uint256 p, uint256 m, uint256 targetBits, uint256, uint16, uint256 rng)
        external
    {
        _attack(engine, p, m, targetBits, _power(engine, battleKey, p, m), rng);
    }
}
