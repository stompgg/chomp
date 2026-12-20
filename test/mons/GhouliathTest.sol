// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {MOVE_CONTEXT_STATUS_LANES, MOVE_META_DYNAMIC} from "../../src/Constants.sol";
import {MonStateIndexName, Type} from "../../src/Enums.sol";
import {Mon} from "../../src/Structs.sol";
import {FrostbiteStatus} from "../../src/effects/status/FrostbiteStatus.sol";
import {PanicStatus} from "../../src/effects/status/PanicStatus.sol";
import {EternalGrudge} from "../../src/mons/ghouliath/EternalGrudge.sol";
import {GraveAffliction} from "../../src/mons/ghouliath/GraveAffliction.sol";
import {RiseFromTheGrave} from "../../src/mons/ghouliath/RiseFromTheGrave.sol";
import {WitherAway} from "../../src/mons/ghouliath/WitherAway.sol";
import {MoveSlotLib} from "../../src/moves/MoveSlotLib.sol";

import {MonTestHelper} from "../abstract/MonTestHelper.sol";

contract GhouliathTest is MonTestHelper {
    function setUp() public {
        _setUpSingles();
    }

    // ---- Rise From The Grave ----

    /// @dev Its one move deals 600.
    function _ghouliath(uint32 hp) internal returns (Mon memory mon) {
        mon = _mon(hp, 10, _moves(_attack(600)));
        mon.ability = _word(address(new RiseFromTheGrave()));
    }

    function test_riseFromTheGraveRevivesOnceAfterThreeTurns() public {
        Mon memory mon = _mon(1000, 10, _moves(_attack(600)));
        _begin(_team(_ghouliath(1000), mon), _team(mon));
        _turn(REST, 0);
        assertEq(_hp(0, 0), -600, "only a KO sets it off");
        _turn(REST, 0);
        _replace(0, 1);
        _turn(REST, REST);
        assertTrue(_ko(0, 0));
        _turn(REST, REST);
        assertFalse(_ko(0, 0));
        assertEq(_hp(0, 0), -999, "back with 1 HP");

        _turn(SWAP, 0, 0, 0);
        _replace(0, 1);
        for (uint256 i; i < 4; ++i) {
            _turn(REST, REST);
        }
        assertTrue(_ko(0, 0), "once per game");
    }

    function test_riseFromTheGraveTracksEachSidesMon() public {
        Mon memory mon = _ghouliath(600);
        _begin(_team(mon, mon), _team(mon, mon));
        _turn(REST, 0);
        _replace(0, 1);
        _turn(0, REST);
        _replace(1, 1);
        _turn(REST, REST);
        assertFalse(_ko(0, 0));
        assertTrue(_ko(1, 0), "KO'd a turn later");
        _turn(REST, REST);
        assertFalse(_ko(1, 0));
    }

    // ---- Wither Away ----

    function test_witherAwayPanicsBothMons() public {
        PanicStatus panic = new PanicStatus();
        Mon memory mon = _mon(1000, 10, _moves(address(new WitherAway(typeCalc, panic))));
        mon.stats.type1 = Type.Liquid; // Yin would be immune
        _begin(_team(mon), _team(mon));
        _turn(0, REST);
        assertLt(_hp(1, 0), 0);
        assertTrue(_has(0, 0, address(panic)));
        assertTrue(_has(1, 0, address(panic)));
    }

    // ---- Eternal Grudge ----

    function test_eternalGrudgeHalvesBothAttacksAndKOsItsUser() public {
        Mon memory mon = _mon(1000, 100, _moves(address(new EternalGrudge()), _attack(300)));
        _begin(_team(mon), _team(mon, mon));
        _turn(REST, 1);
        _turn(0, 0, SWAP, 1);
        assertEq(_state(1, 1, MonStateIndexName.Attack), -50);
        assertEq(_state(1, 1, MonStateIndexName.SpecialAttack), -50);
        assertTrue(_ko(0, 0));
        assertEq(_hp(0, 0), -1000, "exactly its remaining HP");
    }

    // ---- Grave Affliction ----

    function test_graveAfflictionHalvesCurrentHpIfTheTargetHasAStatus() public {
        Mon memory mon =
            _mon(1600, 10, _moves(address(new GraveAffliction()), _inflict(new FrostbiteStatus()), _attack(600)));
        // The deploy scripts set this bit from the contract's `move-context` tag.
        mon.moves[0] =
            MoveSlotLib.packDeployed(address(uint160(mon.moves[0])), 0, MOVE_META_DYNAMIC) | MOVE_CONTEXT_STATUS_LANES;
        _begin(_team(mon), _team(mon));
        _turn(0, REST);
        assertEq(_hp(0, 0), 0);
        assertEq(_hp(1, 0), 0);

        _turn(1, 2);
        assertEq(_hp(0, 0), -600);
        assertEq(_hp(1, 0), -100, "frostbite");
        _turn(0, REST);
        assertEq(_hp(0, 0), -1100, "half of 1000");
        assertEq(_hp(1, 0), -950, "half of 1500, then frostbite");
    }
}
