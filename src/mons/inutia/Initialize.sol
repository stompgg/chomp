// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import "../../Constants.sol";
import "../../Enums.sol";
import {MoveMeta, StatBoostToApply} from "../../Structs.sol";

import {IEngine} from "../../IEngine.sol";
import {BasicEffect} from "../../effects/BasicEffect.sol";
import {TargetLib} from "../../lib/TargetLib.sol";
import {IMoveSet} from "../../moves/IMoveSet.sol";

contract Initialize is IMoveSet, BasicEffect {
    uint8 public constant ATTACK_BUFF_PERCENT = 50;
    uint8 public constant SP_ATTACK_BUFF_PERCENT = 50;

    function _initializeKey(uint256 playerIndex, uint256 monIndex) internal view returns (uint64) {
        return uint64(uint256(keccak256(abi.encode(playerIndex, monIndex, address(this)))));
    }

    function move(
        IEngine engine,
        bytes32 battleKey,
        uint256 attackerPlayerIndex,
        uint256 attackerMonIndex,
        uint256,
        uint256 activesPacked,
        uint16,
        uint256
    ) external {
        // Check if global KV is set
        uint192 flag = engine.getGlobalKV(battleKey, _initializeKey(attackerPlayerIndex, attackerMonIndex));
        if (flag == 0) {
            // Apply the buffs
            _applyBuff(engine, attackerPlayerIndex, attackerMonIndex);

            // Apply effect globally
            uint256 casterSlot = TargetLib.slotOfMon(activesPacked, attackerPlayerIndex, attackerMonIndex);
            engine.addEffect(2, attackerPlayerIndex, this, _encodeState(casterSlot, attackerMonIndex));
            // Set global KV to prevent this move doing anything until Inutia swaps out
            engine.setGlobalKV(_initializeKey(attackerPlayerIndex, attackerMonIndex), 1);
        }
        // Otherwise we don't do anything
    }

    function _applyBuff(IEngine engine, uint256 playerIndex, uint256 monIndex) internal {
        StatBoostToApply[] memory statBoosts = new StatBoostToApply[](2);
        statBoosts[0] = StatBoostToApply({
            stat: MonStateIndexName.SpecialAttack,
            boostPercent: SP_ATTACK_BUFF_PERCENT,
            boostType: StatBoostType.Multiply
        });
        statBoosts[1] = StatBoostToApply({
            stat: MonStateIndexName.Attack, boostPercent: ATTACK_BUFF_PERCENT, boostType: StatBoostType.Multiply
        });
        engine.addStatBoost(playerIndex, monIndex, statBoosts, StatBoostFlag.Temp);
    }

    function stamina(IEngine, bytes32, uint256, uint256) public pure returns (uint32) {
        return 2;
    }

    function priority(IEngine, bytes32, uint256) public pure returns (uint32) {
        return DEFAULT_PRIORITY;
    }

    function moveType(IEngine, bytes32) public pure returns (Type) {
        return Type.Faith;
    }

    function moveClass(IEngine, bytes32) public pure returns (MoveClass) {
        return MoveClass.Self;
    }

    /**
     *  Effect implementation
     */
    // Steps: OnMonSwitchIn, OnMonSwitchOut
    function getStepsBitmap() external pure override returns (uint32) {
        return 0x8030;
    }

    function _encodeState(uint256 casterSlot, uint256 monIndex) internal pure returns (bytes32) {
        return bytes32((casterSlot << 128) | monIndex);
    }

    function _decodeState(bytes32 data) internal pure returns (uint256 casterSlot, uint256 monIndex) {
        casterSlot = uint256(data) >> 128;
        monIndex = uint256(data) & type(uint128).max;
    }

    function onMonSwitchOut(
        IEngine engine,
        bytes32,
        uint256,
        bytes32 extraData,
        uint256 targetIndex,
        uint256 monIndex,
        uint256
    ) external override returns (bytes32 updatedExtraData, bool removeAfterRun) {
        // Clear the initialize lock, but do not remove effect
        (uint256 casterSlot, uint256 casterMonIndex) = _decodeState(extraData);
        if (TargetLib.sideOf(casterSlot) == targetIndex && casterMonIndex == monIndex) {
            engine.setGlobalKV(_initializeKey(targetIndex, monIndex), 0);
        }
        return (extraData, false);
    }

    function onMonSwitchIn(
        IEngine engine,
        bytes32,
        uint256,
        bytes32 extraData,
        uint256 targetIndex,
        uint256 monIndex,
        uint256 activesPacked
    ) external override returns (bytes32 updatedExtraData, bool removeAfterRun) {
        (uint256 casterSlot,) = _decodeState(extraData);
        if (TargetLib.slotOfMon(activesPacked, targetIndex, monIndex) == casterSlot) {
            // Give the buff to the mon that takes the caster's slot
            _applyBuff(engine, targetIndex, monIndex);

            // We remove the effect from global tracking
            return (extraData, true);
        }
        return (extraData, false);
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
