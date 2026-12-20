// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {DEFAULT_PRIORITY, INLINE_STAMINA_REGEN_RULESET, MOVE_LANES_PER_MON} from "../../src/Constants.sol";
import {Type} from "../../src/Enums.sol";
import {IEngineHook} from "../../src/IEngineHook.sol";
import {IRuleset} from "../../src/IRuleset.sol";
import {Mon} from "../../src/Structs.sol";
import {SleepStatus} from "../../src/effects/status/SleepStatus.sol";
import {ContagiousSlumber} from "../../src/mons/xmon/ContagiousSlumber.sol";
import {Dreamcatcher} from "../../src/mons/xmon/Dreamcatcher.sol";
import {InvokeTaboo} from "../../src/mons/xmon/InvokeTaboo.sol";
import {OldVengeance} from "../../src/mons/xmon/OldVengeance.sol";
import {Somniphobia} from "../../src/mons/xmon/Somniphobia.sol";
import {VitalSiphon} from "../../src/mons/xmon/VitalSiphon.sol";
import {ATTACK_PARAMS} from "../../src/moves/StandardAttackStructs.sol";

import {MonTestHelper} from "../abstract/MonTestHelper.sol";
import {ForceSwitchMove} from "../mocks/ForceSwitchMove.sol";

contract XmonTest is MonTestHelper {
    uint8 constant CAST = 0;
    uint8 constant BURN = 1; // spends stamina and does nothing else

    SleepStatus sleep;

    function setUp() public {
        _setUpSingles();
        sleep = new SleepStatus();
    }

    /// @dev `_begin` with the production stamina regen.
    function _beginRegen(Mon[] memory alice, Mon[] memory bob) internal {
        defaultRegistry.setTeam(ALICE, alice);
        defaultRegistry.setTeam(BOB, bob);
        battleKey = _startBattle(
            engine,
            mockOracle,
            defaultRegistry,
            matchmaker,
            new IEngineHook[](0),
            IRuleset(INLINE_STAMINA_REGEN_RULESET),
            address(commitManager)
        );
        _sendIn(battleKey);
    }

    function _attack(uint32 power, uint32 stamina) internal returns (address) {
        ATTACK_PARAMS memory params = _params(power);
        params.STAMINA_COST = stamina;
        return _attack(params);
    }

    function test_contagiousSlumberSleepsBothMons() public {
        Mon[] memory team = _team(_mon(1000, 10, _moves(address(new ContagiousSlumber(sleep)))));
        _begin(team, team);
        _turn(CAST, REST);
        assertTrue(_has(0, 0, address(sleep)));
        assertTrue(_has(1, 0, address(sleep)));
    }

    // ---- Vital Siphon ----

    // Precomputed (accuracy roll, steal roll): it needs under 90 to hit and under 50 to steal.
    uint256 constant HIT_NO_STEAL = 0; // 77, 50
    uint256 constant HIT_STEAL = 1; // 29, 40
    uint256 constant MISS_STEAL = 22; // 99, 44

    function test_vitalSiphonStealsStaminaOnlyOnAHitAndIfAnyIsLeft() public {
        Mon memory mon = _mon(1000, 10, _moves(address(new VitalSiphon(typeCalc))));
        Mon memory foe = _mon(1000, 10, _moves(_attack(5)));
        foe.stats.stamina = 1;
        _begin(_team(mon), _team(foe));
        mockOracle.setRNG(MISS_STEAL);
        _turn(CAST, REST);
        assertEq(_hp(1, 0), 0);
        mockOracle.setRNG(HIT_NO_STEAL);
        _turn(CAST, REST);
        assertLt(_hp(1, 0), 0);
        assertEq(_stamina(1, 0), 0);
        assertEq(_stamina(0, 0), -4);

        mockOracle.setRNG(HIT_STEAL);
        _turn(CAST, REST);
        assertEq(_stamina(1, 0), -1);
        assertEq(_stamina(0, 0), -5, "2 spent, 1 stolen");
        _turn(CAST, REST);
        assertEq(_stamina(1, 0), -1);
        assertEq(_stamina(0, 0), -7, "nothing left to steal");
    }

    // ---- Somniphobia: each stamina gain costs 100 of 800 HP per stack ----

    function _somniphobia() internal returns (Somniphobia somniphobia, Mon memory mon) {
        somniphobia = new Somniphobia();
        mon = _mon(800, 10, _moves(address(somniphobia), _attack(0, 2)));
    }

    function test_somniphobiaStacksButARecastKeepsTheTimer() public {
        (, Mon memory mon) = _somniphobia();
        _beginRegen(_team(mon), _team(mon));
        _turn(CAST, BURN);
        assertEq(_hp(1, 0), -100);
        _turn(CAST, REST);
        assertEq(_hp(1, 0), -300, "two stacks");
        _turn(REST, BURN);
        _turn(REST, BURN);
        assertEq(_hp(1, 0), -700, "the fourth round counts in full");
        _turn(REST, BURN);
        assertEq(_hp(1, 0), -700, "over four rounds after the first cast");
        assertEq(_hp(0, 0), 0, "never its own side");
    }

    function test_somniphobiaRunsSeparatelyForEachSide() public {
        (Somniphobia somniphobia, Mon memory mon) = _somniphobia();
        _beginRegen(_team(mon), _team(mon));
        _turn(CAST, BURN);
        _turn(REST, REST);
        _turn(BURN, CAST);
        assertEq(_hp(0, 0), -100);
        assertEq(_hp(1, 0), -300);
        _turn(REST, REST);
        _turn(BURN, BURN);
        assertFalse(_has(1, 0, address(somniphobia)), "Alice's cast is over");
        assertEq(_hp(0, 0), -300, "Bob's is not");
        assertEq(_hp(1, 0), -300);
        _turn(REST, REST);
        _turn(REST, REST);
        assertFalse(_has(0, 0, address(somniphobia)));
        assertFalse(_has(2, 2, address(somniphobia)));
    }

    function test_somniphobiaFollowsOpposingSwitches() public {
        (Somniphobia somniphobia, Mon memory mon) = _somniphobia();
        _beginRegen(_team(mon, mon), _team(mon, mon));
        _turn(CAST, REST);
        _turn(SWAP, 1, SWAP, 1);
        assertFalse(_has(1, 0, address(somniphobia)));
        assertFalse(_has(0, 1, address(somniphobia)), "not the caster's side");
        _turn(REST, BURN);
        assertEq(_hp(1, 1), -100);
    }

    // ---- Invoke Taboo ----

    function test_invokeTabooSleepsOnRepeatingTheLastBrandedMove() public {
        Mon memory mon = _mon(1000, 10, _moves(address(new InvokeTaboo(sleep))));
        Mon memory foe = _mon(1000, 10, _moves(_attack(1), _attack(1)));
        _begin(_team(mon), _team(foe));
        _turn(CAST, REST);
        _turn(REST, REST);
        _turn(CAST, 0);
        _turn(CAST, 1);
        _turn(REST, 0);
        assertFalse(_has(1, 0, address(sleep)), "resting is never taboo, and the second brand replaced the first");
        _turn(REST, 1);
        assertTrue(_has(1, 0, address(sleep)));
    }

    function test_invokeTabooEndsOnSwitchOut() public {
        Mon memory mon = _mon(1000, 10, _moves(address(new InvokeTaboo(sleep))));
        Mon memory foe = _mon(1000, 10, _moves(_attack(1)));
        _begin(_team(mon), _team(foe, foe));
        _turn(CAST, 0);
        _turn(REST, 0, SWAP, 1);
        _turn(REST, 0, SWAP, 0);
        _turn(REST, 0);
        assertFalse(_has(1, 0, address(sleep)));
    }

    // ---- Dreamcatcher ----

    /// @dev Regression: the Engine's inline regen once skipped the hook Dreamcatcher listens to.
    function test_dreamcatcherHealsOnEveryStaminaGain() public {
        Mon memory xmon = _mon(160, 10, _moves(_attack(25), _attack(0, 3)));
        xmon.ability = _word(address(new Dreamcatcher()));
        _beginRegen(_team(xmon), _team(xmon));
        _turn(BURN, 0);
        assertEq(_hp(0, 0), -15, "25 taken, a sixteenth healed");
        _turn(REST, REST);
        assertEq(_hp(0, 0), 0, "two gains, capped at full HP");
    }

    // ---- Old Vengeance ----

    /// @dev Damage to Bob from a cast he rests through, then from one he answers with `answer`.
    function _vengeance(address answer, uint16 answerExtra) internal returns (int32 single, int32 answered) {
        Mon memory xmon = _mon(500, 100, _moves(address(new OldVengeance(typeCalc))));
        xmon.stats.stamina = 12; // three casts
        Mon memory foe = _mon(5000, 100, _moves(answer));
        _begin(_team(xmon, xmon), _team(foe));
        _turn(CAST, REST);
        single = -_hp(1, 0);
        assertApproxEqRel(single, 30, 0.1e18);
        _turn(CAST, 0, 0, answerExtra);
        answered = -_hp(1, 0) - single;
    }

    function test_oldVengeanceHitsAgainPerStaminaTheFoeSpent() public {
        (int32 single, int32 answered) = _vengeance(_attack(0, 3), 0);
        assertApproxEqRel(answered, 4 * single, 0.1e18);
        int32 before = _hp(1, 0);
        _turn(REST, 0);
        assertEq(_hp(1, 0), before, "only on the turn it is cast");
    }

    /// @dev A move index past the mon's lanes spends nothing; it used to revert the turn.
    function test_oldVengeanceIgnoresOutOfRangeMove() public {
        (int32 single,) = _vengeance(_attack(0, 0), 0);
        _turn(CAST, uint8(MOVE_LANES_PER_MON));
        assertEq(_hp(1, 0), -3 * single, "immediate hit only");
    }

    function test_oldVengeanceOutlivesItsCaster() public {
        address forceOut = address(
            new ForceSwitchMove(ForceSwitchMove.Args({TYPE: Type.Cosmic, STAMINA_COST: 3, PRIORITY: DEFAULT_PRIORITY}))
        );
        (int32 single, int32 answered) = _vengeance(forceOut, 1 << 1);
        assertEq(_active(0), 1);
        assertApproxEqRel(answered, 4 * single, 0.1e18, "forced out");

        (single, answered) = _vengeance(_attack(500, 3), 0);
        assertTrue(_ko(0, 0));
        assertApproxEqRel(answered, 4 * single, 0.1e18, "KO'd");
    }
}
