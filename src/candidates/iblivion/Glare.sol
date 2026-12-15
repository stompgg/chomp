// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import {DEFAULT_PRIORITY, NO_SLOT} from "../../Constants.sol";
import {MoveClass, Type} from "../../Enums.sol";
import {IEngine} from "../../IEngine.sol";
import {IEffect} from "../../effects/IEffect.sol";
import {PanicStatus} from "../../effects/status/PanicStatus.sol";
import {TargetLib} from "../../lib/TargetLib.sol";
import {Baselight} from "../../mons/iblivion/Baselight.sol";
import {CandidateMove} from "../CandidateMove.sol";

/// Yang Special, 55 BP, 2 stamina. If Iblivion holds max (3) Baselight, also inflicts Panic.
/// Does not consume Baselight.
contract Glare is CandidateMove {
    uint32 public constant BASE_POWER = 55;
    uint256 public constant MAX_LEVEL = 3;

    Baselight immutable BASELIGHT;
    PanicStatus immutable PANIC;

    constructor(Baselight _BASELIGHT, PanicStatus _PANIC)
        CandidateMove(Type.Yang, MoveClass.Special, DEFAULT_PRIORITY, 2, BASE_POWER)
    {
        BASELIGHT = _BASELIGHT;
        PANIC = _PANIC;
    }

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
        bool maxed = BASELIGHT.getBaselightLevel(engine, battleKey, attackerPlayerIndex, attackerMonIndex)
            >= MAX_LEVEL;
        int32 dmg = _attack(engine, attackerPlayerIndex, attackerMonIndex, targetBits, BASE_POWER, rng);
        if (maxed && dmg > 0) {
            engine.addEffect(
                TargetLib.sideOf(slot), TargetLib.activeAt(activesPacked, slot), IEffect(address(PANIC)), bytes32(0)
            );
        }
    }
}
