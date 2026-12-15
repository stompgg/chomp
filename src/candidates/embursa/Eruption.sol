// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import {DEFAULT_PRIORITY} from "../../Constants.sol";
import {MoveClass, Type} from "../../Enums.sol";
import {IEngine} from "../../IEngine.sol";
import {CandidateMove} from "../CandidateMove.sol";

/// Fire Special, 3 stamina. Power = 150 x (current HP / max HP), minimum 30.
contract Eruption is CandidateMove {
    uint32 public constant MAX_POWER = 150;
    uint32 public constant MIN_POWER = 30;

    constructor() CandidateMove(Type.Fire, MoveClass.Special, DEFAULT_PRIORITY, 3, 0) {}

    function _power(IEngine engine, bytes32 battleKey, uint256 p, uint256 m) internal view returns (uint32) {
        (uint32 maxHp, int32 delta) = engine.getMonHpState(battleKey, p, m);
        int256 cur = int256(uint256(maxHp)) + delta;
        if (cur <= 0 || maxHp == 0) return MIN_POWER;
        uint32 power = uint32(uint256(cur) * MAX_POWER / maxHp);
        return power < MIN_POWER ? MIN_POWER : power;
    }

    function _metaBasePower(IEngine engine, bytes32 battleKey, uint256 p, uint256 m)
        internal
        view
        override
        returns (uint32)
    {
        return _power(engine, battleKey, p, m);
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
        _attack(
            engine,
            attackerPlayerIndex,
            attackerMonIndex,
            targetBits,
            _power(engine, battleKey, attackerPlayerIndex, attackerMonIndex),
            rng
        );
    }
}
