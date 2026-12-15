// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import {DEFAULT_PRIORITY} from "../../Constants.sol";
import {MoveClass, Type} from "../../Enums.sol";
import {IEngine} from "../../IEngine.sol";
import {BasicEffect} from "../../effects/BasicEffect.sol";
import {IEffect} from "../../effects/IEffect.sol";
import {TargetLib} from "../../lib/TargetLib.sol";
import {CandidateMove} from "../CandidateMove.sol";

/// Liquid Self, 2 stamina. Until Glob switches out, no single source of damage can take more than
/// 1/3 of its max HP.
contract Gelatinous is CandidateMove, BasicEffect {
    int32 public constant CAP_DENOM = 3;

    constructor() CandidateMove(Type.Liquid, MoveClass.Self, DEFAULT_PRIORITY, 2, 0) {}

    function move(
        IEngine engine,
        bytes32 battleKey,
        uint256 attackerPlayerIndex,
        uint256 attackerMonIndex,
        uint256,
        uint256,
        uint16,
        uint256
    ) external {
        (bool exists,,) = engine.getEffectData(battleKey, attackerPlayerIndex, attackerMonIndex, address(this));
        if (exists) return;
        engine.addEffect(attackerPlayerIndex, attackerMonIndex, IEffect(address(this)), bytes32(0));
    }

    // PreDamage context | ALWAYS_APPLIES | PreDamage, OnMonSwitchOut
    function getStepsBitmap() external pure override returns (uint32) {
        return 0x02008220;
    }

    function onPreDamage(
        IEngine engine,
        bytes32 battleKey,
        uint256,
        bytes32 extraData,
        uint256 targetIndex,
        uint256 monIndex,
        uint256 ctx,
        uint256
    ) external override returns (bytes32, bool) {
        int32 cap = _maxHp(engine, battleKey, targetIndex, monIndex) / CAP_DENOM;
        if (TargetLib.hookPreDamage(ctx) > cap) {
            engine.setPreDamage(cap);
        }
        return (extraData, false);
    }

    function onMonSwitchOut(IEngine, bytes32, uint256, bytes32 extraData, uint256, uint256, uint256)
        external
        pure
        override
        returns (bytes32, bool)
    {
        return (extraData, true);
    }
}
