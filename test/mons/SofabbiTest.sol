// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {Type} from "../../src/Enums.sol";
import {Mon} from "../../src/Structs.sol";
import {AllIn} from "../../src/mons/sofabbi/AllIn.sol";
import {CarrotHarvest} from "../../src/mons/sofabbi/CarrotHarvest.sol";
import {Gachachacha} from "../../src/mons/sofabbi/Gachachacha.sol";
import {GuestFeature} from "../../src/mons/sofabbi/GuestFeature.sol";
import {SnackBreak} from "../../src/mons/sofabbi/SnackBreak.sol";
import {TypeCalculator} from "../../src/types/TypeCalculator.sol";

import {MonTestHelper} from "../abstract/MonTestHelper.sol";

contract SofabbiTest is MonTestHelper {
    function setUp() public {
        _setUpSingles();
    }

    function test_carrotHarvestRegainsStaminaOnHalfTheRolls() public {
        Mon memory sofabbi = _mon(1000, 10, _moves(_attack(0)));
        sofabbi.ability = _word(address(new CarrotHarvest()));
        Mon[] memory team = _team(sofabbi, sofabbi);
        mockOracle.setRNG(2); // neither lead regains
        _begin(team, team);
        _turn(SWAP, 1, REST, 0);
        _turn(SWAP, 0, REST, 0);
        int32 before = _stamina(0, 0);
        assertEq(_stamina(1, 0), 0);
        mockOracle.setRNG(4); // both do
        _turn(REST, REST);
        assertEq(_stamina(0, 0) - before, 1, "one roll a turn, even after re-entering");
        assertEq(_stamina(1, 0), 1);
    }

    function test_guestFeatureUsesTheChosenMatesType() public {
        uint256[] memory moves = _moves(address(new GuestFeature(new TypeCalculator())));
        Mon[] memory team = new Mon[](4);
        Type[4] memory types = [Type.Air, Type.Ice, Type.Earth, Type.Nature];
        for (uint256 i; i < 4; ++i) {
            team[i] = _mon(1000, 10, moves);
            team[i].stats.type1 = types[i];
        }
        _begin(team, team);
        _turn(0, 1, REST, 0);
        int32 ice = _hp(1, 0);
        assertApproxEqRel(ice, -150, 0.1e18, "2x into Air");
        _turn(0, 2, REST, 0);
        assertEq(_hp(1, 0), ice, "Earth can't hit Air");
        _turn(0, 3, REST, 0);
        assertApproxEqAbs(_hp(1, 0) - ice, ice / 4, 1, "0.5x into Air");
    }

    function test_snackBreakHealsHalfAsMuchEachTimeDownToASixteenth() public {
        Mon[] memory team = _team(_mon(1600, 10, _moves(address(new SnackBreak()), _attack(1590))));
        _begin(team, team);
        _turn(REST, 1);
        int32[5] memory hpAfter = [int32(-790), -390, -190, -90, 0];
        for (uint256 i; i < hpAfter.length; ++i) {
            _turn(0, REST);
            assertEq(_hp(0, 0), hpAfter[i]);
        }
        _turn(REST, 1);
        _turn(0, REST);
        assertEq(_hp(0, 0), -1490, "never less than 1600 / 16");
    }

    /// @dev Each seed lands in one band of the move's table once mixed with the attacker's side.
    function test_gachachachaRollsPowerOrAKO() public {
        Mon memory sofabbi = _mon(1000, 10, _moves(address(new Gachachacha(typeCalc))));
        Mon memory target = _mon(4000, 10, _moves(_attack(0)));
        _begin(_team(sofabbi), _team(target));
        mockOracle.setRNG(11); // 10: the power itself
        _turn(0, REST);
        int32 low = _hp(1, 0);
        assertApproxEqAbs(low, -10, 1);
        mockOracle.setRNG(765); // 201: its own max HP, to itself
        _turn(0, REST);
        assertApproxEqRel(_hp(0, 0), -1000, 0.1e18);
        assertEq(_hp(1, 0), low);
        mockOracle.setRNG(248); // 206: the target's max HP
        _turn(0, REST);
        assertApproxEqRel(_hp(1, 0), -4000, 0.1e18);
    }

    function test_allInSpendsAllStaminaFor30PowerEach() public {
        Mon memory full = _mon(1000, 100, _moves(address(new AllIn())));
        full.stats.stamina = 5;
        Mon memory tired = _mon(1000, 100, full.moves);
        tired.stats.stamina = 1;
        _begin(_team(full), _team(tired));
        _turn(0, 0);
        assertApproxEqRel(_hp(1, 0), -150, 0.1e18);
        assertEq(_stamina(0, 0), -5);
        assertApproxEqRel(_hp(0, 0), -30, 0.1e18);
        assertEq(_stamina(1, 0), -1);
    }
}
