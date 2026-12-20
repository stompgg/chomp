// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {MonStateIndexName} from "../../src/Enums.sol";
import {Mon} from "../../src/Structs.sol";
import {BubbleBop} from "../../src/mons/ekineki/BubbleBop.sol";
import {NineNineNine} from "../../src/mons/ekineki/NineNineNine.sol";
import {Overflow} from "../../src/mons/ekineki/Overflow.sol";
import {SaviorComplex} from "../../src/mons/ekineki/SaviorComplex.sol";
import {SneakAttack} from "../../src/mons/ekineki/SneakAttack.sol";

import {MonTestHelper} from "../abstract/MonTestHelper.sol";

contract EkinekiTest is MonTestHelper {
    uint8 constant BUBBLE = 0;
    uint8 constant OVERFLOW = 1;
    uint8 constant SNEAK = 2;
    uint8 constant NINE = 3;

    Mon ekineki;

    function setUp() public {
        _setUpSingles();
        ekineki = _mon(
            1000,
            100,
            _moves(
                address(new BubbleBop(typeCalc)),
                address(new Overflow(typeCalc)),
                address(new SneakAttack(typeCalc)),
                address(new NineNineNine())
            )
        );
        ekineki.ability = _word(address(new SaviorComplex()));
    }

    /// @dev Plays `first`, `second` and `move` on consecutive turns; returns what `move` deals.
    function _damage(uint8 first, uint8 second, uint8 move) internal returns (int32) {
        _begin(_team(ekineki), _team(ekineki));
        _turn(first, REST);
        _turn(second, REST);
        _turn(move, REST);
        return -_hp(1, 0);
    }

    function test_nineNineNineCritsWithEveryMoveNextTurnOnly() public {
        mockOracle.setRNG(2); // every hit crits at 90% and none at the default rate
        uint8[3] memory moves = [BUBBLE, OVERFLOW, SNEAK];
        int32[3] memory power = [int32(100), 90, 70]; // Bubble Bop is two hits of 50
        for (uint256 i; i < 3; ++i) {
            int32 plain = _damage(REST, REST, moves[i]);
            assertApproxEqAbs(plain, power[i], uint32(power[i]) / 10, "no crit");
            assertApproxEqAbs(_damage(REST, NINE, moves[i]), plain * 3 / 2, 1, "crit");
            assertEq(_damage(NINE, REST, moves[i]), plain, "too late");
        }
    }

    function test_sneakAttackHitsTheBenchOncePerSwitchIn() public {
        _begin(_team(ekineki, ekineki), _team(ekineki, ekineki));
        _turn(SNEAK, 1, REST, 0);
        int32 hit = _hp(1, 1);
        assertLt(hit, 0);
        assertEq(_hp(1, 0), 0);
        _turn(SNEAK, 1, REST, 0);
        assertEq(_hp(1, 1), hit, "used up");
        _turn(SWAP, 1, REST, 0);
        _turn(SWAP, 0, REST, 0);
        _turn(SNEAK, 1, REST, 0);
        assertEq(_hp(1, 1), hit * 2);
    }

    // ---- Savior Complex ----

    /// @dev Alice's `team` against a mon whose only move KOs a frail one.
    function _beginWithKiller(Mon[] memory team) internal {
        _begin(team, _team(_mon(1000, 100, _moves(_attack(100)))));
    }

    function _frail() internal pure returns (Mon memory) {
        return _mon(1, 100, new uint256[](0));
    }

    function test_saviorComplexGrowsWithKOs() public {
        int32[4] memory boost = [int32(0), 15, 25, 30];
        Mon[] memory team = new Mon[](4);
        (team[0], team[1], team[2], team[3]) = (_frail(), _frail(), _frail(), ekineki);
        for (uint16 kos; kos < 4; ++kos) {
            _beginWithKiller(team);
            for (uint16 i; i < kos; ++i) {
                _turn(REST, 0);
                _replace(0, i + 1 < kos ? i + 1 : 3);
            }
            if (kos == 0) {
                _turn(SWAP, 3, REST, 0);
            }
            assertEq(_state(0, 3, MonStateIndexName.SpecialAttack), boost[kos]);
        }
    }

    function test_saviorComplexTriggersOncePerGame() public {
        Mon[] memory team = new Mon[](3);
        (team[0], team[1], team[2]) = (ekineki, _frail(), _frail());
        _beginWithKiller(team);
        _turn(SWAP, 1, 0, 0);
        _replace(0, 0);
        assertEq(_state(0, 0, MonStateIndexName.SpecialAttack), 15, "entering with no KOs didn't use it up");
        _turn(SWAP, 2, 0, 0);
        _replace(0, 0);
        assertEq(_state(0, 0, MonStateIndexName.SpecialAttack), 0);
    }
}
