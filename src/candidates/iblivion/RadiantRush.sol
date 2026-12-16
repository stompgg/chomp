// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import {DEFAULT_PRIORITY} from "../../Constants.sol";
import {MonStateIndexName, MoveClass, StatBoostFlag, StatBoostType, Type} from "../../Enums.sol";
import {IEngine} from "../../IEngine.sol";
import {StatBoostToApply} from "../../Structs.sol";
import {Baselight} from "../../mons/iblivion/Baselight.sol";
import {CandidateMove} from "../CandidateMove.sol";

/// Yang Physical, 70 BP, 2 stamina. On hit, Iblivion gets Loop's boost for its current Baselight
/// level (+30/45/60% to all five stats, Temp). Its own boost is replaced on each hit, not stacked.
contract RadiantRush is CandidateMove {
    uint32 public constant BASE_POWER = 70;

    Baselight immutable BASELIGHT;

    constructor(Baselight _BASELIGHT) CandidateMove(Type.Yang, MoveClass.Physical, DEFAULT_PRIORITY, 2, BASE_POWER) {
        BASELIGHT = _BASELIGHT;
    }

    function _boostPercent(uint256 level) internal pure returns (uint8) {
        if (level >= 3) return 60;
        if (level == 2) return 45;
        if (level == 1) return 30;
        return 0;
    }

    function move(
        IEngine engine,
        bytes32 battleKey,
        uint256 attackerPlayerIndex,
        uint256 attackerMonIndex,
        uint256 targetBits,
        uint256,
        uint16,
        uint256 rng
    ) external {
        if (_attack(engine, attackerPlayerIndex, attackerMonIndex, targetBits, BASE_POWER, rng) <= 0) return;
        uint8 pct = _boostPercent(BASELIGHT.getBaselightLevel(engine, battleKey, attackerPlayerIndex, attackerMonIndex));
        if (pct == 0) return;
        engine.removeStatBoost(attackerPlayerIndex, attackerMonIndex, StatBoostFlag.Temp);
        StatBoostToApply[] memory b = new StatBoostToApply[](5);
        b[0] = StatBoostToApply({stat: MonStateIndexName.Attack, boostPercent: pct, boostType: StatBoostType.Multiply});
        b[1] = StatBoostToApply({stat: MonStateIndexName.Defense, boostPercent: pct, boostType: StatBoostType.Multiply});
        b[2] = StatBoostToApply({stat: MonStateIndexName.SpecialAttack, boostPercent: pct, boostType: StatBoostType.Multiply});
        b[3] = StatBoostToApply({stat: MonStateIndexName.SpecialDefense, boostPercent: pct, boostType: StatBoostType.Multiply});
        b[4] = StatBoostToApply({stat: MonStateIndexName.Speed, boostPercent: pct, boostType: StatBoostType.Multiply});
        engine.addStatBoost(attackerPlayerIndex, attackerMonIndex, b, StatBoostFlag.Temp);
    }
}
