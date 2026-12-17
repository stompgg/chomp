// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import "../../Constants.sol";
import "../../Enums.sol";

import {IEngine} from "../../IEngine.sol";
import {IAbility} from "../../abilities/IAbility.sol";
import {BasicEffect} from "../../effects/BasicEffect.sol";
import {IEffect} from "../../effects/IEffect.sol";
import {TargetLib} from "../../lib/TargetLib.sol";
import {MoveSlotLib} from "../../moves/MoveSlotLib.sol";

/// @notice When hit by an opposing move (at most once per turn), a ramping chance (1/3, 1/2, certain)
///         to give +1 stamina to a random living benched teammate, preferring those below base stamina.
/// @dev extraData: [lastAttemptTurn + 1 : 248 | misses : 8]. It persists across switch-outs.
contract Alchemize is IAbility, BasicEffect {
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
        uint256 turnTag = engine.getTurnIdForBattleState(battleKey) + 1;
        if (
            damage <= 0 || uint256(extraData) >> 8 == turnTag
                || !_fromOpposingMove(engine, battleKey, targetIndex, activesPacked, source)
        ) {
            return (extraData, false);
        }
        uint256 misses = uint256(extraData) & 0xFF;
        (uint256[8] memory eligible, uint256 count) = _eligible(engine, battleKey, targetIndex, monIndex, activesPacked);
        if (count == 0) {
            return (extraData, false);
        }
        uint256 roll = uint256(keccak256(abi.encode(rng, targetIndex, monIndex, "ALCHEMIZE")));
        // Thresholds out of 6: 2 (1/3), 3 (1/2), 6 (certain).
        uint256 threshold = misses == 0 ? 2 : misses == 1 ? 3 : 6;
        if (roll % 6 < threshold) {
            engine.updateMonState(targetIndex, eligible[(roll >> 8) % count], MonStateIndexName.Stamina, 1);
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

    function _eligible(IEngine engine, bytes32 battleKey, uint256 side, uint256 monIndex, uint256 activesPacked)
        internal
        view
        returns (uint256[8] memory eligible, uint256 count)
    {
        uint256 slot = TargetLib.slotOfMon(activesPacked, side, monIndex);
        (uint256 lo, uint256 hi, uint256 koBitmap) =
            engine.getSlotSwitchWindow(battleKey, side, slot == NO_SLOT ? 0 : slot & 1);
        uint256 a0 = TargetLib.activeAt(activesPacked, side << 1);
        uint256 a1 = TargetLib.activeAt(activesPacked, (side << 1) | 1);
        uint256[8] memory benched;
        uint256 benchedCount;
        for (uint256 i = lo; i < hi; ++i) {
            if (i == a0 || i == a1 || (koBitmap >> i) & 1 == 1) {
                continue;
            }
            benched[benchedCount++] = i;
            int32 delta = engine.getMonStateForBattle(battleKey, side, i, MonStateIndexName.Stamina);
            if (delta != CLEARED_MON_STATE_SENTINEL && delta < 0) {
                eligible[count++] = i;
            }
        }
        // With every benched mate at or above base, any of them may go above it.
        if (count == 0) {
            return (benched, benchedCount);
        }
    }
}
