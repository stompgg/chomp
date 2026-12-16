// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import {DEFAULT_PRIORITY} from "../../Constants.sol";
import {MonStateIndexName, MoveClass, StatBoostFlag, StatBoostType, Type} from "../../Enums.sol";
import {IEngine} from "../../IEngine.sol";
import {StatBoostToApply} from "../../Structs.sol";
import {Baselight} from "../../mons/iblivion/Baselight.sol";
import {CandidateMove} from "../CandidateMove.sol";
import {Loop} from "../../mons/iblivion/Loop.sol";

/// Yang Physical, 50 BP, 2 stamina. On hit: Loop's boost for the current Baselight level
/// (+30/45/60% all stats, Temp, refreshed), but only if Loop has NOT been used this switch-in.
contract RadiantRushLite is CandidateMove {
    uint32 public constant BASE_POWER = 50;
    Baselight immutable BASELIGHT;
    Loop immutable LOOP;

    constructor(Baselight _BASELIGHT, Loop _LOOP)
        CandidateMove(Type.Yang, MoveClass.Physical, DEFAULT_PRIORITY, 2, BASE_POWER)
    {
        BASELIGHT = _BASELIGHT;
        LOOP = _LOOP;
    }

    function _pct(uint256 level) internal pure returns (uint8) {
        if (level >= 3) return 60;
        if (level == 2) return 45;
        if (level == 1) return 30;
        return 0;
    }

    function move(
        IEngine engine,
        bytes32 battleKey,
        uint256 p,
        uint256 m,
        uint256 targetBits,
        uint256,
        uint16,
        uint256 rng
    ) external {
        if (_attack(engine, p, m, targetBits, BASE_POWER, rng) <= 0) return;
        (, , bytes32 loopUsed) = engine.getEffectData(battleKey, p, m, address(LOOP));
        if (loopUsed != bytes32(0)) return;
        uint8 pct = _pct(BASELIGHT.getBaselightLevel(engine, battleKey, p, m));
        if (pct == 0) return;
        engine.removeStatBoost(p, m, StatBoostFlag.Temp);
        StatBoostToApply[] memory b = new StatBoostToApply[](5);
        b[0] = StatBoostToApply({stat: MonStateIndexName.Attack, boostPercent: pct, boostType: StatBoostType.Multiply});
        b[1] = StatBoostToApply({stat: MonStateIndexName.Defense, boostPercent: pct, boostType: StatBoostType.Multiply});
        b[2] = StatBoostToApply({stat: MonStateIndexName.SpecialAttack, boostPercent: pct, boostType: StatBoostType.Multiply});
        b[3] = StatBoostToApply({stat: MonStateIndexName.SpecialDefense, boostPercent: pct, boostType: StatBoostType.Multiply});
        b[4] = StatBoostToApply({stat: MonStateIndexName.Speed, boostPercent: pct, boostType: StatBoostType.Multiply});
        engine.addStatBoost(p, m, b, StatBoostFlag.Temp);
    }
}
