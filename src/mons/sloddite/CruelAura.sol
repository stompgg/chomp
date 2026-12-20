// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import "../../Constants.sol";
import "../../Enums.sol";
import {EffectInstance} from "../../Structs.sol";

import {IEngine} from "../../IEngine.sol";
import {IAbility} from "../../abilities/IAbility.sol";
import {BasicEffect} from "../../effects/BasicEffect.sol";
import {IEffect} from "../../effects/IEffect.sol";
import {TargetLib} from "../../lib/TargetLib.sol";

/// @notice Resting chips the opposing mon at AfterMove; the stamina loss lands at RoundEnd, after the
///         rest regen, so it nets +1 per rest from any stamina and never dips below 0.
contract CruelAura is IAbility, BasicEffect {
    uint32 public constant BASE_POWER = 30;
    int32 public constant STAMINA_LOSS = 1;

    function activateOnSwitch(IEngine engine, bytes32 battleKey, uint256 playerIndex, uint256 monIndex) external {
        (bool exists,,) = engine.getEffectData(battleKey, playerIndex, monIndex, address(this));
        if (!exists) {
            engine.addEffect(playerIndex, monIndex, IEffect(address(this)), bytes32(0));
        }
    }

    // Steps: RoundEnd, AfterMove, ALWAYS_APPLIES; fresh AfterMove context for rest detection.
    function getStepsBitmap() external pure override returns (uint32) {
        return 0x00808084;
    }

    function onAfterMove(
        IEngine engine,
        bytes32 battleKey,
        uint256 rng,
        bytes32 extraData,
        uint256 targetIndex,
        uint256 monIndex,
        uint256 hookContext
    ) external override returns (bytes32, bool) {
        uint256 ownSlot = TargetLib.slotOfMon(hookContext, targetIndex, monIndex);
        if (ownSlot == NO_SLOT) {
            return (extraData, false);
        }
        if (uint8(TargetLib.hookMoveWordAt(hookContext, ownSlot)) & MOVE_INDEX_MASK != NO_OP_MOVE_INDEX) {
            return (extraData, false);
        }

        uint256 victim = _liveOpposingSlot(engine, battleKey, hookContext, ownSlot);
        if (victim != NO_SLOT) {
            engine.dispatchStandardAttack(
                targetIndex,
                monIndex,
                uint256(1) << victim,
                BASE_POWER,
                DEFAULT_ACCURACY,
                DEFAULT_VOL,
                Type.Metal,
                MoveClass.Special,
                DEFAULT_CRIT_RATE,
                0,
                IEffect(address(0)),
                rng
            );
        }
        // Tag the rest with this turn so a stale tag from a skipped RoundEnd never fires later.
        return (bytes32(engine.getTurnIdForBattleState(battleKey) + 1), false);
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
        if (extraData == bytes32(0)) {
            return (extraData, false);
        }
        if (uint256(extraData) == engine.getTurnIdForBattleState(battleKey) + 1) {
            int32 current = engine.getMonCurrentValue(battleKey, targetIndex, monIndex, MonStateIndexName.Stamina);
            if (current >= STAMINA_LOSS) {
                engine.updateMonState(targetIndex, monIndex, MonStateIndexName.Stamina, -STAMINA_LOSS);
            }
        }
        return (bytes32(0), false);
    }

    /// @dev The slot across, else the other live opposing slot; NO_SLOT when neither is live.
    function _liveOpposingSlot(IEngine engine, bytes32 battleKey, uint256 activesPacked, uint256 ownSlot)
        internal
        view
        returns (uint256)
    {
        uint256 mirror = ownSlot ^ 2;
        if (_isLive(engine, battleKey, activesPacked, mirror)) {
            return mirror;
        }
        uint256 partner = mirror ^ 1;
        if (_isLive(engine, battleKey, activesPacked, partner)) {
            return partner;
        }
        return NO_SLOT;
    }

    function _isLive(IEngine engine, bytes32 battleKey, uint256 activesPacked, uint256 slot)
        internal
        view
        returns (bool)
    {
        uint256 mon = TargetLib.activeAt(activesPacked, slot);
        if (mon == EMPTY_ACTIVE_LANE) {
            return false;
        }
        return (engine.getKOBitmap(battleKey, TargetLib.sideOf(slot)) >> mon) & 1 == 0;
    }
}
