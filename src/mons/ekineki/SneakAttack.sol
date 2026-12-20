// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import "../../Constants.sol";
import "../../Enums.sol";
import "../../Structs.sol";

import {IEngine} from "../../IEngine.sol";
import {MoveMeta} from "../../Structs.sol";
import {BasicEffect} from "../../effects/BasicEffect.sol";
import {IEffect} from "../../effects/IEffect.sol";
import {AttackCalculator} from "../../moves/AttackCalculator.sol";
import {IMoveSet} from "../../moves/IMoveSet.sol";
import {ITypeCalculator} from "../../types/ITypeCalculator.sol";
import {NineNineNineLib} from "./NineNineNineLib.sol";

contract SneakAttack is IMoveSet, BasicEffect {
    uint32 public constant BASE_POWER = 70;
    uint32 public constant STAMINA_COST = 2;

    ITypeCalculator immutable TYPE_CALCULATOR;

    constructor(ITypeCalculator _TYPE_CALCULATOR) {
        TYPE_CALCULATOR = _TYPE_CALCULATOR;
    }

    function move(
        IEngine engine,
        bytes32 battleKey,
        uint256 attackerPlayerIndex,
        uint256 attackerMonIndex,
        uint256 targetBits,
        uint256 activesPacked,
        uint16 extraData,
        uint256 rng
    ) external {
        // Check if already used this switch-in (effect present = already used)
        (bool alreadyUsed,,) = engine.getEffectData(battleKey, attackerPlayerIndex, attackerMonIndex, address(this));
        if (alreadyUsed) {
            return;
        }

        uint256 defenderPlayerIndex = (attackerPlayerIndex + 1) % 2;
        uint256 targetMonIndex = uint256(extraData);

        // Get effective crit rate (checks 999 buff)
        uint32 effectiveCritRate = NineNineNineLib._getEffectiveCritRate(engine, battleKey, attackerPlayerIndex);

        // Explicit mon indices let this reach any opponent mon, not just an active one.
        DamageCalcContext memory ctx = engine.getDamageCalcContext(
            battleKey, attackerPlayerIndex, attackerMonIndex, defenderPlayerIndex, targetMonIndex
        );

        (int32 damage,) = AttackCalculator._calculateDamageFromContext(
            TYPE_CALCULATOR,
            ctx,
            BASE_POWER,
            DEFAULT_ACCURACY,
            DEFAULT_VOL,
            Type.Liquid,
            MoveClass.Special,
            rng,
            effectiveCritRate
        );

        if (damage != 0) {
            engine.dealDamage(defenderPlayerIndex, targetMonIndex, damage);
        }

        // Mark as used by adding local effect on the attacker's mon
        engine.addEffect(attackerPlayerIndex, attackerMonIndex, IEffect(address(this)), bytes32(0));
    }

    function stamina(IEngine, bytes32, uint256, uint256) public pure returns (uint32) {
        return STAMINA_COST;
    }

    function priority(IEngine, bytes32, uint256) public pure returns (uint32) {
        return DEFAULT_PRIORITY + 1;
    }

    function moveType(IEngine, bytes32) public pure returns (Type) {
        return Type.Liquid;
    }

    function moveClass(IEngine, bytes32) public pure returns (MoveClass) {
        return MoveClass.Special;
    }

    // IEffect implementation — local effect that cleans up on switch-out
    // Steps: OnMonSwitchOut
    function getStepsBitmap() external pure override returns (uint32) {
        return 0x8020;
    }

    function onMonSwitchOut(IEngine, bytes32, uint256, bytes32, uint256, uint256, uint256)
        external
        pure
        override
        returns (bytes32 updatedExtraData, bool removeAfterRun)
    {
        return (bytes32(0), true);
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
