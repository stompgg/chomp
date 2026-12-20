// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

// @inline-ability: singleton-local

import "../../Constants.sol";
import "../../Enums.sol";

import {IEngine} from "../../IEngine.sol";
import {IAbility} from "../../abilities/IAbility.sol";
import {BasicEffect} from "../../effects/BasicEffect.sol";
import {IEffect} from "../../effects/IEffect.sol";
import {TargetLib} from "../../lib/TargetLib.sol";

/// @notice At the end of every turn Sloddite is active, it loses stamina and chips an opposing mon.
/// @dev Never takes stamina below 0. The Engine's inline regen runs after it; a global round-end effect that
///      grants stamina (StaminaRegen, FluxField) runs before it.
contract UnceasingAura is IAbility, BasicEffect {
    uint32 public constant BASE_POWER = 20;
    int32 public constant STAMINA_LOSS = 1;

    function activateOnSwitch(IEngine engine, bytes32 battleKey, uint256 playerIndex, uint256 monIndex) external {
        (bool exists,,) = engine.getEffectData(battleKey, playerIndex, monIndex, address(this));
        if (!exists) {
            engine.addEffect(playerIndex, monIndex, IEffect(address(this)), bytes32(0));
        }
    }

    // Steps: RoundEnd, ALWAYS_APPLIES
    function getStepsBitmap() external pure override returns (uint32) {
        return 0x8004;
    }

    function onRoundEnd(
        IEngine engine,
        bytes32 battleKey,
        uint256 rng,
        bytes32 extraData,
        uint256 targetIndex,
        uint256 monIndex,
        uint256 activesPacked
    ) external override returns (bytes32, bool) {
        uint256 ownSlot = TargetLib.slotOfMon(activesPacked, targetIndex, monIndex);
        if (ownSlot == NO_SLOT) {
            return (extraData, false);
        }
        if (engine.getMonCurrentValue(battleKey, targetIndex, monIndex, MonStateIndexName.Stamina) >= STAMINA_LOSS) {
            engine.updateMonState(targetIndex, monIndex, MonStateIndexName.Stamina, -STAMINA_LOSS);
        }
        uint256 victim = _liveOpposingSlot(engine, battleKey, activesPacked, ownSlot);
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
        return (extraData, false);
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
