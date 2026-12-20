// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {MonStateIndexName, Type} from "../../src/Enums.sol";
import {Mon} from "../../src/Structs.sol";
import {BurnStatus} from "../../src/effects/status/BurnStatus.sol";
import {Baselight} from "../../src/mons/iblivion/Baselight.sol";
import {Brightback} from "../../src/mons/iblivion/Brightback.sol";
import {Loop} from "../../src/mons/iblivion/Loop.sol";
import {Renormalize} from "../../src/mons/iblivion/Renormalize.sol";
import {UnboundedStrike} from "../../src/mons/iblivion/UnboundedStrike.sol";

import {MonTestHelper} from "../abstract/MonTestHelper.sol";
import {MockEffectRemover} from "../mocks/MockEffectRemover.sol";

contract IblivionTest is MonTestHelper {
    uint8 constant BRIGHTBACK = 0;
    uint8 constant STRIKE = 1;
    uint8 constant LOOP = 2;
    uint8 constant RENORMALIZE = 3;

    Baselight baselight;
    Loop loop;
    uint256[] kit;

    function setUp() public {
        _setUpSingles();
        baselight = new Baselight();
        loop = new Loop(baselight);
        kit = _moves(
            address(new Brightback(typeCalc, baselight)),
            address(new UnboundedStrike(typeCalc, baselight)),
            address(loop),
            address(new Renormalize(baselight, loop))
        );
    }

    function _iblivion(uint32 hp) internal view returns (Mon memory mon) {
        mon = _mon(hp, 100, kit);
        mon.ability = _word(address(baselight));
    }

    /// @dev Two Iblivions against a mon with these moves.
    function _against(uint256[] memory moves) internal {
        Mon memory foe = _mon(1000, 100, moves);
        foe.stats.type1 = Type.Fire; // neutral to the kit
        _begin(_team(_iblivion(1000), _iblivion(1000)), _team(foe, foe));
    }

    function _level(uint256 mon) internal view returns (uint256) {
        return baselight.getBaselightLevel(engine, battleKey, 0, mon);
    }

    function _reenter() internal {
        _turn(SWAP, 1, REST, 0);
        _assertBoost(0);
        _turn(SWAP, 0, REST, 0);
    }

    /// @dev Every base stat is 100, so a delta is a percentage.
    function _assertBoost(int32 percent) internal view {
        assertEq(_state(0, 0, MonStateIndexName.Attack), percent);
        assertEq(_state(0, 0, MonStateIndexName.Defense), percent);
        assertEq(_state(0, 0, MonStateIndexName.SpecialAttack), percent);
        assertEq(_state(0, 0, MonStateIndexName.SpecialDefense), percent);
        assertEq(_state(0, 0, MonStateIndexName.Speed), percent);
    }

    function test_baselightGainsAStackPerHitSurvivedUpToThree() public {
        Mon memory foe = _mon(1000, 100, _moves(_attack(50)));
        _begin(_team(_iblivion(1000), _iblivion(40)), _team(foe, foe));
        uint8[4] memory levels = [1, 2, 3, 3];
        for (uint256 hits; hits < levels.length; ++hits) {
            assertEq(_level(0), levels[hits]);
            _turn(REST, 0);
        }
        _turn(SWAP, 1, 0, 0);
        assertTrue(_ko(0, 1));
        assertEq(_level(1), 1, "nothing from a lethal hit");
        _replace(0, 0);
        assertEq(_level(0), 3, "kept through a switch");
    }

    function test_brightbackSpendsAStackToHealHalfItsDamage() public {
        _against(_moves(_attack(5), _attack(200)));
        _turn(REST, 0);
        _turn(BRIGHTBACK, REST);
        assertEq(_hp(0, 0), 0, "no overheal");
        assertEq(_level(0), 1);

        int32 heal = -_hp(1, 0) / 2;
        assertApproxEqAbs(heal, 35, 4);
        _turn(REST, 1);
        _turn(BRIGHTBACK, REST);
        _turn(BRIGHTBACK, REST);
        assertEq(_level(0), 0);
        assertEq(_hp(0, 0), -200 + 2 * heal);
        _turn(BRIGHTBACK, REST);
        assertEq(_hp(0, 0), -200 + 2 * heal, "no stack, no heal");
    }

    function test_unboundedStrikeSpendsThreeStacksForMorePowerAndLessStamina() public {
        _against(_moves(_attack(5)));
        _turn(REST, 0);
        _turn(STRIKE, REST);
        int32 plain = -_hp(1, 0);
        assertApproxEqAbs(plain, 80, 8);
        assertEq(_stamina(0, 0), -2);
        assertEq(_level(0), 2, "spends nothing below 3");

        _turn(RENORMALIZE, REST);
        _turn(STRIKE, REST);
        assertApproxEqAbs(-_hp(1, 0) - plain, plain * 130 / 80, 2);
        assertEq(_stamina(0, 0), -3);
        assertEq(_level(0), 0);
    }

    function test_loopBoostsByLevelOncePerSwitchIn() public {
        _against(_moves(_attack(5)));
        _turn(LOOP, REST);
        _assertBoost(30);
        _turn(REST, 0);
        _turn(LOOP, REST);
        _assertBoost(30);
        _reenter();
        _turn(LOOP, REST);
        _assertBoost(45);
        _turn(REST, 0);
        _turn(LOOP, REST);
        _assertBoost(45);
        _reenter();
        _turn(LOOP, REST);
        _assertBoost(60);
    }

    function test_loopWithoutAStackIsNotUsedUp() public {
        _against(_moves(_attack(5)));
        _turn(RENORMALIZE, REST);
        _turn(STRIKE, REST);
        _turn(LOOP, REST);
        _assertBoost(0);
        _turn(REST, 0);
        _turn(LOOP, REST);
        _assertBoost(30);
    }

    function test_renormalizeFillsBaselightAndResetsLoop() public {
        _against(_moves(_attack(5)));
        _turn(LOOP, REST);
        assertTrue(loop.isLoopActive(engine, battleKey, 0, 0));
        _turn(RENORMALIZE, REST);
        assertEq(_level(0), 3);
        _assertBoost(0);
        assertFalse(loop.isLoopActive(engine, battleKey, 0, 0));
        _turn(LOOP, REST);
        _assertBoost(60);
    }

    /// @dev Burn's own cleanup must cope with its debuff already being gone.
    function test_renormalizeClearsBurnsDebuffButNotBurn() public {
        BurnStatus burn = new BurnStatus();
        _against(_moves(_inflict(burn), address(new MockEffectRemover())));
        _turn(REST, 0);
        assertEq(_state(0, 0, MonStateIndexName.Attack), -50);
        _turn(RENORMALIZE, REST);
        _assertBoost(0);
        (bool burned, uint256 slot,) = engine.getEffectData(battleKey, 0, 0, address(burn));
        assertTrue(burned);
        _turn(REST, 0, 1, uint16(slot));
        assertFalse(_has(0, 0, address(burn)));
        _assertBoost(0);
    }
}
