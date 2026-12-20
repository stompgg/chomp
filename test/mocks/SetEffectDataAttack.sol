// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {MoveClass, Type} from "../../src/Enums.sol";
import {IEngine} from "../../src/IEngine.sol";

import {MockMove} from "./MockMove.sol";

contract SetEffectDataAttack is MockMove(Type.Fire, MoveClass.Physical, 0, 1) {
    bytes32 immutable DATA;

    constructor(bytes32 data) {
        DATA = data;
    }

    function move(IEngine engine, bytes32, uint256, uint256, uint256, uint256, uint16 extraData, uint256) external {
        uint256 targetIndex = uint256(extraData) & 0x3;
        uint256 effectIndex = uint256(extraData) >> 2;
        engine.editEffect(targetIndex, effectIndex, DATA);
    }
}
