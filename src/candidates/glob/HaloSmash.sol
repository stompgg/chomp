// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import {DEFAULT_PRIORITY} from "../../Constants.sol";
import {MoveClass, Type} from "../../Enums.sol";
import {IEngine} from "../../IEngine.sol";
import {CandidateMove} from "../CandidateMove.sol";

/// Faith Physical, 2 stamina. 60 BP; if Glob is Blessed, consumes the Bless for 150 BP.
contract HaloSmash is CandidateMove {
    uint32 public constant BASE_POWER = 60;
    uint32 public constant BLESSED_POWER = 150;
    uint256 constant HS_BLESSED_CLASS_ID = 6;

    constructor() CandidateMove(Type.Faith, MoveClass.Physical, DEFAULT_PRIORITY, 2, 0) {}

    function _metaBasePower(IEngine engine, bytes32 battleKey, uint256 p, uint256 m)
        internal
        view
        override
        returns (uint32)
    {
        return engine.getMonStatusClass(battleKey, p, m) == HS_BLESSED_CLASS_ID ? BLESSED_POWER : BASE_POWER;
    }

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
        uint32 power = BASE_POWER;
        if (engine.clearMonStatus(attackerPlayerIndex, attackerMonIndex, HS_BLESSED_CLASS_ID)) {
            power = BLESSED_POWER;
        }
        _attack(engine, attackerPlayerIndex, attackerMonIndex, targetBits, power, rng);
    }
}
