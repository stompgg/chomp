// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import {MoveClass, Type} from "../../src/Enums.sol";
import {IEngine} from "../../src/IEngine.sol";

import {MockMove} from "./MockMove.sol";

contract EditEffectAttack is MockMove(Type.Fire, MoveClass.Physical, 0, 1) {
    function move(
        IEngine engine,
        bytes32,
        uint256,
        uint256,
        uint256 targetBits,
        uint256 activesPacked,
        uint16 extraData,
        uint256
    ) external {
        // Unpack extraData (16 bits): bits 0..1 = targetIndex (0=p0, 1=p1, 2=global),
        // bits 2..15 = effectIndex.
        uint256 targetIndex = uint256(extraData) & 0x3;
        uint256 effectIndex = uint256(extraData) >> 2;
        engine.editEffect(targetIndex, effectIndex, bytes32(uint256(69)));
    }
}
