// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {MonStateIndexName, Type} from "../../src/Enums.sol";
import {Mon} from "../../src/Structs.sol";
import {Overclock} from "../../src/effects/battlefield/Overclock.sol";
import {ZapStatus} from "../../src/effects/status/ZapStatus.sol";
import {DualShock} from "../../src/mons/volthare/DualShock.sol";
import {MegaStarBlast} from "../../src/mons/volthare/MegaStarBlast.sol";
import {PreemptiveShock} from "../../src/mons/volthare/PreemptiveShock.sol";
import {Quickstorm} from "../../src/mons/volthare/Quickstorm.sol";
import {RoundTrip} from "../../src/mons/volthare/RoundTrip.sol";

import {MonTestHelper} from "../abstract/MonTestHelper.sol";
import {GlobalEffectAttack} from "../mocks/GlobalEffectAttack.sol";

contract VolthareTest is MonTestHelper {
    uint8 constant DUAL_SHOCK = 0;
    uint8 constant STAR_BLAST = 1;
    uint8 constant QUICKSTORM = 2;
    uint8 constant ROUND_TRIP = 3;
    uint8 constant HIT = 0; // the foe's only move

    // Alice's Mega Star Blast rolls
    uint256 constant ZAPS_IF_IT_HITS = 39; // and misses at 60 accuracy
    uint256 constant NEVER_ZAPS = 1; // and hits at 60 accuracy

    Overclock overclock;
    uint256[] kit;

    function setUp() public {
        _setUpSingles();
        overclock = new Overclock();
        ZapStatus zap = new ZapStatus();
        kit = _moves(
            address(new DualShock(typeCalc, zap, overclock)),
            address(new MegaStarBlast(typeCalc, zap, overclock)),
            address(new Quickstorm(typeCalc, zap)),
            address(new RoundTrip(typeCalc))
        );
    }

    /// @dev No ability, so a move's damage can be read alone.
    function _volthare() internal view returns (Mon memory mon) {
        mon = _mon(1000, 100, kit);
        mon.stats.speed = 200;
        mon.stats.attack = 50; // the whole kit is Special
    }

    function _foe() internal returns (Mon memory) {
        return _mon(1000, 100, _moves(_attack(5)));
    }

    function _withShock() internal returns (Mon memory mon) {
        mon = _volthare();
        mon.ability = _word(address(new PreemptiveShock(typeCalc)));
    }

    function test_preemptiveShockHitsOnEveryEntry() public {
        _begin(_team(_withShock(), _foe()), _team(_foe(), _foe()));
        int32 first = _hp(1, 0);
        assertApproxEqAbs(first, -10, 1, "Special Attack");
        _turn(SWAP, 1, REST, 0);
        _turn(SWAP, 0, REST, 0);
        assertApproxEqAbs(_hp(1, 0) - first, -10, 1);
    }

    function test_quickstormOnlyWorksOnTheFirstTurnAfterEntering() public {
        _begin(_team(_withShock(), _foe()), _team(_foe(), _foe()));
        int32 before = _hp(1, 0);
        _turn(QUICKSTORM, HIT);
        int32 landed = _hp(1, 0);
        assertApproxEqAbs(landed - before, -30, 3);
        assertEq(_hp(0, 0), 0, "Zapped before it could hit");

        _turn(QUICKSTORM, HIT);
        assertEq(_hp(1, 0), landed);
        assertEq(_hp(0, 0), -5, "no Zap");

        _turn(SWAP, 1, REST, 0);
        _turn(SWAP, 0, REST, 0);
        before = _hp(1, 0);
        _turn(QUICKSTORM, REST);
        assertLt(_hp(1, 0), before, "usable again");
    }

    function test_dualShockOverclocksButSkipsItsNextTurn() public {
        _begin(_team(_volthare()), _team(_foe()));
        _turn(DUAL_SHOCK, REST);
        int32 landed = _hp(1, 0);
        assertApproxEqAbs(landed, -60, 6);
        assertEq(_state(0, 0, MonStateIndexName.Speed), 50, "Overclocked");
        _turn(DUAL_SHOCK, REST);
        assertEq(_hp(1, 0), landed, "Zapped");
    }

    function test_megaStarBlastSpendsOverclockToAlwaysHit() public {
        Mon memory volthare = _volthare();
        // Overclock without Dual Shock's Zap, which would use up most of its duration
        volthare.moves[0] = _word(address(new GlobalEffectAttack(overclock, GlobalEffectAttack.Args(Type.None, 0, 0))));
        _begin(_team(volthare), _team(_foe()));
        _turn(0, REST);
        assertTrue(_has(2, 0, address(overclock)));
        mockOracle.setRNG(ZAPS_IF_IT_HITS);
        _turn(STAR_BLAST, HIT);
        int32 landed = _hp(1, 0);
        assertApproxEqAbs(landed, -150, 15);
        assertEq(_hp(0, 0), 0, "Zapped before it could hit");
        assertFalse(_has(2, 0, address(overclock)));

        _turn(STAR_BLAST, HIT);
        assertEq(_hp(1, 0), landed, "back to 60 accuracy");
        assertEq(_hp(0, 0), -5, "a miss never Zaps");

        mockOracle.setRNG(NEVER_ZAPS);
        _turn(STAR_BLAST, HIT);
        assertLt(_hp(1, 0), landed);
        assertEq(_hp(0, 0), -10);
    }

    function test_megaStarBlastIgnoresTheFoesOverclock() public {
        _begin(_team(_volthare()), _team(_volthare()));
        _turn(REST, DUAL_SHOCK);
        mockOracle.setRNG(ZAPS_IF_IT_HITS);
        _turn(STAR_BLAST, REST);
        assertEq(_hp(1, 0), 0);
        assertTrue(_has(2, 0, address(overclock)));
    }

    function test_roundTripSwitchesOutOnlyIfItHits() public {
        Mon memory immune = _foe();
        immune.stats.type1 = Type.Earth;
        _begin(_team(_volthare(), _volthare()), _team(_foe(), immune));
        _turn(ROUND_TRIP, 1, REST, 0);
        assertApproxEqAbs(_hp(1, 0), -30, 3);
        assertEq(_active(0), 1);
        _turn(ROUND_TRIP, 0, SWAP, 1);
        assertEq(_hp(1, 1), 0);
        assertEq(_active(0), 1);
    }
}
