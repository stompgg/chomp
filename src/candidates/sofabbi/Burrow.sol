// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import {DEFAULT_PRIORITY} from "../../Constants.sol";
import {MonStateIndexName, MoveClass, StatBoostFlag, StatBoostType, Type} from "../../Enums.sol";
import {IEngine} from "../../IEngine.sol";
import {BasicEffect} from "../../effects/BasicEffect.sol";
import {IEffect} from "../../effects/IEffect.sol";
import {CandidateMove} from "../CandidateMove.sol";

/// Nature Self, +2 priority, 2 stamina. Sofabbi takes no damage for the rest of the round. If it
/// blocked any damage, it gains +25% Attack (Temp, stacks). Fails if used the previous round.
contract Burrow is CandidateMove, BasicEffect {
    uint8 public constant ATTACK_BOOST_PERCENT = 25;

    constructor() CandidateMove(Type.Nature, MoveClass.Self, DEFAULT_PRIORITY + 2, 2, 0) {}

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
        if (last != 0 && last == turn) {
            return; // succeeded last round (stored turn+1 == this turn)
        }
        engine.setGlobalKV(key, uint192(turn + 1));
        engine.addEffect(attackerPlayerIndex, attackerMonIndex, IEffect(address(this)), bytes32(0));
    }

    // PreDamage context | ALWAYS_APPLIES | PreDamage, OnMonSwitchOut, RoundEnd
    function getStepsBitmap() external pure override returns (uint32) {
        return 0x02008224;
    }

    // The blocked flag lives in globalKV (PreDamage's returned extraData is not persisted).
    function _blockedKey(uint256 p, uint256 m) internal view returns (uint64) {
        return _kvKey(p, m) ^ 0xB10C;
    }

    function onPreDamage(
        IEngine engine,
        bytes32 battleKey,
        uint256,
        bytes32 extraData,
        uint256 targetIndex,
        uint256 monIndex,
        uint256,
        uint256
    ) external override returns (bytes32, bool) {
        engine.setPreDamage(0);
        engine.setGlobalKV(_blockedKey(targetIndex, monIndex), uint192(engine.getTurnIdForBattleState(battleKey) + 1));
        return (extraData, false);
    }

    function onRoundEnd(
        IEngine engine,
        bytes32 battleKey,
        uint256,
        bytes32 extraData,
        uint256 targetIndex,
        uint256 monIndex,
        uint256
    ) external override returns (bytes32, bool) {
        uint256 blocked = uint256(engine.getGlobalKV(battleKey, _blockedKey(targetIndex, monIndex)));
        if (blocked == engine.getTurnIdForBattleState(battleKey) + 1) {
            _boost(
                engine,
                targetIndex,
                monIndex,
                MonStateIndexName.Attack,
                ATTACK_BOOST_PERCENT,
                StatBoostType.Multiply,
                StatBoostFlag.Temp
            );
        }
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
