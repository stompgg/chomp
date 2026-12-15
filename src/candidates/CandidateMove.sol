// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import {
    DEFAULT_ACCURACY,
    DEFAULT_CRIT_RATE,
    DEFAULT_VOL,
    MOVE_INDEX_MASK,
    MOVE_INDEX_OFFSET,
    NO_SLOT,
    SWITCH_MOVE_INDEX
} from "../Constants.sol";
import {MonStateIndexName, MoveClass, StatBoostFlag, StatBoostType, Type} from "../Enums.sol";
import {IEngine} from "../IEngine.sol";
import {MoveDecision, MoveMeta, StatBoostToApply} from "../Structs.sol";
import {TargetLib} from "../lib/TargetLib.sol";
import {IMoveSet} from "../moves/IMoveSet.sol";
import {MoveSlotLib} from "../moves/MoveSlotLib.sol";

/// @notice Prototype base for unlockable-move candidates (balance study only, not deployed).
///         Fixed metadata lives in immutables; dynamic moves override the public getters.
abstract contract CandidateMove is IMoveSet {
    Type immutable MOVE_TYPE;
    MoveClass immutable MOVE_CLASS;
    uint32 immutable PRIORITY;
    uint32 immutable STAMINA;
    uint32 immutable META_BASE_POWER;

    constructor(Type moveType_, MoveClass moveClass_, uint32 priority_, uint32 stamina_, uint32 metaBasePower_) {
        MOVE_TYPE = moveType_;
        MOVE_CLASS = moveClass_;
        PRIORITY = priority_;
        STAMINA = stamina_;
        META_BASE_POWER = metaBasePower_;
    }

    function priority(IEngine, bytes32, uint256) public view virtual returns (uint32) {
        return PRIORITY;
    }

    function stamina(IEngine, bytes32, uint256, uint256) public view virtual returns (uint32) {
        return STAMINA;
    }

    function moveType(IEngine, bytes32) public view returns (Type) {
        return MOVE_TYPE;
    }

    function moveClass(IEngine, bytes32) public view returns (MoveClass) {
        return MOVE_CLASS;
    }

    function _metaBasePower(IEngine, bytes32, uint256, uint256) internal view virtual returns (uint32) {
        return META_BASE_POWER;
    }

    function getMeta(IEngine engine, bytes32 battleKey, uint256 attackerPlayerIndex, uint256 attackerMonIndex)
        external
        view
        returns (MoveMeta memory)
    {
        return MoveMeta({
            moveType: MOVE_TYPE,
            moveClass: MOVE_CLASS,
            priority: priority(engine, battleKey, attackerPlayerIndex),
            stamina: stamina(engine, battleKey, attackerPlayerIndex, attackerMonIndex),
            basePower: _metaBasePower(engine, battleKey, attackerPlayerIndex, attackerMonIndex)
        });
    }

    // ----- helpers -----

    function _attack(
        IEngine engine,
        uint256 attackerPlayerIndex,
        uint256 attackerMonIndex,
        uint256 targetBits,
        uint32 basePower,
        uint256 rng
    ) internal returns (int32 damage) {
        (damage,) = engine.dispatchCustomAttack(
            attackerPlayerIndex,
            attackerMonIndex,
            targetBits,
            basePower,
            DEFAULT_ACCURACY,
            DEFAULT_VOL,
            MOVE_TYPE,
            MOVE_CLASS,
            rng,
            DEFAULT_CRIT_RATE
        );
    }

    /// @dev True if the mon in `targetSlot` committed to a Physical/Special move this turn.
    function _choseDamagingMove(IEngine engine, bytes32 battleKey, uint256 targetSlot, uint256 targetMonIndex)
        internal
        view
        returns (bool)
    {
        uint256 side = TargetLib.sideOf(targetSlot);
        MoveDecision memory d = engine.getMoveDecisionForSlot(battleKey, side, TargetLib.slotIndexOf(targetSlot));
        uint256 stored = d.packedMoveIndex & MOVE_INDEX_MASK;
        if (stored == 0 || stored >= SWITCH_MOVE_INDEX) {
            return false;
        }
        uint256 raw = engine.getMoveForMonForBattle(battleKey, side, targetMonIndex, stored - MOVE_INDEX_OFFSET);
        if (raw == 0) {
            return false;
        }
        MoveClass c = MoveSlotLib.moveClass(raw, engine, battleKey);
        return c == MoveClass.Physical || c == MoveClass.Special;
    }

    function _choseSwitch(IEngine engine, bytes32 battleKey, uint256 targetSlot) internal view returns (bool) {
        MoveDecision memory d = engine.getMoveDecisionForSlot(
            battleKey, TargetLib.sideOf(targetSlot), TargetLib.slotIndexOf(targetSlot)
        );
        return (d.packedMoveIndex & MOVE_INDEX_MASK) == SWITCH_MOVE_INDEX;
    }

    /// @dev Heal up to `amount`, never above max HP. Returns the amount healed.
    function _heal(IEngine engine, bytes32 battleKey, uint256 playerIndex, uint256 monIndex, int32 amount)
        internal
        returns (int32)
    {
        (, int32 hpDelta) = engine.getMonHpState(battleKey, playerIndex, monIndex);
        if (hpDelta >= 0 || amount <= 0) {
            return 0;
        }
        if (amount > -hpDelta) {
            amount = -hpDelta;
        }
        engine.updateMonState(playerIndex, monIndex, MonStateIndexName.Hp, amount);
        return amount;
    }

    function _boost(
        IEngine engine,
        uint256 playerIndex,
        uint256 monIndex,
        MonStateIndexName stat,
        uint8 pct,
        StatBoostType kind,
        StatBoostFlag flag
    ) internal {
        StatBoostToApply[] memory b = new StatBoostToApply[](1);
        b[0] = StatBoostToApply({stat: stat, boostPercent: pct, boostType: kind});
        engine.addStatBoost(playerIndex, monIndex, b, flag);
    }

    function _maxHp(IEngine engine, bytes32 battleKey, uint256 playerIndex, uint256 monIndex)
        internal
        view
        returns (int32)
    {
        (uint32 maxHp,) = engine.getMonHpState(battleKey, playerIndex, monIndex);
        return int32(maxHp);
    }

    function _kvKey(uint256 playerIndex, uint256 monIndex) internal view returns (uint64) {
        return uint64(uint256(keccak256(abi.encode(playerIndex, monIndex, address(this)))));
    }
}
