// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import {DEFAULT_PRIORITY} from "../../Constants.sol";
import {MoveClass, Type} from "../../Enums.sol";
import {IEngine} from "../../IEngine.sol";
import {Baselight} from "../../mons/iblivion/Baselight.sol";
import {CandidateMove} from "../CandidateMove.sol";

/// Yang Physical, 2 stamina. 40 BP; spends up to 2 Baselight for +30 BP each (max 100).
/// A partial cash-out: Unbounded Strike needs exactly 3 stacks, Brightback spends 1 on healing.
contract Refraction is CandidateMove {
    uint32 public constant BASE_POWER = 40;
    uint32 public constant PER_STACK = 30;
    uint256 public constant MAX_SPEND = 2;
    Baselight immutable BASELIGHT;

    constructor(Baselight _BASELIGHT) CandidateMove(Type.Yang, MoveClass.Physical, DEFAULT_PRIORITY, 2, 0) {
        BASELIGHT = _BASELIGHT;
    }

    function _spend(IEngine engine, bytes32 battleKey, uint256 p, uint256 m) internal view returns (uint256) {
        uint256 level = BASELIGHT.getBaselightLevel(engine, battleKey, p, m);
        return level > MAX_SPEND ? MAX_SPEND : level;
    }

    function _metaBasePower(IEngine engine, bytes32 battleKey, uint256 p, uint256 m)
        internal
        view
        override
        returns (uint32)
    {
        return BASE_POWER + uint32(_spend(engine, battleKey, p, m)) * PER_STACK;
    }

    function move(IEngine engine, bytes32 battleKey, uint256 p, uint256 m, uint256 targetBits, uint256, uint16, uint256 rng)
        external
    {
        uint256 spend = _spend(engine, battleKey, p, m);
        if (spend > 0) BASELIGHT.decreaseBaselightLevel(engine, battleKey, p, m, spend);
        _attack(engine, p, m, targetBits, BASE_POWER + uint32(spend) * PER_STACK, rng);
    }
}
