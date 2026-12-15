// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import {DEFAULT_PRIORITY} from "../../Constants.sol";
import {MonStateIndexName, MoveClass, StatBoostFlag, StatBoostType, Type} from "../../Enums.sol";
import {IEngine} from "../../IEngine.sol";
import {StatBoostToApply} from "../../Structs.sol";
import {Baselight} from "../../mons/iblivion/Baselight.sol";
import {CandidateMove} from "../CandidateMove.sol";

/// Yang Physical, 70 BP, 2 stamina. On hit: +10/17/25% ATTACK and SPEED (Temp) by Baselight level,
/// refreshed (not stacked) on each hit. Loop stays the big all-stats setup.
contract RadiantRushHalf is CandidateMove {
    uint32 public constant BASE_POWER = 70;
    Baselight immutable BASELIGHT;

    constructor(Baselight _BASELIGHT) CandidateMove(Type.Yang, MoveClass.Physical, DEFAULT_PRIORITY, 2, BASE_POWER) {
        BASELIGHT = _BASELIGHT;
    }

    function _pct(uint256 level) internal pure returns (uint8) {
        if (level >= 3) return 25;
        if (level == 2) return 17;
        if (level == 1) return 10;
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
        uint8 pct = _pct(BASELIGHT.getBaselightLevel(engine, battleKey, p, m));
        if (pct == 0) return;
        engine.removeStatBoost(p, m, StatBoostFlag.Temp);
        StatBoostToApply[] memory b = new StatBoostToApply[](2);
        b[0] = StatBoostToApply({stat: MonStateIndexName.Attack, boostPercent: pct, boostType: StatBoostType.Multiply});
        b[1] = StatBoostToApply({stat: MonStateIndexName.Speed, boostPercent: pct, boostType: StatBoostType.Multiply});
        engine.addStatBoost(p, m, b, StatBoostFlag.Temp);
    }
}
