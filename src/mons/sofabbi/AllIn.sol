// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import "../../Constants.sol";
import "../../Enums.sol";

import {IEngine} from "../../IEngine.sol";
import {MoveMeta} from "../../Structs.sol";
import {IMoveSet} from "../../moves/IMoveSet.sol";

/// @notice Spends ALL of Sofabbi's stamina for POWER_PER_STAMINA base power per stamina spent.
/// @dev The Engine deducts a move's stamina before `move()` runs, so All In nominally costs 1 and
///      drains whatever is left itself: power = POWER_PER_STAMINA x (1 + remaining).
contract AllIn is IMoveSet {
    uint32 public constant POWER_PER_STAMINA = 30;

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
        int32 remaining =
            engine.getMonCurrentValue(battleKey, attackerPlayerIndex, attackerMonIndex, MonStateIndexName.Stamina);
        if (remaining > 0) {
            engine.updateMonState(attackerPlayerIndex, attackerMonIndex, MonStateIndexName.Stamina, -remaining);
        } else {
            remaining = 0;
        }
        engine.dispatchCustomAttack(
            attackerPlayerIndex,
            attackerMonIndex,
            targetBits,
            uint32(remaining + 1) * POWER_PER_STAMINA,
            DEFAULT_ACCURACY,
            DEFAULT_VOL,
            moveType(engine, battleKey),
            moveClass(engine, battleKey),
            rng,
            DEFAULT_CRIT_RATE
        );
    }

    function stamina(IEngine, bytes32, uint256, uint256) public pure returns (uint32) {
        return 1;
    }

    function priority(IEngine, bytes32, uint256) public pure returns (uint32) {
        return DEFAULT_PRIORITY;
    }

    function moveType(IEngine, bytes32) public pure returns (Type) {
        return Type.Cyber;
    }

    function moveClass(IEngine, bytes32) public pure returns (MoveClass) {
        return MoveClass.Physical;
    }

    /// @dev basePower = this-turn damage: the power a cast now would hit for.
    function getMeta(IEngine engine, bytes32 battleKey, uint256 attackerPlayerIndex, uint256 attackerMonIndex)
        external
        view
        returns (MoveMeta memory)
    {
        int32 cur = engine.getMonCurrentValue(battleKey, attackerPlayerIndex, attackerMonIndex, MonStateIndexName.Stamina);
        return MoveMeta({
            moveType: moveType(engine, battleKey),
            moveClass: moveClass(engine, battleKey),
            priority: priority(engine, battleKey, attackerPlayerIndex),
            stamina: stamina(engine, battleKey, attackerPlayerIndex, attackerMonIndex),
            basePower: cur > 0 ? uint32(cur) * POWER_PER_STAMINA : 0
        });
    }
}
