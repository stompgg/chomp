// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import {DEFAULT_PRIORITY, NO_SLOT} from "../../Constants.sol";
import {MoveClass, Type} from "../../Enums.sol";
import {IEngine} from "../../IEngine.sol";
import {DamageCalcContext} from "../../Structs.sol";
import {TargetLib} from "../../lib/TargetLib.sol";
import {AttackCalculator} from "../../moves/AttackCalculator.sol";
import {ITypeCalculator} from "../../types/ITypeCalculator.sol";
import {CandidateMove} from "../CandidateMove.sol";

/// Math Physical, 80 BP, 3 stamina. Damage uses unmodified stats on both sides: ignores every
/// stat boost or drop (the target's Defense boosts and Nirvamma's own Attack drops alike).
/// No damage variance and no crits.
contract Invariant is CandidateMove {
    uint32 public constant BASE_POWER = 80;

    ITypeCalculator immutable TYPE_CALCULATOR;

    constructor(ITypeCalculator _TYPE_CALCULATOR)
        CandidateMove(Type.Math, MoveClass.Physical, DEFAULT_PRIORITY, 3, BASE_POWER)
    {
        TYPE_CALCULATOR = _TYPE_CALCULATOR;
    }

    function move(
        IEngine engine,
        bytes32 battleKey,
        uint256 attackerPlayerIndex,
        uint256 attackerMonIndex,
        uint256 targetBits,
        uint256 activesPacked,
        uint16,
        uint256 rng
    ) external {
        uint256 slot = TargetLib.lowestSlot(targetBits);
        if (slot == NO_SLOT) return;
        uint256 side = TargetLib.sideOf(slot);
        uint256 mon = TargetLib.activeAt(activesPacked, slot);
        DamageCalcContext memory ctx =
            engine.getDamageCalcContext(battleKey, attackerPlayerIndex, attackerMonIndex, side, mon);
        ctx.attackerAttackDelta = 0;
        ctx.attackerSpAtkDelta = 0;
        ctx.defenderDefDelta = 0;
        ctx.defenderSpDefDelta = 0;
        (int32 damage,) = AttackCalculator._calculateDamageFromContext(
            TYPE_CALCULATOR, ctx, BASE_POWER, 100, 0, Type.Math, MoveClass.Physical, rng, 0
        );
        if (damage > 0) {
            engine.dealDamage(side, mon, damage);
        }
    }
}
