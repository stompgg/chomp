// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import {DEFAULT_PRIORITY} from "../../Constants.sol";
import {MoveClass, Type} from "../../Enums.sol";
import {IEngine} from "../../IEngine.sol";
import {BasicEffect} from "../../effects/BasicEffect.sol";
import {IEffect} from "../../effects/IEffect.sol";
import {TargetLib} from "../../lib/TargetLib.sol";
import {CandidateMove} from "../CandidateMove.sol";

/// Nature Other, 2 stamina. Plants a carrot: at the end of the 2nd round after casting, whichever
/// mon is active on Sofabbi's side heals 1/3 of its max HP. One planted carrot at a time.
contract PlantedCarrot is CandidateMove, BasicEffect {
    int32 public constant HEAL_DENOM = 3;
    uint256 public constant DELAY = 2;
    uint256 constant PC_GLOBAL_TARGET = 2;

    constructor() CandidateMove(Type.Nature, MoveClass.Other, DEFAULT_PRIORITY, 2, 0) {}

    // extraData: [roundsLeft bits 0-7 | side bits 8-15]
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
        (bool exists,,) = engine.getEffectData(battleKey, PC_GLOBAL_TARGET, 0, address(this));
        if (exists) return;
        engine.addEffect(PC_GLOBAL_TARGET, 0, IEffect(address(this)), bytes32(DELAY | (attackerPlayerIndex << 8)));
    }

    // ALWAYS_APPLIES | RoundEnd
    function getStepsBitmap() external pure override returns (uint32) {
        return 0x00008004;
    }

    function onRoundEnd(IEngine engine, bytes32 battleKey, uint256, bytes32 extraData, uint256, uint256, uint256 activesPacked)
        external
        override
        returns (bytes32, bool)
    {
        uint256 data = uint256(extraData);
        uint256 left = data & 0xFF;
        if (left > 1) {
            return (bytes32(data - 1), false);
        }
        uint256 side = (data >> 8) & 0xFF;
        uint256 mon = TargetLib.activeAt(activesPacked, TargetLib.toAbsSlot(side, 0));
        _heal(engine, battleKey, side, mon, _maxHp(engine, battleKey, side, mon) / HEAL_DENOM);
        return (extraData, true);
    }
}
