// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import "../../../src/Constants.sol";
import "../../../src/Enums.sol";
import "../../../src/Structs.sol";

import {IRuleset} from "../../../src/IRuleset.sol";
import {IEffect} from "../../../src/effects/IEffect.sol";
import {WitheringField} from "../../../src/effects/battlefield/WitheringField.sol";

import {sideWord} from "../../abstract/SlotWire.sol";
import {AfterDamageReboundEffect} from "../../mocks/AfterDamageReboundEffect.sol";
import {EffectAbility} from "../../mocks/EffectAbility.sol";
import {FieldHarness} from "./FieldHarness.sol";

/// @notice WitheringField: each live active loses a quarter of its current HP at round end while
///         it sits at or above a quarter of its max HP.
contract WitheringFieldTest is FieldHarness {
    WitheringField field;
    IRuleset ruleset;

    function setUp() public {
        _setUpHarness();
        field = new WitheringField();
        ruleset = _ruleset(IEffect(address(field)), INLINE_STAMINA_REGEN_RULESET);
    }

    function _hp(uint256 side, uint256 monIndex) internal view returns (int32) {
        return engine.getMonStateForBattle(battleKey, side, monIndex, MonStateIndexName.Hp);
    }

    function _restBoth() internal {
        _singlesTurn(NO_OP_MOVE_INDEX, 0, 0, NO_OP_MOVE_INDEX, 0, 0);
    }

    function test_turnZeroArmsTheFieldWithoutDraining() public {
        _startSingles(_mkTeam(2, 1000, 5, 10, weakAttack), _mkTeam(2, 1000, 5, 5, weakAttack), ruleset);
        _singlesLeads(0);

        assertEq(_hp(0, 0), 0, "Alice's lead is untouched on turn 0");
        assertEq(_hp(1, 0), 0, "Bob's lead is untouched on turn 0");
    }

    function test_drainsAQuarterOfCurrentHpUntilBelowAQuarterOfMax() public {
        // 16 max HP walks through exactly a quarter (4), which still drains, and then stops at 3.
        _startSingles(_mkTeam(2, 1000, 5, 10, weakAttack), _mkTeam(2, 16, 5, 5, weakAttack), ruleset);
        _singlesLeads(0);

        int32[7] memory aliceDeltas = [int32(-250), -437, -577, -682, -761, -761, -761];
        int32[7] memory bobDeltas = [int32(-4), -7, -9, -10, -11, -12, -13];
        for (uint256 i; i < 7; ++i) {
            _restBoth();
            assertEq(_hp(0, 0), aliceDeltas[i], "Alice withers by a quarter of current HP, rounded down");
            assertEq(_hp(1, 0), bobDeltas[i], "Bob withers through exactly a quarter of max HP");
        }

        _restBoth();
        assertEq(_hp(1, 0), -13, "below a quarter of max HP the field stops");
    }

    function test_benchIsUntouched() public {
        _startSingles(_mkTeam(2, 1000, 5, 10, weakAttack), _mkTeam(2, 1000, 5, 5, weakAttack), ruleset);
        _singlesLeads(0);
        _restBoth();

        assertEq(_hp(0, 0), -250, "the active withers");
        assertEq(_hp(0, 1), 0, "the benched mon is sheltered");
        assertEq(_hp(1, 1), 0, "the benched mon is sheltered");
    }

    function test_drainIsHpLossNotDamage() public {
        // Alice's second mon rebounds all damage it takes; the field's drain must not trigger it.
        Mon[] memory aTeam = _mkTeam(2, 1000, 5, 10, weakAttack);
        aTeam[1].ability = uint256(uint160(address(new EffectAbility(new AfterDamageReboundEffect()))));
        _startSingles(aTeam, _mkTeam(2, 1000, 5, 5, weakAttack), ruleset);
        _singlesLeads(0);

        _singlesTurn(SWITCH_MOVE_INDEX, 1, 0, NO_OP_MOVE_INDEX, 0, 0);
        assertEq(_hp(0, 1), -250, "the rebound effect never sees the drain");
    }

    function test_koedActiveIsSkipped() public {
        _startSingles(_mkTeam(2, 1000, 5, 10, killAttack), _mkTeam(2, 1000, 5, 5, weakAttack), ruleset);
        _singlesLeads(0);

        _singlesTurn(0, 0, 0, NO_OP_MOVE_INDEX, 0, 0);
        assertEq(engine.getMonStateForBattle(battleKey, 1, 0, MonStateIndexName.IsKnockedOut), 1, "B0 is KO'd");
        assertEq(_hp(0, 0), -250, "the surviving active still withers");
    }

    function test_doublesDrainsEveryActive() public {
        _startDoubles(_mkTeam(4, 1000, 5, 10, weakAttack), _mkTeam(4, 1000, 5, 5, weakAttack), ruleset);
        _slotLeads(1, 0);
        _restTurn(0);

        assertEq(_hp(0, 0), -250, "side 0 slot 0 withers");
        assertEq(_hp(0, 1), -250, "side 0 slot 1 withers");
        assertEq(_hp(1, 0), -250, "side 1 slot 0 withers");
        assertEq(_hp(1, 1), -250, "side 1 slot 1 withers");
        assertEq(_hp(0, 2), 0, "a benched mon is sheltered");
    }
}
