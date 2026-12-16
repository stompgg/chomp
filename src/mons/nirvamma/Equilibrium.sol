// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import "../../Constants.sol";
import "../../Enums.sol";

import {IEngine} from "../../IEngine.sol";
import {MoveMeta} from "../../Structs.sol";
import {TargetLib} from "../../lib/TargetLib.sol";
import {IMoveSet} from "../../moves/IMoveSet.sol";

/// @notice Sets Nirvamma's and the target's HP to the average of their HP percentages, each scaled
///         back to its own max HP (the lower one heals, the higher one takes damage).
contract Equilibrium is IMoveSet {
    int256 constant PERMILLE = 1000;

    function move(
        IEngine engine,
        bytes32 battleKey,
        uint256 attackerPlayerIndex,
        uint256 attackerMonIndex,
        uint256 targetBits,
        uint256 activesPacked,
        uint16,
        uint256
    ) external {
        uint256 targetSlot = TargetLib.lowestSlot(targetBits);
        if (targetSlot == NO_SLOT) {
            return;
        }
        uint256 defenderPlayerIndex = TargetLib.sideOf(targetSlot);
        uint256 defenderMonIndex = TargetLib.activeAt(activesPacked, targetSlot);

        (uint32 aMax, int32 aDelta) = engine.getMonHpState(battleKey, attackerPlayerIndex, attackerMonIndex);
        (uint32 dMax, int32 dDelta) = engine.getMonHpState(battleKey, defenderPlayerIndex, defenderMonIndex);
        int256 aPermille = (int256(uint256(aMax)) + aDelta) * PERMILLE / int256(uint256(aMax));
        int256 dPermille = (int256(uint256(dMax)) + dDelta) * PERMILLE / int256(uint256(dMax));
        int256 avg = (aPermille + dPermille) / 2;

        _setPermille(engine, attackerPlayerIndex, attackerMonIndex, aMax, aDelta, avg);
        _setPermille(engine, defenderPlayerIndex, defenderMonIndex, dMax, dDelta, avg);
    }

    function _setPermille(IEngine engine, uint256 playerIndex, uint256 monIndex, uint32 maxHp, int32 delta, int256 permille)
        internal
    {
        int256 current = int256(uint256(maxHp)) + delta;
        int256 target = int256(uint256(maxHp)) * permille / PERMILLE;
        if (target < 1) {
            target = 1; // never KOs either mon
        }
        int256 diff = target - current;
        // A direct HP write, not damage, so damage reactions (Bless, Adaptor, rebounds) don't fire.
        if (diff != 0) {
            engine.updateMonState(playerIndex, monIndex, MonStateIndexName.Hp, int32(diff));
        }
    }

    function stamina(IEngine, bytes32, uint256, uint256) public pure returns (uint32) {
        return 2;
    }

    function priority(IEngine, bytes32, uint256) public pure returns (uint32) {
        return DEFAULT_PRIORITY;
    }

    function moveType(IEngine, bytes32) public pure returns (Type) {
        return Type.Math;
    }

    function moveClass(IEngine, bytes32) public pure returns (MoveClass) {
        return MoveClass.Other;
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
