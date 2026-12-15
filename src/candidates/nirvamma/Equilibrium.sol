// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import {DEFAULT_PRIORITY, NO_SLOT} from "../../Constants.sol";
import {MonStateIndexName, MoveClass, Type} from "../../Enums.sol";
import {IEngine} from "../../IEngine.sol";
import {TargetLib} from "../../lib/TargetLib.sol";
import {CandidateMove} from "../CandidateMove.sol";

/// Math Other, 2 stamina. Sets Nirvamma's and the target's HP to the average of their HP
/// percentages (each scaled to its own max HP).
contract Equilibrium is CandidateMove {
    constructor() CandidateMove(Type.Math, MoveClass.Other, DEFAULT_PRIORITY, 2, 0) {}

    function _setPermille(IEngine engine, bytes32 battleKey, uint256 p, uint256 m, int256 permille) internal {
        (uint32 maxHp, int32 delta) = engine.getMonHpState(battleKey, p, m);
        int256 cur = int256(uint256(maxHp)) + delta;
        int256 want = int256(uint256(maxHp)) * permille / 1000;
        if (want < 1) want = 1;
        int256 diff = want - cur;
        if (diff > 0) {
            engine.updateMonState(p, m, MonStateIndexName.Hp, int32(diff));
        } else if (diff < 0) {
            engine.dealDamage(p, m, int32(-diff));
        }
    }

    function _permille(IEngine engine, bytes32 battleKey, uint256 p, uint256 m) internal view returns (int256) {
        (uint32 maxHp, int32 delta) = engine.getMonHpState(battleKey, p, m);
        return (int256(uint256(maxHp)) + delta) * 1000 / int256(uint256(maxHp));
    }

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
        uint256 slot = TargetLib.lowestSlot(targetBits);
        if (slot == NO_SLOT) return;
        uint256 side = TargetLib.sideOf(slot);
        uint256 mon = TargetLib.activeAt(activesPacked, slot);
        int256 avg = (_permille(engine, battleKey, attackerPlayerIndex, attackerMonIndex)
                + _permille(engine, battleKey, side, mon)) / 2;
        _setPermille(engine, battleKey, attackerPlayerIndex, attackerMonIndex, avg);
        _setPermille(engine, battleKey, side, mon, avg);
    }
}
