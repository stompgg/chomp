// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import {DEFAULT_PRIORITY, NO_SLOT} from "../../Constants.sol";
import {MoveClass, Type} from "../../Enums.sol";
import {IEngine} from "../../IEngine.sol";
import {BurnStatus} from "../../effects/status/BurnStatus.sol";
import {TargetLib} from "../../lib/TargetLib.sol";
import {CandidateMove} from "../CandidateMove.sol";

/// Fire Special, 2 stamina. 40 BP, +30 per Burn degree on the target (up to 130 at degree 3).
contract Scorch is CandidateMove {
    uint32 public constant BASE_POWER = 40;
    uint32 public constant PER_DEGREE = 30;

    BurnStatus immutable BURN;

    constructor(BurnStatus _BURN) CandidateMove(Type.Fire, MoveClass.Special, DEFAULT_PRIORITY, 2, 0) {
        BURN = _BURN;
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
        (bool burned,, bytes32 data) = engine.getEffectData(
            battleKey, TargetLib.sideOf(slot), TargetLib.activeAt(activesPacked, slot), address(BURN)
        );
        uint32 power = BASE_POWER;
        if (burned) {
            power += uint32(uint256(data) & 0xFF) * PER_DEGREE;
        }
        _attack(engine, attackerPlayerIndex, attackerMonIndex, targetBits, power, rng);
    }
}
