// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import "../../src/Constants.sol";
import "../../src/Enums.sol";
import "../../src/Structs.sol";

import {IRuleset} from "../../src/IRuleset.sol";
import {Storm} from "../../src/effects/battlefield/Storm.sol";
import {FrostbiteStatus} from "../../src/effects/status/FrostbiteStatus.sol";
import {IMoveSet} from "../../src/moves/IMoveSet.sol";

import {CloudStrike} from "../../src/mons/mulong/CloudStrike.sol";
import {GrandRespite} from "../../src/mons/mulong/GrandRespite.sol";
import {KingsLeisure} from "../../src/mons/mulong/KingsLeisure.sol";
import {SummonStorm} from "../../src/mons/mulong/SummonStorm.sol";

import {DoublesHelper} from "../abstract/DoublesHelper.sol";
import {playSlotTurn, playTurn, targetBits} from "../abstract/SlotWire.sol";
import {CustomAttack} from "../mocks/CustomAttack.sol";

contract MulongTest is DoublesHelper {
    uint8 constant REST = NO_OP_MOVE_INDEX;

    Storm storm;
    FrostbiteStatus frostbite;
    SummonStorm summonStorm;
    GrandRespite grandRespite;
    CloudStrike cloudStrike;
    KingsLeisure kingsLeisure;
    IMoveSet filler; // BP 40 Fire physical

    function setUp() public {
        _setUpDoubles();
        storm = new Storm();
        frostbite = new FrostbiteStatus();
        summonStorm = new SummonStorm(storm);
        grandRespite = new GrandRespite(typeCalc);
        cloudStrike = new CloudStrike(storm, frostbite);
        kingsLeisure = new KingsLeisure();
        filler = new CustomAttack(
            typeCalc,
            CustomAttack.Args({
                TYPE: Type.Fire, BASE_POWER: 40, ACCURACY: 100, STAMINA_COST: 1, PRIORITY: DEFAULT_PRIORITY
            })
        );
    }

    /// @dev Every combat stat 100, `filler` in the first lane.
    function _inert() internal view returns (Mon[] memory team) {
        team = new Mon[](3);
        for (uint256 i; i < 3; ++i) {
            team[i] = _mon(_stats(2000, 10), _moves(filler, filler), 0);
            MonStats memory s = team[i].stats;
            (s.stamina, s.attack, s.defense, s.specialAttack, s.specialDefense) = (10, 100, 100, 100, 100);
        }
    }

    function _sideSalt() internal pure override returns (uint104) {
        return uint104(1);
    }

    /// @dev Mulong leads side 0 slot 0; everyone else is inert.
    function _field(IMoveSet move0, IMoveSet move1, address ability) internal {
        Mon[] memory aTeam = _inert();
        aTeam[0].moves = _moves(move0, move1);
        aTeam[0].ability = uint256(uint160(ability));
        _startDoubles(aTeam, _inert());
        _turn0Leads();
    }

    /// @dev Only each side's slot 0 acts.
    function _turn(uint8 a, uint16 aExtra, uint8 b, uint16 bExtra) internal {
        playSlotTurn(engine, battleKey, _side(a, aExtra, REST, 0), _side(b, bExtra, REST, 0));
    }

    function _turn(uint8 a) internal {
        _turn(a, targetBits(B0), REST, 0);
    }

    function _isUp(uint256 side, address effect) internal view returns (bool up) {
        (up,,) = engine.getEffectData(battleKey, side, side == 2 ? 2 : 0, effect);
    }

    function _atk() internal view returns (int32) {
        return engine.getMonStateForBattle(battleKey, 0, 0, MonStateIndexName.Attack);
    }

    // ---- King's Leisure ----

    function test_kingsLeisure_halvesDamageBothWaysForThreeRoundsOnce() public {
        _field(filler, filler, address(kingsLeisure));
        assertEq(_atk(), -50);
        assertEq(engine.getMonStateForBattle(battleKey, 0, 0, MonStateIndexName.SpecialAttack), -50);
        _turn(REST, 0, 0, targetBits(A0));
        assertEq(_hp(0, 0), -20, "40 halved");
        assertTrue(_isUp(0, address(kingsLeisure)), "the send-in and one more round so far");
        _turn(REST);
        assertFalse(_isUp(0, address(kingsLeisure)));
        assertEq(_atk(), 0);
        _turn(REST, 0, 0, targetBits(A0));
        assertEq(_hp(0, 0), -60, "full damage");

        _turn(SWITCH_MOVE_INDEX, 2, REST, 0);
        _turn(SWITCH_MOVE_INDEX, 0, REST, 0);
        assertFalse(_isUp(0, address(kingsLeisure)), "once per battle");
        assertEq(_atk(), 0);
    }

    function test_kingsLeisure_pausesWhileBenched() public {
        _field(filler, filler, address(kingsLeisure));
        _turn(SWITCH_MOVE_INDEX, 2, REST, 0);
        _turn(REST);
        _turn(REST);
        assertEq(_atk(), -50, "kept on the bench");
        _turn(SWITCH_MOVE_INDEX, 0, REST, 0);
        assertTrue(_isUp(0, address(kingsLeisure)), "one round left");
        assertEq(_atk(), -50);
    }

    // ---- Summon Storm ----

    function test_storm_hitsEveryActiveForItsDuration() public {
        _field(summonStorm, filler, address(0));
        _turn(0);
        assertLt(_hp(0, 0), 0, "its caster too");
        assertLt(_hp(0, 1), 0);
        assertLt(_hp(1, 0), 0);
        assertLt(_hp(1, 1), 0);
        for (uint256 i = 1; i < storm.DEFAULT_DURATION(); ++i) {
            assertTrue(_isUp(2, address(storm)));
            _turn(REST);
        }
        assertFalse(_isUp(2, address(storm)));
        int32 settled = _hp(1, 0);
        _turn(REST);
        assertEq(_hp(1, 0), settled);
    }

    function test_storm_recastRestartsTheClockWithoutStacking() public {
        _field(summonStorm, filler, address(0));
        _turn(0);
        int32 tick = _hp(1, 0);
        _turn(0);
        assertEq(_hp(1, 0), tick * 2, "still one tick a round");
        for (uint256 i = 2; i < storm.DEFAULT_DURATION(); ++i) {
            _turn(REST);
        }
        assertTrue(_isUp(2, address(storm)), "would have ended without the recast");
        _turn(REST);
        assertFalse(_isUp(2, address(storm)));
    }

    /// @dev King's Leisure halves the caster's SpATK, so the storm halves with it.
    function test_storm_usesItsCastersStats() public {
        _field(summonStorm, filler, address(0));
        _turn(0);
        int32 full = _hp(1, 0);
        _field(summonStorm, filler, address(kingsLeisure));
        _turn(0);
        assertApproxEqAbs(_hp(1, 0) * 2, full, 1);
    }

    /// @dev Roster mon 0 is what an unwritten slot-1 lane would alias: benched on side 0, active on side 1.
    function test_storm_inSinglesHitsOnlyTheTwoActives() public {
        Mon[] memory aTeam = _inert();
        aTeam[1].moves = _moves(summonStorm);
        _startWithMode(aTeam, _inert(), IRuleset(address(0)), BATTLE_MODE_SINGLES);
        playTurn(engine, battleKey, SWITCH_MOVE_INDEX, 0, 1, SWITCH_MOVE_INDEX, 0, 0);
        playTurn(engine, battleKey, 0, 0, 0, REST, 0, 0);
        assertEq(_hp(0, 0), 0, "benched");
        assertLt(_hp(0, 1), 0);
        assertLt(_hp(1, 0), 0);
        assertApproxEqAbs(_hp(1, 0), _hp(0, 1), 10, "one tick each, give or take volatility");
    }

    // ---- Grand Respite ----

    /// @dev B0 outspeeds Mulong, so its switch resolves before the rest that sets off the strike.
    function test_grandRespite_nextRestHitsWhoeverIsInTheMarkedSlot() public {
        Mon[] memory aTeam = _inert();
        aTeam[0].moves = _moves(grandRespite);
        Mon[] memory bTeam = _inert();
        bTeam[0].stats.speed = 200;
        _startDoubles(aTeam, bTeam);
        _turn0Leads();
        _turn(0);
        assertEq(_hp(1, 0), 0, "arming does nothing yet");
        _turn(REST, 0, SWITCH_MOVE_INDEX, 2);
        assertEq(_hp(1, 0), 0, "it left in time");
        int32 struck = _hp(1, 2);
        assertLt(struck, 0);
        _turn(REST);
        assertEq(_hp(1, 2), struck, "one shot");
    }

    // ---- Cloud Strike ----

    function test_cloudStrike_goesFrom70To100PowerUnderStorm() public {
        _field(summonStorm, cloudStrike, address(0));
        assertEq(cloudStrike.getMeta(engine, battleKey, 0, 0).basePower, 70);
        _turn(1);
        int32 plain = _hp(1, 0);
        assertLt(plain, 0);

        _field(summonStorm, cloudStrike, address(0));
        _turn(0);
        assertEq(cloudStrike.getMeta(engine, battleKey, 0, 0).basePower, 100);
        int32 tick = _hp(1, 0);
        _turn(1);
        assertApproxEqAbs((_hp(1, 0) - tick * 2) * 70, plain * 100, 100);
    }
}
