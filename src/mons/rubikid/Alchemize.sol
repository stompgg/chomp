// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

// @inline-ability: singleton-local

import "../../Constants.sol";
import "../../Enums.sol";

import {IEngine} from "../../IEngine.sol";
import {IAbility} from "../../abilities/IAbility.sol";
import {BasicEffect} from "../../effects/BasicEffect.sol";
import {IEffect} from "../../effects/IEffect.sol";
import {SwitchTargetLib} from "../../lib/SwitchTargetLib.sol";
import {TargetLib} from "../../lib/TargetLib.sol";
import {MoveSlotLib} from "../../moves/MoveSlotLib.sol";

/// @notice When hit by an opposing move (at most once per turn), a ramping chance (1/3, 1/2, certain)
///         to give +1 stamina to a random living benched teammate, preferring those below base stamina.
/// @dev extraData: [lastAttemptTurn + 1 : 248 | misses : 8]. It persists across switch-outs.
contract Alchemize is IAbility, BasicEffect {
    int32 public constant STAMINA_GAIN = 1;
    uint256 public constant FIRST_CHANCE_DENOM = 3;
    uint256 public constant SECOND_CHANCE_DENOM = 2;

    function activateOnSwitch(IEngine engine, bytes32 battleKey, uint256 playerIndex, uint256 monIndex) external {
        (bool exists,,) = engine.getEffectData(battleKey, playerIndex, monIndex, address(this));
        if (!exists) {
            engine.addEffect(playerIndex, monIndex, IEffect(address(this)), bytes32(0));
        }
    }

    // Steps: AfterDamage, ALWAYS_APPLIES
    function getStepsBitmap() external pure override returns (uint32) {
        return 0x8040;
    }

    function onAfterDamage(
        IEngine engine,
        bytes32 battleKey,
        uint256 rng,
        bytes32 extraData,
        uint256 targetIndex,
        uint256 monIndex,
        uint256 activesPacked,
        int32 damage,
        uint256 source
    ) external override returns (bytes32, bool) {
        if (damage <= 0) {
            return (extraData, false);
        }
        uint256 turnTag = engine.getTurnIdForBattleState(battleKey) + 1;
        if (
            uint256(extraData) >> 8 == turnTag
                || !_fromOpposingMove(engine, battleKey, targetIndex, activesPacked, source)
        ) {
            return (extraData, false);
        }
        uint256 misses = uint256(extraData) & 0xFF;
        uint256 slot = TargetLib.slotOfMon(activesPacked, targetIndex, monIndex);
        (uint256 bench,,) = SwitchTargetLib.benchMask(
            engine,
            battleKey,
            targetIndex,
            slot == NO_SLOT ? 0 : slot & 1,
            TargetLib.activeAt(activesPacked, targetIndex << 1),
            TargetLib.activeAt(activesPacked, (targetIndex << 1) | 1)
        );
        bench &= ~(1 << monIndex); // Rubikid can be hit on the bench too
        if (bench == 0) {
            return (extraData, false);
        }
        uint256 roll = uint256(keccak256(abi.encode(rng, targetIndex, monIndex, "ALCHEMIZE")));
        // Thresholds out of 6; certain from the third try.
        uint256 threshold = misses == 0 ? 6 / FIRST_CHANCE_DENOM : misses == 1 ? 6 / SECOND_CHANCE_DENOM : 6;
        if (roll % 6 < threshold) {
            uint256 mate = _pickMate(engine, battleKey, targetIndex, bench, roll >> 8);
            engine.updateMonState(targetIndex, mate, MonStateIndexName.Stamina, STAMINA_GAIN);
            misses = 0;
        } else {
            misses += 1;
        }
        return (bytes32((turnTag << 8) | misses), false);
    }

    /// @dev True when `source` is the committed move of an opposing active (excludes statuses, fields, self-hits).
    function _fromOpposingMove(
        IEngine engine,
        bytes32 battleKey,
        uint256 targetIndex,
        uint256 activesPacked,
        uint256 source
    ) internal view returns (bool) {
        uint256 opp = 1 - targetIndex;
        for (uint256 s; s < 2; ++s) {
            uint256 mon = TargetLib.activeAt(activesPacked, (opp << 1) | s);
            if (mon == EMPTY_ACTIVE_LANE) {
                continue;
            }
            uint8 stored = engine.getMoveDecisionForSlot(battleKey, opp, s).packedMoveIndex & MOVE_INDEX_MASK;
            if (stored == 0 || stored >= SWITCH_MOVE_INDEX) {
                continue;
            }
            uint256 raw = engine.getMoveForMonForBattle(battleKey, opp, mon, stored - MOVE_INDEX_OFFSET);
            bool matches =
                MoveSlotLib.isInline(raw) ? raw == source : (source >> 160 == 0 && uint160(raw) == uint160(source));
            if (matches) {
                return true;
            }
        }
        return false;
    }

    /// @dev A random benched mate below base stamina; with none, any benched mate (it may go above base).
    function _pickMate(IEngine engine, bytes32 battleKey, uint256 side, uint256 bench, uint256 seed)
        internal
        view
        returns (uint256)
    {
        uint256[8] memory all;
        uint256[8] memory tired;
        uint256 allCount;
        uint256 tiredCount;
        for (uint256 i; i < 8; ++i) {
            if ((bench >> i) & 1 == 0) {
                continue;
            }
            all[allCount++] = i;
            if (engine.getMonStateForBattle(battleKey, side, i, MonStateIndexName.Stamina) < 0) {
                tired[tiredCount++] = i;
            }
        }
        return tiredCount != 0 ? tired[seed % tiredCount] : all[seed % allCount];
    }
}
