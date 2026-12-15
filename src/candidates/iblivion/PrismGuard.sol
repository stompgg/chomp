// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import {DEFAULT_PRIORITY} from "../../Constants.sol";
import {MoveClass, Type} from "../../Enums.sol";
import {IEngine} from "../../IEngine.sol";
import {BasicEffect} from "../../effects/BasicEffect.sol";
import {IEffect} from "../../effects/IEffect.sol";
import {TargetLib} from "../../lib/TargetLib.sol";
import {Baselight} from "../../mons/iblivion/Baselight.sol";
import {CandidateMove} from "../CandidateMove.sol";

/// Yang Self, 2 stamina. For this round and the next, Iblivion takes 40% less damage, and at the
/// end of each of those rounds in which it was hit it gains 1 extra Baselight.
contract PrismGuard is CandidateMove, BasicEffect {
    int32 public constant DAMAGE_KEEP_PERCENT = 60;
    uint256 public constant DURATION = 2;

    Baselight immutable BASELIGHT;

    constructor(Baselight _BASELIGHT) CandidateMove(Type.Yang, MoveClass.Self, DEFAULT_PRIORITY, 2, 0) {
        BASELIGHT = _BASELIGHT;
    }

    // extraData: [roundsLeft bits 0-7 | hitThisRound bit 8]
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
        engine.addEffect(attackerPlayerIndex, attackerMonIndex, IEffect(address(this)), bytes32(DURATION));
    }

    // PreDamage context | ALWAYS_APPLIES | PreDamage, AfterDamage, OnMonSwitchOut, RoundEnd
    function getStepsBitmap() external pure override returns (uint32) {
        return 0x02008264;
    }

    function onPreDamage(IEngine engine, bytes32, uint256, bytes32 extraData, uint256, uint256, uint256 ctx, uint256)
        external
        override
        returns (bytes32, bool)
    {
        engine.setPreDamage((TargetLib.hookPreDamage(ctx) * DAMAGE_KEEP_PERCENT) / 100);
        return (extraData, false);
    }

    function onAfterDamage(IEngine, bytes32, uint256, bytes32 extraData, uint256, uint256, uint256, int32 damage, uint256)
        external
        pure
        override
        returns (bytes32, bool)
    {
        if (damage > 0) {
            return (bytes32(uint256(extraData) | 0x100), false);
        }
        return (extraData, false);
    }

    function onRoundEnd(IEngine engine, bytes32 battleKey, uint256, bytes32 extraData, uint256 targetIndex, uint256 monIndex, uint256)
        external
        override
        returns (bytes32, bool)
    {
        uint256 data = uint256(extraData);
        if (data & 0x100 != 0) {
            uint256 level = BASELIGHT.getBaselightLevel(engine, battleKey, targetIndex, monIndex);
            BASELIGHT.setBaselightLevel(engine, battleKey, targetIndex, monIndex, level + 1);
        }
        uint256 left = data & 0xFF;
        if (left <= 1) {
            return (extraData, true);
        }
        return (bytes32(left - 1), false);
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
