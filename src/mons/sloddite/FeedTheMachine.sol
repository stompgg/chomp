// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import "../../Constants.sol";
import "../../Enums.sol";

import {IEngine} from "../../IEngine.sol";
import {MoveMeta} from "../../Structs.sol";
import {TargetLib} from "../../lib/TargetLib.sol";
import {IMoveSet} from "../../moves/IMoveSet.sol";
import {SlodditeLib} from "./SlodditeLib.sol";

contract FeedTheMachine is IMoveSet {
    // Large enough to KO through halving effects such as Adaptor and King's Leisure.
    int32 public constant KO_DAMAGE = type(int32).max;
    // The first hit can be eaten whole by Blessed; the second lands.
    uint256 public constant MAX_ATTEMPTS = 2;

    function move(
        IEngine engine,
        bytes32 battleKey,
        uint256 attackerPlayerIndex,
        uint256 attackerMonIndex,
        uint256,
        uint256 activesPacked,
        uint16 extraData,
        uint256
    ) external {
        uint256 food = uint256(extraData);
        if (!_validFood(engine, battleKey, attackerPlayerIndex, attackerMonIndex, activesPacked, food)) {
            return;
        }
        for (uint256 i; i < MAX_ATTEMPTS; ++i) {
            engine.dealDamage(attackerPlayerIndex, food, KO_DAMAGE);
            if ((engine.getKOBitmap(battleKey, attackerPlayerIndex) >> food) & 1 != 0) {
                break;
            }
        }
        if ((engine.getKOBitmap(battleKey, attackerPlayerIndex) >> food) & 1 == 0) {
            return;
        }
        SlodditeLib.recordFed(engine, attackerPlayerIndex, food);

        (, int32 hpDelta) = engine.getMonHpState(battleKey, attackerPlayerIndex, attackerMonIndex);
        if (hpDelta < 0) {
            engine.updateMonState(attackerPlayerIndex, attackerMonIndex, MonStateIndexName.Hp, -hpDelta);
        }
        int32 base = int32(
            engine.getMonValueForBattle(battleKey, attackerPlayerIndex, attackerMonIndex, MonStateIndexName.Stamina)
        );
        int32 current =
            engine.getMonCurrentValue(battleKey, attackerPlayerIndex, attackerMonIndex, MonStateIndexName.Stamina);
        if (current < base) {
            engine.updateMonState(attackerPlayerIndex, attackerMonIndex, MonStateIndexName.Stamina, base - current);
        }
    }

    /// @dev Living, benched, not Sloddite, and inside Sloddite's own roster window (its seat in Multi).
    function _validFood(
        IEngine engine,
        bytes32 battleKey,
        uint256 side,
        uint256 slodditeIndex,
        uint256 activesPacked,
        uint256 food
    ) internal view returns (bool) {
        uint256 slot = TargetLib.slotOfMon(activesPacked, side, slodditeIndex);
        if (slot == NO_SLOT || food == slodditeIndex) {
            return false;
        }
        (uint256 lo, uint256 hi, uint256 koBitmap) = engine.getSlotSwitchWindow(battleKey, side, slot & 1);
        if (food < lo || food >= hi || (koBitmap >> food) & 1 != 0) {
            return false;
        }
        return TargetLib.activeAt(activesPacked, side << 1) != food
            && TargetLib.activeAt(activesPacked, (side << 1) | 1) != food;
    }

    function stamina(IEngine, bytes32, uint256, uint256) public pure returns (uint32) {
        return 1;
    }

    function priority(IEngine, bytes32, uint256) public pure returns (uint32) {
        return DEFAULT_PRIORITY;
    }

    function moveType(IEngine, bytes32) public pure returns (Type) {
        return Type.Metal;
    }

    function moveClass(IEngine, bytes32) public pure returns (MoveClass) {
        return MoveClass.Self;
    }

    function getMeta(IEngine engine, bytes32 battleKey, uint256 attackerPlayerIndex, uint256 attackerMonIndex)
        external
        pure
        returns (MoveMeta memory)
    {
        return MoveMeta({
            moveType: moveType(engine, battleKey),
            moveClass: moveClass(engine, battleKey),
            priority: priority(engine, battleKey, attackerPlayerIndex),
            stamina: stamina(engine, battleKey, attackerPlayerIndex, attackerMonIndex),
            basePower: 0
        });
    }
}
