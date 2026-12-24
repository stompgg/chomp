// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {SWITCH_PRIORITY} from "../../src/Constants.sol";
import {DefaultRuleset} from "../../src/DefaultRuleset.sol";
import {Engine} from "../../src/Engine.sol";
import {MonStateIndexName} from "../../src/Enums.sol";
import {IEngineHook} from "../../src/IEngineHook.sol";
import {Mon} from "../../src/Structs.sol";
import {IEffect} from "../../src/effects/IEffect.sol";
import {StaminaRegen} from "../../src/effects/StaminaRegen.sol";
import {BurnStatus} from "../../src/effects/status/BurnStatus.sol";
import {FrostbiteStatus} from "../../src/effects/status/FrostbiteStatus.sol";
import {PanicStatus} from "../../src/effects/status/PanicStatus.sol";
import {SleepStatus} from "../../src/effects/status/SleepStatus.sol";
import {ZapStatus} from "../../src/effects/status/ZapStatus.sol";
import {ATTACK_PARAMS} from "../../src/moves/StandardAttackStructs.sol";

import {MonTestHelper} from "../abstract/MonTestHelper.sol";
import {playTurn} from "../abstract/SlotWire.sol";
import {DirectStatWriteMove} from "../mocks/DirectStatWriteMove.sol";
import {EffectAbility} from "../mocks/EffectAbility.sol";
import {OnUpdateMonStateHealEffect} from "../mocks/OnUpdateMonStateHealEffect.sol";
import {ReduceSpAtkMove} from "../mocks/ReduceSpAtkMove.sol";

contract EffectTest is MonTestHelper {
    uint256 constant STAY = 1; // Oracle rolls for Bob's mon 0: the status holds, or ends early
    uint256 constant WAKE = 2;

    function setUp() public {
        _setUpSingles();
    }

    /// @dev Two-mon teams carrying [inflict `status`, KO]; Alice is faster.
    function _beginWith(IEffect status) internal returns (address) {
        Mon memory bob = _mon(1600, 100, _moves(_inflict(status), _attack(1600)));
        Mon memory alice = _mon(1600, 100, bob.moves);
        alice.stats.speed = 101;
        _begin(_team(alice, alice), _team(bob, bob));
        mockOracle.setRNG(STAY);
        return address(status);
    }

    function _assertBoth(MonStateIndexName what, int32 value) internal view {
        assertEq(_state(0, 0, what), value);
        assertEq(_state(1, 0, what), value);
    }

    function test_frostbiteChipsAndHalvesSpAtkWithoutStacking() public {
        _beginWith(new FrostbiteStatus());
        for (int32 turn = 1; turn < 4; ++turn) {
            turn < 3 ? _turn(0, 0) : _turn(REST, REST);
            _assertBoth(MonStateIndexName.Hp, -100 * turn);
            _assertBoth(MonStateIndexName.SpecialAttack, -50);
        }
    }

    function test_burnHalvesAttackAndEscalatesTwice() public {
        _beginWith(new BurnStatus());
        int32[4] memory hp = [int32(-100), -300, -700, -1100];
        for (uint256 i; i < 4; ++i) {
            _turn(0, 0);
            _assertBoth(MonStateIndexName.Hp, hp[i]);
            _assertBoth(MonStateIndexName.Attack, -50);
        }
    }

    function test_panicDrainsStaminaToZeroForThreeTurns() public {
        address panic = address(new PanicStatus());
        Mon memory bob = _mon(1600, 100, _moves(_inflict(IEffect(panic))));
        bob.stats.stamina = 2;
        _begin(_team(bob), _team(bob));
        mockOracle.setRNG(STAY);
        _turn(0, REST);
        assertEq(_stamina(1, 0), -1);
        _turn(REST, REST);
        assertTrue(_has(1, 0, panic));
        _turn(REST, REST);
        assertEq(_stamina(1, 0), -2, "never below zero");
        assertFalse(_has(1, 0, panic));
    }

    function test_sleepCancelsMovesButNotSwitches() public {
        _beginWith(new SleepStatus());
        _turn(0, 0);
        assertEq(_stamina(1, 0), 0, "asleep before it acts");
        _turn(REST, 0);
        assertEq(_stamina(1, 0), 0);
        mockOracle.setRNG(WAKE);
        _turn(REST, 0);
        assertEq(_stamina(1, 0), -1, "awake");
        mockOracle.setRNG(STAY);
        _turn(SWAP, 1, REST, 0);
        assertEq(_active(0), 1);
    }

    function test_oneSleeperPerSideUnlessItWakesOrFalls() public {
        address sleep = _beginWith(new SleepStatus());
        _turn(0, REST);
        _turn(REST, 0, SWAP, 1);
        _turn(0, REST);
        assertFalse(_has(1, 1, sleep), "mon 0 still sleeps on the bench");

        sleep = _beginWith(new SleepStatus());
        _turn(0, REST);
        mockOracle.setRNG(WAKE);
        _turn(REST, REST);
        assertFalse(_has(1, 0, sleep));
        _turn(0, REST);
        assertTrue(_has(1, 0, sleep), "awake again, so it can be put back to sleep");

        sleep = _beginWith(new SleepStatus());
        _turn(0, REST);
        _turn(1, REST);
        _replace(1, 1);
        _turn(0, REST);
        assertTrue(_has(1, 1, sleep), "a fallen sleeper doesn't count");
    }

    function test_zapSkipsOneMoveAndWaitsOutASwitch() public {
        address zap = address(new ZapStatus());
        ATTACK_PARAMS memory params = _params(0);
        (params.EFFECT, params.EFFECT_ACCURACY, params.PRIORITY) = (IEffect(zap), 100, uint32(SWITCH_PRIORITY) + 1);
        Mon memory bob = _mon(1600, 100, _moves(_attack(params), _inflict(IEffect(zap))));
        Mon memory alice = _mon(1600, 101, bob.moves);
        _begin(_team(alice), _team(bob, bob));
        _turn(0, 0);
        assertEq(_stamina(1, 0), 0, "skipped");
        _turn(0, 0, SWAP, 1);
        assertEq(_active(1), 0, "even a switch, if hit before it");
        _turn(1, 0, SWAP, 1);
        _turn(REST, 0, SWAP, 0);
        assertEq(_active(1), 0, "a later switch goes through");
        assertTrue(_has(1, 1, zap), "and keeps the zap");
        _turn(REST, 0, SWAP, 1);
        _turn(REST, 0);
        assertEq(_stamina(1, 1), 0);
        assertFalse(_has(1, 1, zap));
    }

    function test_staminaRegenEffect() public {
        IEffect[] memory effects = new IEffect[](1);
        effects[0] = new StaminaRegen();
        ATTACK_PARAMS memory params = _params(0);
        params.STAMINA_COST = 5;
        Mon[] memory team = _team(_mon(20, 1, _moves(_attack(params))));
        defaultRegistry.setTeam(ALICE, team);
        defaultRegistry.setTeam(BOB, team);
        battleKey = _startBattle(
            engine, mockOracle, defaultRegistry, new IEngineHook[](0), new DefaultRuleset(engine, effects)
        );
        _sendIn(battleKey);
        _turn(0, 0);
        _assertBoth(MonStateIndexName.Stamina, -4);
        _turn(REST, REST);
        _assertBoth(MonStateIndexName.Stamina, -2);
    }

    function test_statChangeFiresOnUpdateMonState() public {
        Mon memory bob = _mon(20, 10, new uint256[](0));
        bob.ability = _word(address(new EffectAbility(new OnUpdateMonStateHealEffect())));
        _begin(_team(_mon(20, 10, _moves(address(new ReduceSpAtkMove())))), _team(bob));
        _turn(0, REST);
        assertEq(_state(1, 0, MonStateIndexName.SpecialAttack), -1);
        assertEq(_hp(1, 0), 5);
    }

    function test_directStatWriteReverts() public {
        Mon[] memory team = _team(_mon(20, 10, _moves(address(new DirectStatWriteMove()))));
        _begin(team, team);
        vm.expectRevert(Engine.StatRequiresStatBoost.selector);
        playTurn(engine, battleKey, 0, 0, 0, 0, 0, 0);
    }
}
