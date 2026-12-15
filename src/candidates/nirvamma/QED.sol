// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import {DEFAULT_PRIORITY} from "../../Constants.sol";
import {MoveClass, Type} from "../../Enums.sol";
import {IEngine} from "../../IEngine.sol";
import {CandidateMove} from "../CandidateMove.sol";

/// Math Physical, 85 BP, 2 stamina. A plain, efficient attack.
contract QED is CandidateMove {
    uint32 public constant BASE_POWER = 85;

    constructor() CandidateMove(Type.Math, MoveClass.Physical, DEFAULT_PRIORITY, 2, BASE_POWER) {}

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
        _attack(engine, attackerPlayerIndex, attackerMonIndex, targetBits, BASE_POWER, rng);
    }
}
