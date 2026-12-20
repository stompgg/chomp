// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {MonStateIndexName} from "../../src/Enums.sol";
import {Mon} from "../../src/Structs.sol";
import {BurnStatus} from "../../src/effects/status/BurnStatus.sol";
import {FrostbiteStatus} from "../../src/effects/status/FrostbiteStatus.sol";
import {BigBellow} from "../../src/mons/aurox/BigBellow.sol";
import {BullRush} from "../../src/mons/aurox/BullRush.sol";
import {GildedRecovery} from "../../src/mons/aurox/GildedRecovery.sol";
import {IronWall} from "../../src/mons/aurox/IronWall.sol";
import {UpOnly} from "../../src/mons/aurox/UpOnly.sol";
import {VolatilePunch} from "../../src/mons/aurox/VolatilePunch.sol";

import {MonTestHelper} from "../abstract/MonTestHelper.sol";

contract AuroxTest is MonTestHelper {
    BurnStatus burn;
    FrostbiteStatus frostbite;

    function setUp() public {
        _setUpSingles();
        burn = new BurnStatus();
        frostbite = new FrostbiteStatus();
    }

    // ---- Up Only ----

    function test_upOnlyRaisesAttackPerHitForGood() public {
        Mon memory mon = _mon(1000, 100, _moves(_attack(10)));
        Mon memory aurox = _mon(1000, 100, _moves(_attack(10)));
        aurox.ability = _word(address(new UpOnly()));
        _begin(_team(aurox, mon), _team(mon));
        _turn(REST, 0);
        assertEq(_state(0, 0, MonStateIndexName.Attack), 10);
        _turn(SWAP, 1, REST, 0);
        _turn(SWAP, 0, REST, 0);
        assertEq(_state(0, 0, MonStateIndexName.Attack), 10, "kept through a switch");
        _turn(REST, 0);
        assertEq(_state(0, 0, MonStateIndexName.Attack), 21, "1.1 squared: re-entering adds no second copy");
    }

    // ---- Bull Rush ----

    function test_bullRushCostsAFifthOfMaxHp() public {
        Mon[] memory team = _team(_mon(1000, 10, _moves(address(new BullRush(typeCalc)))));
        _begin(team, team);
        _turn(0, REST);
        assertLt(_hp(1, 0), 0);
        assertEq(_hp(0, 0), -200);
    }

    /// @dev The recoil would KO Aurox too, but the game is already won.
    function test_bullRushWinsWhenItsRecoilWouldAlsoKO() public {
        Mon[] memory team = _team(_mon(100, 10, _moves(address(new BullRush(typeCalc)), _attack(85))));
        _begin(team, team);
        _turn(REST, 1);
        _turn(0, REST);
        assertTrue(_ko(1, 0));
        assertEq(_hp(0, 0), -85, "no recoil");
        assertEq(engine.getWinner(battleKey), ALICE);
    }

    // ---- Big Bellow ----

    function test_bigBellowHalvesSpecialAttackAndSpeed() public {
        Mon[] memory team = _team(_mon(1000, 100, _moves(address(new BigBellow()))));
        _begin(team, team);
        _turn(0, REST);
        assertEq(_state(1, 0, MonStateIndexName.SpecialAttack), -50);
        assertEq(_state(1, 0, MonStateIndexName.Speed), -50);
    }

    // ---- Gilded Recovery ----

    function test_gildedRecoveryTradesATeammatesStatusForHpAndStamina() public {
        Mon memory mon = _mon(1600, 10, _moves(address(new GildedRecovery()), _inflict(frostbite), _attack(1000)));
        _begin(_team(mon, mon), _team(mon));
        _turn(REST, 1);
        _turn(SWAP, 1, 2, 0);
        _turn(0, 1, REST, 0);
        assertEq(_hp(0, 1), -1000, "nothing without a status");
        assertEq(_stamina(0, 1), -2);

        _turn(0, 0, REST, 0);
        assertFalse(_has(0, 0, address(frostbite)));
        assertEq(_stamina(0, 0), 1, "the cured mon gains it");
        assertEq(_hp(0, 1), -200, "the user heals half");

        _turn(REST, 1);
        assertEq(_hp(0, 1), -300, "frostbite");
        _turn(0, 1, REST, 0);
        assertEq(_hp(0, 1), 0, "cures itself, no overheal");
        assertEq(_stamina(0, 1), -5);
    }

    // ---- Iron Wall ----

    function test_ironWallHealsAFifthOncePerSwitchIn() public {
        Mon memory mon = _mon(1000, 10, _moves(address(new IronWall()), _attack(300)));
        _begin(_team(mon, mon), _team(mon));
        _turn(REST, 1);
        _turn(0, REST);
        assertEq(_hp(0, 0), -100);
        _turn(0, REST);
        assertEq(_hp(0, 0), -100, "already up");
        _turn(SWAP, 1, REST, 0);
        _turn(SWAP, 0, REST, 0);
        _turn(0, REST);
        assertEq(_hp(0, 0), 0, "again after a switch, no overheal");
    }

    function test_ironWallRegainsHalfOfEveryHitItSurvives() public {
        // The last hit is big enough that halving it in int32 would overflow.
        Mon[] memory team = _team(_mon(1000, 10, _moves(address(new IronWall()), _attack(300), _attack(50_000_000))));
        _begin(team, team);
        _turn(0, REST);
        _turn(REST, 1);
        assertEq(_hp(0, 0), -150);
        _turn(REST, 1);
        assertEq(_hp(0, 0), -300);
        _turn(REST, 2);
        assertTrue(_ko(0, 0));
        assertEq(_hp(0, 0), -50_000_300, "nothing back from a KO");
    }

    // ---- Volatile Punch ----

    function _punch(uint256 rng) internal {
        Mon[] memory team = _team(_mon(1000, 10, _moves(address(new VolatilePunch(typeCalc, burn, frostbite)))));
        mockOracle.setRNG(rng);
        _begin(team, team);
        _turn(0, REST);
        assertLt(_hp(1, 0), 0);
    }

    /// @dev Precomputed seeds: 344 and 342 roll 49 (the highest that inflicts) and pick each status, 165 rolls 50.
    function test_volatilePunchInflictsFrostbiteOrBurnHalfTheTime() public {
        _punch(344);
        assertTrue(_has(1, 0, address(frostbite)));
        _punch(342);
        assertTrue(_has(1, 0, address(burn)));
        _punch(165);
        assertEq(engine.getMonStatusClass(battleKey, 1, 0), 0);
    }
}
