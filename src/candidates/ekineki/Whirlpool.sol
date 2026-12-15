// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import {DEFAULT_PRIORITY, NO_SLOT} from "../../Constants.sol";
import {MoveClass, Type} from "../../Enums.sol";
import {IEngine} from "../../IEngine.sol";
import {BasicEffect} from "../../effects/BasicEffect.sol";
import {IEffect} from "../../effects/IEffect.sol";
import {TargetLib} from "../../lib/TargetLib.sol";
import {CandidateMove} from "../CandidateMove.sol";

/// Liquid Special, 40 BP, 2 stamina. Traps the target in a whirlpool: it takes 1/12 of its max HP
/// at the end of each of the next 3 rounds while it stays in. Ends early on switch-out.
contract Whirlpool is CandidateMove, BasicEffect {
    uint32 public constant BASE_POWER = 40;
    int32 public constant DAMAGE_DENOM = 12;
    uint256 public constant DURATION = 3;

    constructor() CandidateMove(Type.Liquid, MoveClass.Special, DEFAULT_PRIORITY, 2, BASE_POWER) {}

    function move(
        IEngine engine,
        bytes32 battleKey,
        uint256 attackerPlayerIndex,
        uint256 attackerMonIndex,
        uint256 targetBits,
        uint256 activesPacked,
        uint16,
        uint256 rng
    ) external {
        uint256 slot = TargetLib.lowestSlot(targetBits);
        if (slot == NO_SLOT) return;
        int32 dmg = _attack(engine, attackerPlayerIndex, attackerMonIndex, targetBits, BASE_POWER, rng);
        if (dmg <= 0) return;
        uint256 side = TargetLib.sideOf(slot);
        uint256 mon = TargetLib.activeAt(activesPacked, slot);
        (bool exists,,) = engine.getEffectData(battleKey, side, mon, address(this));
        if (!exists) {
            engine.addEffect(side, mon, IEffect(address(this)), bytes32(DURATION));
        }
    }

    // ALWAYS_APPLIES | OnMonSwitchOut, RoundEnd
    function getStepsBitmap() external pure override returns (uint32) {
        return 0x00008024;
    }

    function onRoundEnd(IEngine engine, bytes32 battleKey, uint256, bytes32 extraData, uint256 targetIndex, uint256 monIndex, uint256)
        external
        override
        returns (bytes32, bool)
    {
        engine.dealDamage(targetIndex, monIndex, _maxHp(engine, battleKey, targetIndex, monIndex) / DAMAGE_DENOM);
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
}
