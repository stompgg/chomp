// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {MonStateIndexName, Type} from "../../src/Enums.sol";
import {EffectInstance, Mon} from "../../src/Structs.sol";
import {IEffect} from "../../src/effects/IEffect.sol";
import {BurnStatus} from "../../src/effects/status/BurnStatus.sol";
import {FrostbiteStatus} from "../../src/effects/status/FrostbiteStatus.sol";
import {ZapStatus} from "../../src/effects/status/ZapStatus.sol";
import {Adaptor} from "../../src/mons/nirvamma/Adaptor.sol";
import {Chronoffense} from "../../src/mons/nirvamma/Chronoffense.sol";
import {Equilibrium} from "../../src/mons/nirvamma/Equilibrium.sol";
import {HardReset} from "../../src/mons/nirvamma/HardReset.sol";
import {ModalBolt} from "../../src/mons/nirvamma/ModalBolt.sol";

import {MonTestHelper} from "../abstract/MonTestHelper.sol";
import {AfterDamageReboundEffect} from "../mocks/AfterDamageReboundEffect.sol";
import {EffectAbility} from "../mocks/EffectAbility.sol";

contract NirvammaTest is MonTestHelper {
    function setUp() public {
        _setUpSingles();
    }

    // ---- Hard Reset ----

    function _beginHardReset() internal returns (address hardReset) {
        hardReset = address(new HardReset());
        Mon memory mon = _mon(160, 10, _moves(hardReset, _attack(15)));
        Mon memory faster = _mon(160, 10, mon.moves);
        faster.stats.speed = 20;
        _begin(_team(faster, faster), _team(mon, mon));
    }

    function test_hardResetRestoresTheFirstMateToRest() public {
        _beginHardReset();
        _turn(0, 1);
        _turn(1, 1);
        assertEq(_stamina(0, 0), -3);
        _turn(REST, 0, SWAP, 1);
        assertEq(_stamina(0, 0), -1, "+2");
        assertEq(_hp(0, 0), -10, "-30, then 160 / 8");
        assertEq(_active(0), 1, "swapped out");

        _beginHardReset();
        _turn(0, 1);
        _turn(SWAP, 1, 1, 0);
        _turn(1, 0, SWAP, 1);
        _turn(REST, 0, SWAP, 0);
        assertEq(_stamina(0, 1), 0, "only 1 was missing");
        assertEq(_hp(0, 1), 0, "only 15 was missing");
        assertEq(_active(0), 0);
    }

    function test_hardResetPunishesTheFirstOpponentToRestThenEnds() public {
        address hardReset = _beginHardReset();
        _turn(0, 1);
        _turn(1, REST);
        assertEq(_stamina(1, 0), -2, "-1 from its hit, -1 from the reset");
        assertEq(_hp(1, 0), -35, "a hit of 15, then 160 / 8");
        assertEq(_active(1), 1, "swapped out");

        _turn(1, REST);
        assertEq(_hp(1, 1), -15, "once per side");
        assertEq(_active(1), 1);
        assertTrue(_has(2, 0, hardReset), "still waiting for its own side");
        _turn(REST, 1);
        assertEq(_active(0), 1);
        assertFalse(_has(2, 0, hardReset));
    }

    function test_hardResetIsOnePerCaster() public {
        _beginHardReset();
        _turn(0, 0);
        (EffectInstance[] memory resets,) = engine.getEffects(battleKey, 2, 0);
        assertEq(resets.length, 2);
        _turn(0, 1);
        (resets,) = engine.getEffects(battleKey, 2, 0);
        assertEq(resets.length, 2, "casting again adds nothing");
    }

    // ---- Chronoffense ----

    function test_chronoffenseArmsThenHitsByTimeSquared() public {
        Mon memory nirvamma = _mon(5000, 100, _moves(address(new Chronoffense())));
        nirvamma.stats.specialAttack = 10; // the hit is Physical
        _begin(_team(nirvamma, nirvamma), _team(nirvamma));
        _turn(0, REST);
        assertEq(_hp(1, 0), 0);
        assertEq(_state(0, 0, MonStateIndexName.Defense), 25);
        assertEq(_state(0, 0, MonStateIndexName.SpecialDefense), 25);

        _turn(SWAP, 1, REST, 0);
        _turn(SWAP, 0, REST, 0);
        _turn(0, REST);
        int32 hit = _hp(1, 0);
        assertApproxEqRel(hit, -180, 0.1e18, "20 * 3 * 3, kept through a switch");

        _turn(0, REST);
        assertEq(_hp(1, 0), hit, "arms again");
        for (uint256 i; i < 7; ++i) {
            _turn(REST, REST);
        }
        _turn(0, REST);
        assertApproxEqRel(_hp(1, 0) - hit, -999, 0.1e18, "capped below 20 * 8 * 8");
    }

    // ---- Modal Bolt ----

    /// @dev Nirvamma acts second, so a Zap is still there after the turn.
    function _beginModalBolt(IEffect[3] memory statuses) internal returns (ModalBolt bolt) {
        bolt = new ModalBolt(statuses[0], statuses[1], statuses[2]);
        Mon memory nirvamma = _mon(1000, 100, _moves(address(bolt)));
        nirvamma.stats.stamina = 12;
        nirvamma.stats.specialAttack = 10; // the hit is Physical
        Mon memory target = _mon(1000, 100, nirvamma.moves);
        target.stats.speed = 200;
        (target.stats.type1, target.stats.type2) = (Type.Nature, Type.Ice); // 4x, 2x and 0.5x
        _begin(_team(nirvamma), _team(target));
    }

    function test_modalBoltInflictsTheChosenStatus() public {
        IEffect[3] memory statuses = [IEffect(new BurnStatus()), new FrostbiteStatus(), new ZapStatus()];
        mockOracle.setRNG(2); // the status lands
        for (uint16 mode; mode < 3; ++mode) {
            _beginModalBolt(statuses);
            _turn(0, mode, REST, 0);
            for (uint256 i; i < 3; ++i) {
                assertEq(_has(1, 0, address(statuses[i])), i == mode);
            }
        }
    }

    function test_modalBoltSpendsEachModeOnce() public {
        ModalBolt bolt = _beginModalBolt([IEffect(new BurnStatus()), new FrostbiteStatus(), new ZapStatus()]);
        mockOracle.setRNG(1); // no status
        uint16[3] memory picks = [0, 0, 99]; // a spent or invalid pick falls back to the lowest mode left
        int32[3] memory damage = [int32(-360), -180, -45]; // Fire, Ice, Lightning
        for (uint256 i; i < 3; ++i) {
            int32 before = _hp(1, 0);
            _turn(0, picks[i], REST, 0);
            assertApproxEqRel(_hp(1, 0) - before, damage[i], 0.1e18);
            assertEq(bolt.getUsedModes(engine, battleKey, 0, 0), (2 << i) - 1);
        }
        int32 spent = _hp(1, 0);
        _turn(0, 1, REST, 0);
        assertEq(_hp(1, 0), spent, "nothing left");
    }

    // ---- Adaptor ----

    function test_adaptorHalvesTheFirstSourceForTheWholeBattle() public {
        Mon memory nirvamma = _mon(1000, 10, _moves(_attack(0)));
        nirvamma.ability = _word(address(new Adaptor()));
        _begin(_team(nirvamma, nirvamma), _team(_mon(1000, 10, _moves(_attack(50), _attack(60)))));
        _turn(REST, 0);
        assertEq(_hp(0, 0), -50);
        _turn(REST, 1);
        assertEq(_hp(0, 0), -110, "another source in full");
        _turn(REST, 0);
        assertEq(_hp(0, 0), -135);
        _turn(SWAP, 1, REST, 0);
        _turn(SWAP, 0, REST, 0);
        _turn(REST, 1);
        _turn(REST, 0);
        assertEq(_hp(0, 0), -220, "the same source and no second copy after re-entering");
    }

    // ---- Equilibrium ----

    function test_equilibriumAveragesHpPercentagesWithoutDealingDamage() public {
        Mon memory nirvamma = _mon(1000, 10, _moves(address(new Equilibrium())));
        Mon memory rebounder = _mon(2000, 10, _moves(_attack(400)));
        rebounder.ability = _word(address(new EffectAbility(new AfterDamageReboundEffect()))); // heals any damage
        _begin(_team(nirvamma), _team(rebounder));
        _turn(REST, 0);
        _turn(0, REST);
        assertEq(_hp(0, 0), -200, "60% and 100% meet at 80%");
        assertEq(_hp(1, 0), -400);
    }

    function test_equilibriumNeverKOs() public {
        Mon[] memory team = _team(_mon(2000, 10, _moves(address(new Equilibrium()), _attack(1999))));
        _begin(team, team);
        _turn(1, 1);
        _turn(0, REST);
        assertEq(_hp(0, 0), -1999);
        assertEq(_hp(1, 0), -1999);
    }
}
