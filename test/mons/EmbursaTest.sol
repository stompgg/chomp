// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {DEFAULT_PRIORITY, MOVE_CONTEXT_STATUS_LANES, MOVE_META_DYNAMIC} from "../../src/Constants.sol";
import {MonStateIndexName} from "../../src/Enums.sol";
import {Mon} from "../../src/Structs.sol";
import {BurnStatus} from "../../src/effects/status/BurnStatus.sol";
import {HeatBeacon} from "../../src/mons/embursa/HeatBeacon.sol";
import {HoneyBribe} from "../../src/mons/embursa/HoneyBribe.sol";
import {Q5} from "../../src/mons/embursa/Q5.sol";
import {SetAblaze} from "../../src/mons/embursa/SetAblaze.sol";
import {Tinderclaws} from "../../src/mons/embursa/Tinderclaws.sol";
import {MoveSlotLib} from "../../src/moves/MoveSlotLib.sol";

import {MonTestHelper} from "../abstract/MonTestHelper.sol";

contract EmbursaTest is MonTestHelper {
    BurnStatus burn;
    Q5 q5;

    function setUp() public {
        _setUpSingles();
        burn = new BurnStatus();
        q5 = new Q5(typeCalc);
    }

    function _rest(uint256 turns) internal {
        for (uint256 i; i < turns; ++i) {
            _turn(REST, REST);
        }
    }

    // ---- Q5 ----

    function test_q5DetonatesOnTheFifthTurnOneAtATime() public {
        Mon[] memory team = _team(_mon(1000, 10, _moves(address(q5))));
        _begin(team, team);
        mockOracle.setRNG(28); // no crit, and the volatility roll is 0
        _turn(0, REST);
        _turn(0, REST); // ignored
        _rest(3);
        assertEq(_hp(1, 0), 0);
        _rest(2);
        assertEq(_hp(1, 0), -150);
        _turn(0, REST);
        _rest(5);
        assertEq(_hp(1, 0), -300, "free again once it has gone off");
    }

    /// @dev Q5 goes off at round start, so its KO cancels whatever both sides had queued.
    function test_q5KOCancelsQueuedMoves() public {
        Mon memory alice = _mon(1000, 10, _moves(address(q5)));
        Mon memory bob = _mon(100, 10, _moves(_attack(50)));
        for (uint256 i; i < 2; ++i) {
            _begin(_team(alice, alice), _team(bob, bob));
            _turn(0, REST);
            _rest(4);
            if (i == 0) {
                _turn(REST, 0);
            } else {
                _turn(SWAP, 1, SWAP, 1);
            }
            assertTrue(_ko(1, 0));
            assertEq(_hp(0, 0), 0, "no attack");
            assertEq(_active(0), 0, "no switch");
            assertEq(_active(1), 0);
            assertEq(engine.getBattleContext(battleKey).playerSwitchForTurnFlag, 1, "only Bob replaces");
        }
    }

    // ---- Heat Beacon ----

    function test_heatBeaconSpreadsBurnOnlyWhileBurned() public {
        HeatBeacon beacon = new HeatBeacon(burn);
        Mon memory mon = _mon(1000, 10, _moves(address(beacon), _inflict(burn)));
        mon.moves[0] = MoveSlotLib.packDeployed(address(beacon), 0, MOVE_META_DYNAMIC) | MOVE_CONTEXT_STATUS_LANES;
        _begin(_team(mon), _team(mon));
        _turn(0, REST);
        assertFalse(_has(1, 0, address(burn)));
        _turn(REST, 1);
        _turn(0, REST);
        assertTrue(_has(1, 0, address(burn)));
    }

    function test_heatBeaconRaisesPriorityUntilTheNextMove() public {
        HeatBeacon beacon = new HeatBeacon(burn);
        Mon[] memory team = _team(
            _mon(
                1000,
                10,
                _moves(address(beacon), address(q5), address(new SetAblaze(typeCalc, burn)), address(new HoneyBribe()))
            )
        );
        _begin(team, team);
        for (uint8 move = 1; move < 4; ++move) {
            _turn(0, REST);
            assertEq(beacon.priority(engine, battleKey, 0), DEFAULT_PRIORITY + 1);
            _turn(move, REST);
            assertEq(beacon.priority(engine, battleKey, 0), DEFAULT_PRIORITY);
        }
    }

    // ---- Honey Bribe ----

    function test_honeyBribeHealsEachByItsOwnMaxHpLessEachTime() public {
        Mon memory embursa = _mon(400, 100, _moves(address(new HoneyBribe()), _attack(600)));
        embursa.stats.stamina = 20;
        _begin(_team(embursa), _team(_mon(1000, 100, _moves(_attack(390)))));
        _turn(1, 0);
        int32[5] memory own = [int32(-190), -90, -40, -15, 0];
        int32[5] memory foe = [int32(-350), -225, -163, -132, -101];
        for (uint256 i; i < 5; ++i) {
            _turn(0, REST);
            assertEq(_hp(0, 0), own[i], "1/2, 1/4, 1/8, then 1/16 of 400");
            assertEq(_hp(1, 0), foe[i], "half those fractions, of 1000");
            if (i == 0) {
                assertEq(_state(1, 0, MonStateIndexName.SpecialDefense), -50);
            }
        }
    }

    // ---- Tinderclaws ----

    function test_tinderclawsBurnsItselfForSpAtkUntilItRests() public {
        address claws = address(0x7CAF); // fixed, because its roll hashes its own address
        vm.etch(claws, address(new Tinderclaws(burn)).code);
        Mon memory embursa = _mon(1000, 100, _moves(_attack(10)));
        embursa.ability = _word(claws);
        _begin(_team(embursa, embursa), _team(_mon(1000, 100, new uint256[](0))));
        mockOracle.setRNG(3); // no burn
        _turn(0, REST);
        assertFalse(_has(0, 0, address(burn)));

        mockOracle.setRNG(1); // burn
        _turn(SWAP, 1, REST, 0);
        _turn(SWAP, 0, REST, 0);
        assertFalse(_has(0, 0, address(burn)), "switching isn't a move");
        _turn(0, REST);
        assertTrue(_has(0, 0, address(burn)));
        assertEq(_state(0, 0, MonStateIndexName.SpecialAttack), 50);
        assertEq(_state(0, 0, MonStateIndexName.Attack), -50);
        _turn(0, REST);
        assertEq(_state(0, 0, MonStateIndexName.SpecialAttack), 50, "only once");

        _turn(REST, REST);
        assertFalse(_has(0, 0, address(burn)));
        assertEq(_state(0, 0, MonStateIndexName.SpecialAttack), 0);
    }
}
