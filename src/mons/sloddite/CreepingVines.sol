// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import "../../Constants.sol";
import "../../Enums.sol";

import {IEngine} from "../../IEngine.sol";
import {MoveMeta} from "../../Structs.sol";
import {IEffect} from "../../effects/IEffect.sol";
import {StandardAttack} from "../../moves/StandardAttack.sol";
import {ATTACK_PARAMS} from "../../moves/StandardAttackStructs.sol";
import {ITypeCalculator} from "../../types/ITypeCalculator.sol";
import {SlodditeLib} from "./SlodditeLib.sol";

contract CreepingVines is StandardAttack {
    int32 public constant RECOIL_DENOM = 3;
    uint32 public constant FED_BASE_POWER = 125;

    constructor(ITypeCalculator TYPE_CALCULATOR)
        StandardAttack(
            address(msg.sender),
            TYPE_CALCULATOR,
            ATTACK_PARAMS({
                NAME: "Creeping Vines",
                BASE_POWER: 100,
                STAMINA_COST: 2,
                ACCURACY: 100,
                MOVE_TYPE: Type.Nature,
                MOVE_CLASS: MoveClass.Special,
                PRIORITY: DEFAULT_PRIORITY,
                CRIT_RATE: DEFAULT_CRIT_RATE,
                VOLATILITY: DEFAULT_VOL,
                EFFECT_ACCURACY: 0,
                EFFECT: IEffect(address(0))
            })
        )
    {}

    function move(
        IEngine engine,
        bytes32 battleKey,
        uint256 attackerPlayerIndex,
        uint256 attackerMonIndex,
        uint256 targetBits,
        uint256,
        uint16,
        uint256 rng
    ) public override {
        (, bytes32 eventType) = engine.dispatchStandardAttack(
            attackerPlayerIndex,
            attackerMonIndex,
            targetBits,
            _power(engine, battleKey, attackerPlayerIndex),
            accuracy(battleKey),
            volatility(battleKey),
            moveType(engine, battleKey),
            moveClass(engine, battleKey),
            critRate(battleKey),
            uint8(effectAccuracy(battleKey)),
            effect(battleKey),
            rng
        );
        // Recoil applies whenever the hit landed, including when Blessed absorbs the damage.
        if (eventType != MOVE_MISS_EVENT_TYPE) {
            int32 maxHp = int32(
                engine.getMonValueForBattle(battleKey, attackerPlayerIndex, attackerMonIndex, MonStateIndexName.Hp)
            );
            engine.dealDamage(attackerPlayerIndex, attackerMonIndex, maxHp / RECOIL_DENOM);
        }
    }

    function getMeta(IEngine engine, bytes32 battleKey, uint256 attackerPlayerIndex, uint256 attackerMonIndex)
        external
        view
        override
        returns (MoveMeta memory)
    {
        return MoveMeta({
            moveType: moveType(engine, battleKey),
            moveClass: moveClass(engine, battleKey),
            priority: priority(engine, battleKey, attackerPlayerIndex),
            stamina: stamina(engine, battleKey, attackerPlayerIndex, attackerMonIndex),
            basePower: _power(engine, battleKey, attackerPlayerIndex)
        });
    }

    function _power(IEngine engine, bytes32 battleKey, uint256 side) internal view returns (uint32) {
        (bool fed,) = SlodditeLib.lastFed(engine, battleKey, side);
        return fed ? FED_BASE_POWER : basePower(battleKey);
    }
}
