// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import "../../Constants.sol";
import "../../Enums.sol";

import {IEngine} from "../../IEngine.sol";
import {MoveMeta} from "../../Structs.sol";
import {BasicEffect} from "../../effects/BasicEffect.sol";
import {IEffect} from "../../effects/IEffect.sol";
import {IMoveSet} from "../../moves/IMoveSet.sol";
import {SlodditeLib} from "./SlodditeLib.sol";

/// @notice One global effect instance; its data is a bitmask of the sides that own a hazard.
contract ThornsandShrapnel is IMoveSet, BasicEffect {
    int32 public constant HAZARD_DENOM = 12;
    int32 public constant FED_HAZARD_DENOM = 6;

    function move(
        IEngine engine,
        bytes32 battleKey,
        uint256 attackerPlayerIndex,
        uint256,
        uint256,
        uint256,
        uint16,
        uint256
    ) external {
        uint256 bit = uint256(1) << attackerPlayerIndex;
        (bool exists, uint256 effectIndex, bytes32 mask) = engine.getEffectData(battleKey, 2, 2, address(this));
        if (!exists) {
            engine.addEffect(2, 0, IEffect(address(this)), bytes32(bit));
        } else if (uint256(mask) & bit == 0) {
            engine.editEffect(2, effectIndex, bytes32(uint256(mask) | bit));
        }
    }

    // Steps: OnMonSwitchIn, ALWAYS_APPLIES.
    function getStepsBitmap() external pure override returns (uint32) {
        return 0x8010;
    }

    function onMonSwitchIn(
        IEngine engine,
        bytes32 battleKey,
        uint256,
        bytes32 extraData,
        uint256 targetIndex,
        uint256 monIndex,
        uint256
    ) external override returns (bytes32, bool) {
        uint256 caster = 1 - targetIndex;
        if (uint256(extraData) & (uint256(1) << caster) != 0) {
            (bool fed,) = SlodditeLib.lastFed(engine, battleKey, caster);
            (uint32 maxHp,) = engine.getMonHpState(battleKey, targetIndex, monIndex);
            engine.dealDamage(targetIndex, monIndex, int32(maxHp) / (fed ? FED_HAZARD_DENOM : HAZARD_DENOM));
        }
        return (extraData, false);
    }

    function stamina(IEngine, bytes32, uint256, uint256) public pure returns (uint32) {
        return 2;
    }

    function priority(IEngine, bytes32, uint256) public pure returns (uint32) {
        return DEFAULT_PRIORITY;
    }

    function moveType(IEngine, bytes32) public pure returns (Type) {
        return Type.Metal;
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
