// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import {DEFAULT_PRIORITY, NO_SLOT} from "../../Constants.sol";
import {MoveClass, Type} from "../../Enums.sol";
import {IEngine} from "../../IEngine.sol";
import {BasicEffect} from "../../effects/BasicEffect.sol";
import {IEffect} from "../../effects/IEffect.sol";
import {TargetLib} from "../../lib/TargetLib.sol";
import {CandidateMove} from "../CandidateMove.sol";

/// Lightning Other, 1 stamina. Charges the target: the next time it switches out (alive), it takes
/// 1/6 of its max HP.
contract StaticCling is CandidateMove, BasicEffect {
    int32 public constant DAMAGE_DENOM = 6;

    constructor() CandidateMove(Type.Lightning, MoveClass.Other, DEFAULT_PRIORITY, 1, 0) {}

    function move(
        IEngine engine,
        bytes32 battleKey,
        uint256,
        uint256,
        uint256 targetBits,
        uint256 activesPacked,
        uint16,
        uint256
    ) external {
        uint256 slot = TargetLib.lowestSlot(targetBits);
        if (slot == NO_SLOT) return;
        uint256 side = TargetLib.sideOf(slot);
        uint256 mon = TargetLib.activeAt(activesPacked, slot);
        (bool exists,,) = engine.getEffectData(battleKey, side, mon, address(this));
        if (exists) return;
        engine.addEffect(side, mon, IEffect(address(this)), bytes32(0));
    }

    // ALWAYS_APPLIES | OnMonSwitchOut
    function getStepsBitmap() external pure override returns (uint32) {
        return 0x00008020;
    }

    function onMonSwitchOut(
        IEngine engine,
        bytes32 battleKey,
        uint256,
        bytes32 extraData,
        uint256 targetIndex,
        uint256 monIndex,
        uint256
    ) external override returns (bytes32, bool) {
        (uint32 maxHp, int32 delta) = engine.getMonHpState(battleKey, targetIndex, monIndex);
        if (int32(maxHp) + delta > 0) {
            engine.dealDamage(targetIndex, monIndex, int32(maxHp) / DAMAGE_DENOM);
        }
        return (extraData, true);
    }
}
