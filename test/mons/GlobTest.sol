// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import "../../src/Constants.sol";
import "../../src/Enums.sol";
import "../../src/Structs.sol";

import {BlessedStatus} from "../../src/effects/status/BlessedStatus.sol";
import {IMoveSet} from "../../src/moves/IMoveSet.sol";

import {ChosenOne} from "../../src/mons/glob/ChosenOne.sol";
import {GetSlippery} from "../../src/mons/glob/GetSlippery.sol";
import {HolyMolt} from "../../src/mons/glob/HolyMolt.sol";

import {DoublesHelper} from "../abstract/DoublesHelper.sol";
import {playSlotTurn, targetBits} from "../abstract/SlotWire.sol";
import {CustomAttack} from "../mocks/CustomAttack.sol";

contract GlobTest is DoublesHelper {
    uint8 constant REST = NO_OP_MOVE_INDEX;

    BlessedStatus blessed;
    HolyMolt holyMolt;
    GetSlippery getSlippery;
    ChosenOne chosenOne;
    IMoveSet filler;

    function setUp() public {
        _setUpDoubles();
        blessed = new BlessedStatus();
        holyMolt = new HolyMolt(blessed);
        getSlippery = new GetSlippery();
        chosenOne = new ChosenOne(blessed);
        filler = new CustomAttack(
            typeCalc,
            CustomAttack.Args({
                TYPE: Type.Fire, BASE_POWER: 10, ACCURACY: 100, STAMINA_COST: 1, PRIORITY: DEFAULT_PRIORITY
            })
        );
    }

    function _sideSalt() internal pure override returns (uint104) {
        return uint104(1);
    }

    /// @dev Every combat stat 100; Glob leads slot 0 with `move0` and everyone else holds `filler`.
    function _field(IMoveSet move0) internal {
        Mon[] memory aTeam = _inert();
        aTeam[0].moves = _moves(move0);
        aTeam[0].ability = uint256(uint160(address(chosenOne)));
        _startDoubles(aTeam, _inert());
        _turn0Leads();
    }

    function _inert() internal view returns (Mon[] memory team) {
        team = new Mon[](3);
        for (uint256 i; i < 3; ++i) {
            team[i] = _mon(_stats(1000, 100), _moves(filler), 0);
            (team[i].stats.attack, team[i].stats.defense) = (100, 100);
        }
    }

    /// @dev Only each side's slot 0 acts.
    function _turn(uint8 a, uint16 aExtra, uint8 b) internal {
        playSlotTurn(engine, battleKey, _side(a, aExtra, REST, 0), _side(b, targetBits(A0), REST, 0));
    }

    function _isBlessed() internal view returns (bool up) {
        (up,,) = engine.getEffectData(battleKey, 0, 0, address(blessed));
    }

    function _moltCost() internal view returns (uint32) {
        return holyMolt.stamina(engine, battleKey, 0, 0);
    }

    function test_chosenOne_blessesOncePerBattle() public {
        _field(filler);
        assertTrue(_isBlessed());
        _turn(REST, 0, 0);
        assertFalse(_isBlessed(), "spent on the hit");
        _turn(SWITCH_MOVE_INDEX, 2, REST);
        _turn(SWITCH_MOVE_INDEX, 0, REST);
        assertFalse(_isBlessed());
    }

    function test_holyMolt_costRisesPerCastToItsCap() public {
        _field(holyMolt);
        assertEq(_moltCost(), 0);
        _turn(0, 0, REST);
        _turn(SWITCH_MOVE_INDEX, 2, REST);
        _turn(SWITCH_MOVE_INDEX, 0, REST);
        assertEq(_moltCost(), 1, "kept across a switch");
        _turn(0, 0, REST);
        assertEq(_moltCost(), 2);
        _turn(0, 0, REST);
        assertEq(_moltCost(), 3);
        _turn(0, 0, REST);
        assertEq(_moltCost(), 3);
    }

    function test_holyMolt_halvesCurrentHpButNeverKOs() public {
        Mon[] memory aTeam = _inert();
        aTeam[0].moves = _moves(holyMolt);
        aTeam[0].stats.hp = 3;
        aTeam[0].stats.stamina = 10;
        _startDoubles(aTeam, _inert());
        _turn0Leads();
        _turn(0, 0, 0);
        assertEq(_hp(0, 0), -1, "3 / 2, and Blessed takes the hit");
        _turn(0, 0, REST);
        assertEq(_hp(0, 0), -2);
        _turn(0, 0, REST);
        assertEq(_hp(0, 0), -2, "1 HP is kept");
    }

    function test_holyMolt_stillCostsHpWhileBlessed() public {
        _field(holyMolt);
        _turn(0, 0, REST);
        assertTrue(_isBlessed());
        assertEq(_hp(0, 0), -500);
    }

    function test_getSlippery_boostsAttackAndSpeed() public {
        _field(getSlippery);
        _turn(0, 0, REST);
        assertEq(engine.getMonStateForBattle(battleKey, 0, 0, MonStateIndexName.Attack), 50);
        assertEq(engine.getMonStateForBattle(battleKey, 0, 0, MonStateIndexName.Speed), 50);
    }
}
