// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {MonStateIndexName} from "../../src/Enums.sol";
import {IEngine} from "../../src/IEngine.sol";
import {BasicEffect} from "../../src/effects/BasicEffect.sol";

/// @dev Counts PreDamage, AfterDamage and OnUpdateMonState runs per roster mon of side 1.
contract HookCounterEffect is BasicEffect {
    mapping(uint256 monIndex => uint256) public preDamage;
    mapping(uint256 monIndex => uint256) public afterDamage;
    mapping(uint256 monIndex => uint256) public updates;

    // Steps: AfterDamage, OnUpdateMonState, PreDamage
    function getStepsBitmap() external pure override returns (uint32) {
        return 0x340;
    }

    function onPreDamage(IEngine, bytes32, uint256, bytes32 data, uint256, uint256 monIndex, uint256, uint256)
        external
        override
        returns (bytes32, bool)
    {
        ++preDamage[monIndex];
        return (data, false);
    }

    function onAfterDamage(
        IEngine,
        bytes32,
        uint256,
        bytes32 data,
        uint256,
        uint256 monIndex,
        uint256,
        int32,
        uint256
    ) external override returns (bytes32, bool) {
        ++afterDamage[monIndex];
        return (data, false);
    }

    function onUpdateMonState(
        IEngine,
        bytes32,
        uint256,
        bytes32 data,
        uint256,
        uint256 monIndex,
        uint256,
        MonStateIndexName,
        int32
    ) external override returns (bytes32, bool) {
        ++updates[monIndex];
        return (data, false);
    }
}
