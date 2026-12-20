// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {MonStateIndexName, Type} from "../../src/Enums.sol";
import {Mon} from "../../src/Structs.sol";
import {BlessedStatus} from "../../src/effects/status/BlessedStatus.sol";
import {ChainExpansion} from "../../src/mons/inutia/ChainExpansion.sol";
import {Initialize} from "../../src/mons/inutia/Initialize.sol";
import {Interweaving} from "../../src/mons/inutia/Interweaving.sol";
import {Sanctify} from "../../src/mons/inutia/Sanctify.sol";
import {TypeCalculator} from "../../src/types/TypeCalculator.sol";

import {MonTestHelper} from "../abstract/MonTestHelper.sol";

contract InutiaTest is MonTestHelper {
    function setUp() public {
        _setUpSingles();
    }

    function test_sanctifyBlessesTheChosenMate() public {
        address blessed = address(new BlessedStatus());
        Mon memory mon = _mon(160, 10, _moves(address(new Sanctify(BlessedStatus(blessed))), _attack(50)));
        _begin(_team(mon, mon), _team(mon));
        _turn(SWAP, 1, 1, 0);
        _turn(SWAP, 0, REST, 0);
        _turn(0, 1, REST, 0);
        assertTrue(_has(0, 1, blessed));
        assertFalse(_has(0, 0, blessed));
        assertEq(_hp(0, 1), -50);
        _turn(SWAP, 1, 1, 0);
        assertEq(_hp(0, 1), -40, "absorbs the hit, then heals 160 / 16");
    }

    function test_interweavingDebuffsOnEntryAndOnExit() public {
        Mon memory plain = _mon(1000, 100, new uint256[](0));
        Mon memory inutia = _mon(1000, 100, new uint256[](0));
        inutia.ability = _word(address(new Interweaving()));
        _begin(_team(inutia, plain), _team(plain));
        assertEq(_state(1, 0, MonStateIndexName.Attack), -15);
        assertEq(_state(1, 0, MonStateIndexName.SpecialAttack), 0);
        _turn(SWAP, 1, REST, 0);
        assertEq(_state(1, 0, MonStateIndexName.Attack), -15);
        assertEq(_state(1, 0, MonStateIndexName.SpecialAttack), -15);
        _turn(SWAP, 0, REST, 0);
        _turn(SWAP, 1, REST, 0);
        assertEq(_state(1, 0, MonStateIndexName.SpecialAttack), -28, "one more per exit: 0.85 squared");
    }

    function _assertBoosted(uint256 mon, int32 boost) internal view {
        assertEq(_state(0, mon, MonStateIndexName.Attack), boost);
        assertEq(_state(0, mon, MonStateIndexName.SpecialAttack), boost);
    }

    function test_initializeOncePerSwitchInAndPassesToTheNextMon() public {
        Mon memory mon = _mon(1000, 100, _moves(address(new Initialize())));
        _begin(_team(mon, mon), _team(mon, mon));
        _turn(0, REST);
        _assertBoosted(0, 50);
        _turn(REST, 0, SWAP, 1);
        assertEq(_state(1, 1, MonStateIndexName.Attack), 0, "not for the opponent's entrant");
        _turn(0, REST);
        _assertBoosted(0, 50);
        _turn(SWAP, 1, REST, 0);
        _assertBoosted(0, 0);
        _assertBoosted(1, 50);
        _turn(SWAP, 0, REST, 0);
        _assertBoosted(0, 0);
        _turn(0, REST);
        _assertBoosted(0, 50);
    }

    // ---- Chain Expansion ----

    function _chainMon(address chain, Type type1, Type type2) internal returns (Mon memory mon) {
        mon = _mon(1600, 10, _moves(chain, _attack(250)));
        (mon.stats.type1, mon.stats.type2) = (type1, type2);
    }

    function test_chainExpansionHurtsFourEnemyEntrantsByType() public {
        address chain = address(new ChainExpansion(new TypeCalculator()));
        Mon[] memory team = new Mon[](4);
        team[0] = _chainMon(chain, Type.Metal, Type.None);
        team[1] = _chainMon(chain, Type.Nature, Type.None);
        team[2] = _chainMon(chain, Type.Yang, Type.None);
        team[3] = _chainMon(chain, Type.Nature, Type.Yang);
        _begin(team, team);
        _turn(0, REST);
        _turn(0, REST); // ignored
        int32[4] memory damage = [int32(200), 100, 400, 200];
        for (uint16 i = 1; i < 5; ++i) {
            assertTrue(_has(2, 0, chain));
            _turn(REST, 0, SWAP, i % 4);
            assertEq(_hp(1, i % 4), -damage[i % 4]);
        }
        assertFalse(_has(2, 0, chain), "out of charges");
    }

    function test_chainExpansionHealsFriendlyEntrants() public {
        address chain = address(new ChainExpansion(new TypeCalculator()));
        Mon memory mon = _chainMon(chain, Type.Yin, Type.None);
        _begin(_team(mon, mon), _team(mon));
        _turn(0, 1);
        assertEq(_hp(0, 0), -250);
        int32[2] memory left = [int32(-50), 0];
        for (uint256 i; i < 2; ++i) {
            _turn(SWAP, 1, REST, 0);
            assertEq(_hp(0, 1), 0);
            _turn(SWAP, 0, REST, 0);
            assertEq(_hp(0, 0), left[i], "an eighth, never past full");
        }
    }
}
