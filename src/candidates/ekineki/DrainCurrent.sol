// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import {DEFAULT_PRIORITY} from "../../Constants.sol";
import {MoveClass, Type} from "../../Enums.sol";
import {IEngine} from "../../IEngine.sol";
import {CandidateMove} from "../CandidateMove.sol";

/// Liquid Special, 60 BP, 2 stamina. Heals Ekineki for half the damage dealt.
contract DrainCurrent is CandidateMove {
    uint32 public constant BASE_POWER = 60;

    constructor() CandidateMove(Type.Liquid, MoveClass.Special, DEFAULT_PRIORITY, 2, BASE_POWER) {}

    function move(IEngine engine, bytes32 battleKey, uint256 p, uint256 m, uint256 targetBits, uint256, uint16, uint256 rng)
        external
    {
        int32 dmg = _attack(engine, p, m, targetBits, BASE_POWER, rng);
        if (dmg > 1) _heal(engine, battleKey, p, m, dmg / 2);
    }
}
