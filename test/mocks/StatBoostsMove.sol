// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import "../../src/Constants.sol";
import "../../src/Enums.sol";
import "../../src/Structs.sol";

import {IEngine} from "../../src/IEngine.sol";

import {MockMove} from "./MockMove.sol";

contract StatBoostsMove is MockMove(Type.Air, MoveClass.Physical, 0, 0) {
    function move(
        IEngine engine,
        bytes32,
        uint256 attackerPlayerIndex,
        uint256,
        uint256 targetBits,
        uint256 activesPacked,
        uint16 extraData,
        uint256
    ) external {
        // Unpack the 12-bit payload: [boostAmount:7 | statIndex:3 | monIndex:2]; the boost
        // targets the submitter's own side.
        uint256 playerIndex = attackerPlayerIndex;
        uint256 monIndex = uint256(extraData) & 0x3;
        uint256 statIndex = (uint256(extraData) >> 2) & 0x7;
        int32 boostAmount = int32(uint32((uint256(extraData) >> 5) & 0x7F));

        StatBoostType boostType = StatBoostType.Multiply;

        StatBoostToApply[] memory statBoosts = new StatBoostToApply[](1);
        statBoosts[0] = StatBoostToApply({
            stat: MonStateIndexName(statIndex), boostPercent: uint8(uint32(boostAmount)), boostType: boostType
        });
        engine.addStatBoost(playerIndex, monIndex, statBoosts, StatBoostFlag.Temp);
    }
}
