// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {MonStateIndexName} from "../../src/Enums.sol";
import {Mon} from "../../src/Structs.sol";
import {FrostbiteStatus} from "../../src/effects/status/FrostbiteStatus.sol";
import {DeepFreeze} from "../../src/mons/pengym/DeepFreeze.sol";
import {PistolSquat} from "../../src/mons/pengym/PistolSquat.sol";
import {PostWorkout} from "../../src/mons/pengym/PostWorkout.sol";

import {MonTestHelper} from "../abstract/MonTestHelper.sol";

contract PengymTest is MonTestHelper {
    FrostbiteStatus frostbite;

    function setUp() public {
        _setUpSingles();
        frostbite = new FrostbiteStatus();
    }

    function test_postWorkoutCuresStatusAndGainsStaminaOnSwitchOut() public {
        PostWorkout postWorkout = new PostWorkout();
        Mon memory mon = _mon(1000, 10, _moves(_inflict(frostbite)));
        Mon memory pengym = _mon(1000, 10, _moves(_attack(5)));
        pengym.ability = _word(address(postWorkout));
        _begin(_team(pengym, mon), _team(mon));
        _turn(REST, 0);
        assertTrue(_has(0, 0, address(frostbite)));
        assertLt(_state(0, 0, MonStateIndexName.SpecialAttack), 0);

        _turn(SWAP, 1, REST, 0);
        assertFalse(_has(0, 0, address(frostbite)));
        assertEq(_state(0, 0, MonStateIndexName.SpecialAttack), 0, "its debuff goes with it");
        assertEq(_stamina(0, 0), 1);

        _turn(SWAP, 0, REST, 0);
        _turn(SWAP, 1, REST, 0);
        assertEq(_stamina(0, 0), 1, "nothing without a status");
    }

    function test_deepFreezeDoublesAndClearsFrostbite() public {
        address deepFreeze = address(new DeepFreeze(typeCalc, frostbite));
        Mon[] memory team = _team(_mon(1000, 10, _moves(deepFreeze, _inflict(frostbite))));
        _begin(team, team);
        _turn(0, REST);
        int32 plain = _hp(1, 0);
        assertLt(plain, 0);
        _turn(1, REST);
        int32 before = _hp(1, 0);
        _turn(0, REST);
        assertApproxEqAbs(_hp(1, 0) - before, plain * 2, 1);
        assertFalse(_has(1, 0, address(frostbite)));
    }

    function test_pistolSquatForcesOutASurvivor() public {
        Mon memory mon = _mon(1000, 10, _moves(address(new PistolSquat(typeCalc))));
        Mon memory frail = _mon(50, 10, _moves(_attack(5)));
        mockOracle.setRNG(5);
        _begin(_team(mon), _team(mon, frail));
        _turn(0, REST);
        assertEq(_active(1), 1, "forced out");
        _turn(0, REST);
        assertTrue(_ko(1, 1));
        assertEq(_active(1), 1, "a KO'd mon stays until replaced");
        _replace(1, 0);
        int32 before = _hp(1, 0);
        _turn(0, REST);
        assertLt(_hp(1, 0), before);
        assertEq(_active(1), 0, "nobody left to bring in");
    }
}
