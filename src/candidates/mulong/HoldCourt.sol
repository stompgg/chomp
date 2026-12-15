// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import {DEFAULT_PRIORITY} from "../../Constants.sol";
import {MonStateIndexName, MoveClass, StatBoostFlag, StatBoostType, Type} from "../../Enums.sol";
import {IEngine} from "../../IEngine.sol";
import {StatBoostToApply} from "../../Structs.sol";
import {BasicEffect} from "../../effects/BasicEffect.sol";
import {IEffect} from "../../effects/IEffect.sol";
import {TargetLib} from "../../lib/TargetLib.sol";
import {KingsLeisure} from "../../mons/mulong/KingsLeisure.sol";
import {CandidateMove} from "../CandidateMove.sol";

/// Air Self, 1 stamina. Re-enters King's Leisure: for 3 rounds Mulong takes and deals half
/// damage. Fails while King's Leisure (or a previous Hold Court) is still running. Ends on
/// switch-out.
contract HoldCourt is CandidateMove, BasicEffect {
    uint256 public constant DURATION = 3;
    uint8 public constant ATTACK_DEBUFF_PERCENT = 50;
    int32 public constant DAMAGE_DENOM = 2;

    KingsLeisure immutable KINGS_LEISURE;

    constructor(KingsLeisure _KINGS_LEISURE) CandidateMove(Type.Air, MoveClass.Self, DEFAULT_PRIORITY, 1, 0) {
        KINGS_LEISURE = _KINGS_LEISURE;
    }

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
        (bool kl,,) = engine.getEffectData(battleKey, attackerPlayerIndex, attackerMonIndex, address(KINGS_LEISURE));
        (bool mine,,) = engine.getEffectData(battleKey, attackerPlayerIndex, attackerMonIndex, address(this));
        if (kl || mine) return;
        StatBoostToApply[] memory b = new StatBoostToApply[](2);
        b[0] = StatBoostToApply({
            stat: MonStateIndexName.Attack, boostPercent: ATTACK_DEBUFF_PERCENT, boostType: StatBoostType.Divide
        });
        b[1] = StatBoostToApply({
            stat: MonStateIndexName.SpecialAttack, boostPercent: ATTACK_DEBUFF_PERCENT, boostType: StatBoostType.Divide
        });
        engine.addStatBoost(attackerPlayerIndex, attackerMonIndex, b, StatBoostFlag.Perm);
        engine.addEffect(attackerPlayerIndex, attackerMonIndex, IEffect(address(this)), bytes32(DURATION));
    }

    // PreDamage context | ALWAYS_APPLIES | PreDamage, OnMonSwitchOut, OnRemove, RoundEnd
    function getStepsBitmap() external pure override returns (uint32) {
        return 0x0200822C;
    }

    function onPreDamage(IEngine engine, bytes32, uint256, bytes32 extraData, uint256, uint256, uint256 ctx, uint256)
        external
        override
        returns (bytes32, bool)
    {
        engine.setPreDamage(TargetLib.hookPreDamage(ctx) / DAMAGE_DENOM);
        return (extraData, false);
    }

    function onRoundEnd(IEngine, bytes32, uint256, bytes32 extraData, uint256, uint256, uint256)
        external
        pure
        override
        returns (bytes32, bool)
    {
        uint256 left = uint256(extraData);
        if (left <= 1) return (extraData, true);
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

    function onRemove(IEngine engine, bytes32, bytes32, uint256 targetIndex, uint256 monIndex, uint256)
        external
        override
    {
        engine.removeStatBoost(targetIndex, monIndex, StatBoostFlag.Perm);
    }
}
