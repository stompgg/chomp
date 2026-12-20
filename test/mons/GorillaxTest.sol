// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {DEFAULT_PRIORITY} from "../../src/Constants.sol";
import {Mon} from "../../src/Structs.sol";
import {Angery} from "../../src/mons/gorillax/Angery.sol";
import {RockPull} from "../../src/mons/gorillax/RockPull.sol";

import {MonTestHelper} from "../abstract/MonTestHelper.sol";

contract GorillaxTest is MonTestHelper {
    function setUp() public {
        _setUpSingles();
    }

    function test_angeryHealsASixthEveryThirdHit() public {
        Mon memory gorillax = _mon(600, 10, _moves(_attack(90)));
        gorillax.ability = _word(address(new Angery()));
        _begin(_team(gorillax), _team(gorillax));
        _turn(0, REST);
        _turn(0, REST);
        assertEq(_hp(1, 0), -180);
        _turn(0, REST);
        assertEq(_hp(1, 0), -170, "270 taken, 100 healed");
        _turn(0, REST);
        assertEq(_hp(1, 0), -260, "the stacks are spent");
    }

    function test_rockPullHitsASwitcherOrElseItself() public {
        RockPull rockPull = new RockPull(typeCalc);
        Mon memory gorillax = _mon(1000, 10, _moves(address(rockPull)));
        gorillax.stats.attack = 20; // doubles both hits
        Mon memory foe = _mon(1000, 10, _moves(_attack(5)));
        _begin(_team(gorillax), _team(foe, foe));

        _turn(0, 0, SWAP, 1);
        assertApproxEqRel(_hp(1, 0), -160, 0.1e18, "before it leaves");
        assertEq(_hp(1, 1), 0);
        assertEq(_hp(0, 0), 0);

        _turn(0, REST);
        assertApproxEqRel(_hp(0, 0), -60, 0.1e18);
        assertEq(_hp(1, 1), 0);
        assertEq(rockPull.priority(engine, battleKey, 0), DEFAULT_PRIORITY);
    }
}
