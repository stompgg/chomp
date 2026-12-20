// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import "../../Enums.sol";
import "../../Structs.sol";

import {ALWAYS_APPLIES_BIT} from "../../Constants.sol";
import {IEngine} from "../../IEngine.sol";
import {BasicEffect} from "../BasicEffect.sol";
import {IEffect} from "../IEffect.sol";

/// @notice Global effect that changes every mon sent in on the configured sides, leads and replacements
///         included; mons already on the field when it is added are untouched. extraData is the config.
/// @dev extraData, low bits first; a zero field does nothing:
///        bits   0-7    sides: bit 0 = side 0 arrivals, bit 1 = side 1 arrivals
///        bits   8-12   stat lane k divides instead of multiplying
///        bit    13     once: act only on each mon's first arrival while this instance lives
///        bit    15     stat boost is Perm (else Temp, dropped on switch-out); without once it stacks per arrival
///        bits  16-55   stat lane k percent, 8 bits each; lane k = MonStateIndexName(2 + k),
///                      i.e. Speed, Attack, Defense, SpecialAttack, SpecialDefense
///        bits  56-63   int8 HP change in percent of max HP: heals up to full, or deals damage
///        bits  64-71   int8 stamina change: restores up to max, or drains down to 0
///        bits  72-87   seen mask written by the effect, bit side * 8 + monIndex; leave 0
///        bits  96-255  effect added to the arriving mon with extraData 0 (status gate applies)
///      Applied in that order: effect, stat boost, stamina, HP.
contract SwitchInEffect is BasicEffect {
    uint256 private constant DIVIDE_SHIFT = 8;
    uint256 private constant ONCE_BIT = 1 << 13;
    uint256 private constant PERM_BIT = 1 << 15;
    uint256 private constant PERCENT_SHIFT = 16;
    uint256 private constant PERCENTS_MASK = (uint256(1) << 40) - 1;
    uint256 private constant HP_SHIFT = 56;
    uint256 private constant STAMINA_SHIFT = 64;
    uint256 private constant SEEN_SHIFT = 72;
    uint256 private constant EFFECT_SHIFT = 96;
    uint256 private constant STAT_LANES = 5;
    int256 private constant PERCENT_DENOM = 100;

    // Steps: OnMonSwitchIn
    function getStepsBitmap() external pure override returns (uint32) {
        return 0x0010 | uint32(ALWAYS_APPLIES_BIT);
    }

    function onMonSwitchIn(
        IEngine engine,
        bytes32 battleKey,
        uint256,
        bytes32 extraData,
        uint256 targetIndex,
        uint256 monIndex,
        uint256
    ) external override returns (bytes32, bool) {
        uint256 config = uint256(extraData);
        if ((config >> targetIndex) & 1 == 0) {
            return (extraData, false);
        }
        if (config & ONCE_BIT != 0) {
            // Marked before acting, so an arrival whose actions are no-ops (a status-gated Zap) still uses it up.
            uint256 seenBit = uint256(1) << (SEEN_SHIFT + targetIndex * 8 + monIndex);
            if (config & seenBit != 0) {
                return (extraData, false);
            }
            config |= seenBit;
        }
        address effect = address(uint160(config >> EFFECT_SHIFT));
        if (effect != address(0)) {
            engine.addEffect(targetIndex, monIndex, IEffect(effect), bytes32(0));
        }
        if ((config >> PERCENT_SHIFT) & PERCENTS_MASK != 0) {
            _boost(engine, targetIndex, monIndex, config);
        }
        int256 stamina = int8(uint8(config >> STAMINA_SHIFT));
        if (stamina != 0) {
            _changeStamina(engine, battleKey, targetIndex, monIndex, stamina);
        }
        int256 hpPercent = int8(uint8(config >> HP_SHIFT));
        if (hpPercent != 0) {
            _changeHp(engine, battleKey, targetIndex, monIndex, hpPercent);
        }
        return (bytes32(config), false);
    }

    function _boost(IEngine engine, uint256 side, uint256 monIndex, uint256 config) private {
        uint256 count;
        for (uint256 k; k < STAT_LANES; ++k) {
            if (uint8(config >> (PERCENT_SHIFT + k * 8)) != 0) {
                ++count;
            }
        }
        StatBoostToApply[] memory boosts = new StatBoostToApply[](count);
        uint256 next;
        for (uint256 k; k < STAT_LANES; ++k) {
            uint8 percent = uint8(config >> (PERCENT_SHIFT + k * 8));
            if (percent != 0) {
                boosts[next] = StatBoostToApply({
                    stat: MonStateIndexName(2 + k),
                    boostPercent: percent,
                    boostType: (config >> (DIVIDE_SHIFT + k)) & 1 != 0 ? StatBoostType.Divide : StatBoostType.Multiply
                });
                ++next;
            }
        }
        engine.addStatBoost(side, monIndex, boosts, config & PERM_BIT != 0 ? StatBoostFlag.Perm : StatBoostFlag.Temp);
    }

    function _changeStamina(IEngine engine, bytes32 battleKey, uint256 side, uint256 monIndex, int256 amount) private {
        if (amount > 0) {
            int256 missing = -int256(engine.getMonStateForBattle(battleKey, side, monIndex, MonStateIndexName.Stamina));
            if (amount > missing) {
                amount = missing > 0 ? missing : int256(0);
            }
        } else {
            int256 current = engine.getMonCurrentValue(battleKey, side, monIndex, MonStateIndexName.Stamina);
            if (-amount > current) {
                amount = current > 0 ? -current : int256(0);
            }
        }
        if (amount != 0) {
            engine.updateMonState(side, monIndex, MonStateIndexName.Stamina, int32(amount));
        }
    }

    function _changeHp(IEngine engine, bytes32 battleKey, uint256 side, uint256 monIndex, int256 percent) private {
        (uint32 maxHp, int32 hpDelta) = engine.getMonHpState(battleKey, side, monIndex);
        int256 amount = int256(uint256(maxHp)) * percent / PERCENT_DENOM;
        if (amount < 0) {
            engine.dealDamage(side, monIndex, int32(-amount));
            return;
        }
        if (amount > -int256(hpDelta)) {
            amount = -int256(hpDelta);
        }
        if (amount > 0) {
            engine.updateMonState(side, monIndex, MonStateIndexName.Hp, int32(amount));
        }
    }
}
