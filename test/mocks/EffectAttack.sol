// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import "../../src/Constants.sol";
import "../../src/Enums.sol";
import "../../src/Structs.sol";

import {IEngine} from "../../src/IEngine.sol";
import {IEffect} from "../../src/effects/IEffect.sol";
import {TargetLib} from "../../src/lib/TargetLib.sol";

import {MockMove} from "./MockMove.sol";

contract EffectAttack is MockMove {
    struct Args {
        Type TYPE;
        uint32 STAMINA_COST;
        uint32 PRIORITY;
    }

    IEffect immutable EFFECT;

    constructor(IEffect _EFFECT, Args memory args)
        MockMove(args.TYPE, MoveClass.Physical, args.STAMINA_COST, args.PRIORITY)
    {
        EFFECT = _EFFECT;
    }

    function move(
        IEngine engine,
        bytes32,
        uint256 attackerPlayerIndex,
        uint256,
        uint256 targetBits,
        uint256 activesPacked,
        uint16,
        uint256
    ) external {
        uint256 defenderMonIndex = TargetLib.activeAt(activesPacked, TargetLib.lowestSlot(targetBits));
        uint256 targetIndex = (attackerPlayerIndex + 1) % 2;
        engine.addEffect(targetIndex, defenderMonIndex, EFFECT, bytes32(0));
    }
}
