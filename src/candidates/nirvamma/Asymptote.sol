// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import {DEFAULT_PRIORITY} from "../../Constants.sol";
import {MoveClass, Type} from "../../Enums.sol";
import {IEngine} from "../../IEngine.sol";
import {BasicEffect} from "../../effects/BasicEffect.sol";
import {IEffect} from "../../effects/IEffect.sol";
import {TargetLib} from "../../lib/TargetLib.sol";
import {CandidateMove} from "../CandidateMove.sol";

/// Math Self, +1 priority, 1 stamina. For the rest of the round Nirvamma cannot drop below 1 HP.
/// Fails if used the previous round.
contract Asymptote is CandidateMove, BasicEffect {
    constructor() CandidateMove(Type.Math, MoveClass.Self, DEFAULT_PRIORITY + 1, 1, 0) {}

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
        uint64 key = _kvKey(attackerPlayerIndex, attackerMonIndex);
        uint256 turn = engine.getTurnIdForBattleState(battleKey);
        uint256 last = uint256(engine.getGlobalKV(battleKey, key));
        engine.setGlobalKV(key, uint192(turn + 1));
        if (last != 0 && last == turn) return;
        engine.addEffect(attackerPlayerIndex, attackerMonIndex, IEffect(address(this)), bytes32(0));
    }

    // PreDamage context | ALWAYS_APPLIES | PreDamage, OnMonSwitchOut, RoundEnd
    function getStepsBitmap() external pure override returns (uint32) {
        return 0x02008224;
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
        (uint32 maxHp, int32 delta) = engine.getMonHpState(battleKey, targetIndex, monIndex);
        int32 cur = int32(maxHp) + delta;
        int32 incoming = TargetLib.hookPreDamage(ctx);
        if (incoming >= cur) {
            engine.setPreDamage(cur > 1 ? cur - 1 : int32(0));
        }
        return (extraData, false);
    }

    function onRoundEnd(IEngine, bytes32, uint256, bytes32 extraData, uint256, uint256, uint256)
        external
        pure
        override
        returns (bytes32, bool)
    {
        return (extraData, true);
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
