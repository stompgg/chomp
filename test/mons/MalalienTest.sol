// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {MonStateIndexName} from "../../src/Enums.sol";
import {Mon} from "../../src/Structs.sol";
import {ActusReus} from "../../src/mons/malalien/ActusReus.sol";
import {FoulLanguage} from "../../src/mons/malalien/FoulLanguage.sol";
import {TripleThink} from "../../src/mons/malalien/TripleThink.sol";

import {MonTestHelper} from "../abstract/MonTestHelper.sol";

contract MalalienTest is MonTestHelper {
    function setUp() public {
        _setUpSingles();
    }

    function test_foulLanguageRecoilsHalfItsDamage() public {
        Mon[] memory team = _team(_mon(1000, 10, _moves(address(new FoulLanguage(typeCalc)))));
        _begin(team, team);
        _turn(0, REST);
        assertLt(_hp(1, 0), 0);
        assertEq(_hp(0, 0), _hp(1, 0) / 2);
    }

    function test_actusReusHalvesTheKillersSpeedOnceIndicted() public {
        Mon memory mon = _mon(100, 10, _moves(_attack(100)));
        Mon memory malalien = _mon(150, 10, _moves(_attack(100)));
        malalien.ability = _word(address(new ActusReus()));
        Mon[] memory alice = new Mon[](3);
        (alice[0], alice[1], alice[2]) = (malalien, malalien, mon);
        _begin(alice, _team(mon, mon));

        _turn(REST, 0);
        _turn(REST, 0);
        assertTrue(_ko(0, 0));
        assertEq(_state(1, 0, MonStateIndexName.Speed), 0, "it never KO'd anything");

        _replace(0, 1);
        _turn(0, REST);
        assertTrue(_ko(1, 0));
        _replace(1, 1);
        _turn(REST, 0);
        assertEq(_state(1, 1, MonStateIndexName.Speed), 0, "not until it falls");
        _turn(REST, 0);
        assertEq(_state(1, 1, MonStateIndexName.Speed), -5);
    }

    function test_tripleThinkRaisesSpecialAttack() public {
        Mon[] memory team = _team(_mon(1000, 100, _moves(address(new TripleThink()))));
        _begin(team, team);
        _turn(0, REST);
        assertEq(_state(0, 0, MonStateIndexName.SpecialAttack), 75);
    }
}
