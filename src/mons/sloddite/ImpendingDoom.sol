// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import "../../Constants.sol";
import "../../Enums.sol";

import {IEngine} from "../../IEngine.sol";
import {MoveMeta} from "../../Structs.sol";
import {BasicEffect} from "../../effects/BasicEffect.sol";
import {IEffect} from "../../effects/IEffect.sol";
import {TargetLib} from "../../lib/TargetLib.sol";
import {IMoveSet} from "../../moves/IMoveSet.sol";
import {SlodditeLib} from "./SlodditeLib.sol";

/// @notice KOs the target at the end of the TURNS-th turn (FED_TURNS-th once the side has fed), counting this
///         one, wherever it is by then. Once per game per side.
contract ImpendingDoom is IMoveSet, BasicEffect {
    uint256 public constant TURNS = 5;
    uint256 public constant FED_TURNS = 3;
    int32 public constant KO_DAMAGE = type(int32).max;
    // The first hit can be eaten whole by Blessed; the second lands.
    uint256 public constant MAX_ATTEMPTS = 2;
    /// @dev The side's record: 0 unused, target mon + 1 while pending, SPENT after.
    uint192 public constant SPENT = 0xFF;

    function doomKey(uint256 side) public pure returns (uint64) {
        return uint64(uint256(keccak256(abi.encode("SLODDITE_DOOM", side))));
    }

    function move(
        IEngine engine,
        bytes32 battleKey,
        uint256 attackerPlayerIndex,
        uint256,
        uint256 targetBits,
        uint256 activesPacked,
        uint16,
        uint256
    ) external {
        if (engine.getGlobalKV(battleKey, doomKey(attackerPlayerIndex)) != 0) {
            return;
        }
        uint256 slot = TargetLib.lowestSlot(targetBits);
        if (slot == NO_SLOT) {
            return;
        }
        uint256 mon = TargetLib.activeAt(activesPacked, slot);
        uint256 side = TargetLib.sideOf(slot);
        if (mon == EMPTY_ACTIVE_LANE || (engine.getKOBitmap(battleKey, side) >> mon) & 1 != 0) {
            return;
        }
        (bool fed,) = SlodditeLib.lastFed(engine, battleKey, attackerPlayerIndex);
        engine.setGlobalKV(doomKey(attackerPlayerIndex), uint192(mon + 1));
        engine.addEffect(
            2,
            attackerPlayerIndex,
            IEffect(address(this)),
            // [caster side | target side 8 | target mon 8 | turns left 16]
            bytes32((attackerPlayerIndex << 32) | (side << 24) | (mon << 16) | (fed ? FED_TURNS : TURNS))
        );
    }

    // Steps: RoundEnd, ALWAYS_APPLIES
    function getStepsBitmap() external pure override returns (uint32) {
        return 0x8004;
    }

    function onRoundEnd(IEngine engine, bytes32 battleKey, uint256, bytes32 extraData, uint256, uint256, uint256)
        external
        override
        returns (bytes32, bool)
    {
        uint256 data = uint256(extraData);
        if (data & 0xFFFF > 1) {
            return (bytes32(data - 1), false);
        }
        uint256 side = (data >> 24) & 0xFF;
        uint256 mon = (data >> 16) & 0xFF;
        engine.setGlobalKV(doomKey(data >> 32), SPENT);
        for (uint256 i; i < MAX_ATTEMPTS; ++i) {
            if ((engine.getKOBitmap(battleKey, side) >> mon) & 1 != 0) {
                break;
            }
            engine.dealDamage(side, mon, KO_DAMAGE);
        }
        return (extraData, true);
    }

    function stamina(IEngine, bytes32, uint256, uint256) public pure returns (uint32) {
        return 3;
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
