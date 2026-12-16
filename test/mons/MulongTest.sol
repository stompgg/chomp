// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import "../../src/Constants.sol";
import "../../src/Enums.sol";
import "../../src/Structs.sol";

import {IEngine} from "../../src/IEngine.sol";
import {IRuleset} from "../../src/IRuleset.sol";
import {Storm} from "../../src/effects/battlefield/Storm.sol";
import {FrostbiteStatus} from "../../src/effects/status/FrostbiteStatus.sol";
import {IMoveSet} from "../../src/moves/IMoveSet.sol";

import {CloudStrike} from "../../src/mons/mulong/CloudStrike.sol";
import {KingsLeisure} from "../../src/mons/mulong/KingsLeisure.sol";
import {GrandRespite} from "../../src/mons/mulong/GrandRespite.sol";
import {SummonStorm} from "../../src/mons/mulong/SummonStorm.sol";

import {DoublesHelper} from "../abstract/DoublesHelper.sol";
import {targetBits} from "../abstract/SlotWire.sol";
import {CustomAttack} from "../mocks/CustomAttack.sol";

contract MulongTest is DoublesHelper {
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

    /// @dev Every combat stat 100; two move slots, the second empty (see `_withSecond`).
    function _mkMon(uint32 hp, uint32 speed, IMoveSet move0, address ability) internal pure returns (Mon memory) {
        MonStats memory stats = _stats(hp, speed);
        stats.attack = 100;
        stats.defense = 100;
        stats.specialAttack = 100;
        stats.specialDefense = 100;
        return _mon(stats, _moves(move0, IMoveSet(address(0))), uint256(uint160(ability)));
    }

    function _withSecond(Mon memory mon, IMoveSet move1) internal pure returns (Mon memory) {
        mon.moves[1] = uint256(uint160(address(move1)));
        return mon;
    }

    function _sideSalt() internal pure override returns (uint104) {
        return uint104(1);
    }

    function _rest() internal pure returns (uint256) {
        return _side(NO_OP_MOVE_INDEX, 0, NO_OP_MOVE_INDEX, 0);
    }

    function _stormIsUp() internal view returns (bool up) {
        (up,,) = engine.getEffectData(battleKey, 2, 2, address(storm));
    }

    /// Mulong leads side 0 slot 0 with `mulongMove` and the given ability; everyone else is inert.
    function _field(IMoveSet mulongMove, address ability) internal {
        Mon[] memory aTeam = new Mon[](3);
        aTeam[0] = _mkMon(2000, 100, mulongMove, ability);
        aTeam[1] = _mkMon(2000, 50, filler, address(0));
        aTeam[2] = _mkMon(2000, 40, filler, address(0));
        Mon[] memory bTeam = new Mon[](3);
        bTeam[0] = _mkMon(2000, 10, filler, address(0));
        bTeam[1] = _mkMon(2000, 8, filler, address(0));
        bTeam[2] = _mkMon(2000, 5, filler, address(0));
        _startDoubles(aTeam, bTeam);
        _turn0Leads();
    }

    // ---------------------------------------------------------------------
    // King's Leisure
    // ---------------------------------------------------------------------

    /// @dev The outgoing half is a flat ATK/SpATK debuff, applied once on the first entry.
    function test_kingsLeisure_appliesAttackDebuffOnFirstEntry() public {
        _field(filler, address(kingsLeisure));
        assertEq(engine.getMonStateForBattle(battleKey, 0, 0, MonStateIndexName.Attack), -50, "ATK halved");
        assertEq(engine.getMonStateForBattle(battleKey, 0, 0, MonStateIndexName.SpecialAttack), -50, "SpATK halved");
    }

    /// @dev The incoming half is a PreDamage hook. B0 hits Mulong for BP 40 into Def 100 = 40 raw,
    ///      halved to 20 while the window is up.
    function test_kingsLeisure_halvesIncomingDamage() public {
        _field(filler, address(kingsLeisure));
        engine.executeWithSlotMoves(battleKey, _rest(), _side(0, targetBits(A0), NO_OP_MOVE_INDEX, 0));
        assertEq(_hp(0, 0), -20, "incoming damage halved");
    }

    /// @dev Three active rounds, then both halves lapse together.
    function test_kingsLeisure_expiresAfterThreeActiveRounds() public {
        _field(filler, address(kingsLeisure));

        for (uint256 i; i < 3; i++) {
            engine.executeWithSlotMoves(battleKey, _rest(), _rest());
        }
        assertEq(
            engine.getMonStateForBattle(battleKey, 0, 0, MonStateIndexName.Attack), 0, "ATK debuff cleared at expiry"
        );
        (bool exists,,) = engine.getEffectData(battleKey, 0, 0, address(kingsLeisure));
        assertFalse(exists, "window closed");

        engine.executeWithSlotMoves(battleKey, _rest(), _side(0, targetBits(A0), NO_OP_MOVE_INDEX, 0));
        assertEq(_hp(0, 0), -40, "full damage once the window lapses");
    }

    /// @dev The countdown only advances on rounds Mulong is active, and the Perm debuff rides
    ///      through the bench rather than being dropped and re-applied. Turn 0 consumes the first
    ///      of the three, so leaving immediately after it banks the other two.
    function test_kingsLeisure_pausesWhileBenched() public {
        _field(filler, address(kingsLeisure));

        // Mulong is benched at every RoundEnd below, so none of these rounds tick the clock.
        engine.executeWithSlotMoves(battleKey, _side(SWITCH_MOVE_INDEX, 2, NO_OP_MOVE_INDEX, 0), _rest());
        engine.executeWithSlotMoves(battleKey, _rest(), _rest());
        engine.executeWithSlotMoves(battleKey, _rest(), _rest());
        assertEq(
            engine.getMonStateForBattle(battleKey, 0, 0, MonStateIndexName.Attack), -50, "Perm debuff survives benching"
        );

        // Back in with 2 rounds still banked: one more active round must not close the window.
        engine.executeWithSlotMoves(battleKey, _side(SWITCH_MOVE_INDEX, 0, NO_OP_MOVE_INDEX, 0), _rest());
        (bool exists,,) = engine.getEffectData(battleKey, 0, 0, address(kingsLeisure));
        assertTrue(exists, "clock paused on the bench, not burned");
        assertEq(engine.getMonStateForBattle(battleKey, 0, 0, MonStateIndexName.Attack), -50, "debuff still in force");
    }

    /// @dev Once spent, a later entry must not re-arm the window.
    function test_kingsLeisure_doesNotRearmAfterExpiry() public {
        _field(filler, address(kingsLeisure));
        for (uint256 i; i < 3; i++) {
            engine.executeWithSlotMoves(battleKey, _rest(), _rest());
        }

        engine.executeWithSlotMoves(battleKey, _side(SWITCH_MOVE_INDEX, 2, NO_OP_MOVE_INDEX, 0), _rest());
        engine.executeWithSlotMoves(battleKey, _side(SWITCH_MOVE_INDEX, 0, NO_OP_MOVE_INDEX, 0), _rest());

        (bool exists,,) = engine.getEffectData(battleKey, 0, 0, address(kingsLeisure));
        assertFalse(exists, "once per battle");
        assertEq(engine.getMonStateForBattle(battleKey, 0, 0, MonStateIndexName.Attack), 0, "no second debuff");
    }

    // ---------------------------------------------------------------------
    // Summon Storm
    // ---------------------------------------------------------------------

    /// @dev Ticks every active at end of round, the caster's own side included.
    function test_storm_damagesEveryActiveAtRoundEnd() public {
        _field(IMoveSet(address(summonStorm)), address(0));
        engine.executeWithSlotMoves(battleKey, _side(0, 0, NO_OP_MOVE_INDEX, 0), _rest());

        assertTrue(_stormIsUp(), "storm summoned");
        assertTrue(_hp(0, 0) < 0, "caster takes its own storm");
        assertTrue(_hp(0, 1) < 0, "ally hit");
        assertTrue(_hp(1, 0) < 0, "opposing slot 0 hit");
        assertTrue(_hp(1, 1) < 0, "opposing slot 1 hit");
    }

    /// @dev Runs its full duration and then lapses.
    function test_storm_expiresAfterDuration() public {
        _field(IMoveSet(address(summonStorm)), address(0));
        engine.executeWithSlotMoves(battleKey, _side(0, 0, NO_OP_MOVE_INDEX, 0), _rest());

        for (uint256 i; i < storm.DEFAULT_DURATION() - 1; i++) {
            assertTrue(_stormIsUp(), "storm still running");
            engine.executeWithSlotMoves(battleKey, _rest(), _rest());
        }
        assertFalse(_stormIsUp(), "storm expired");

        int32 settled = _hp(1, 0);
        engine.executeWithSlotMoves(battleKey, _rest(), _rest());
        assertEq(_hp(1, 0), settled, "no ticks after expiry");
    }

    /// @dev A recast refreshes the clock in place rather than stacking a second storm.
    function test_storm_recastRefreshesRatherThanStacking() public {
        _field(IMoveSet(address(summonStorm)), address(0));
        engine.executeWithSlotMoves(battleKey, _side(0, 0, NO_OP_MOVE_INDEX, 0), _rest());
        int32 afterOne = _hp(1, 0);

        engine.executeWithSlotMoves(battleKey, _side(0, 0, NO_OP_MOVE_INDEX, 0), _rest());
        int32 afterTwo = _hp(1, 0);
        assertEq(afterTwo - afterOne, afterOne, "one tick per round, not two");

        // Refreshed to full duration on the recast: still up a full duration later.
        for (uint256 i; i < storm.DEFAULT_DURATION() - 1; i++) {
            engine.executeWithSlotMoves(battleKey, _rest(), _rest());
        }
        assertFalse(_stormIsUp(), "expires a full duration after the recast");
    }

    /// @dev Damage scales off the latched caster's stats, so King's Leisure's debuff drags it down.
    function test_storm_scalesWithCastersDebuff() public {
        _field(IMoveSet(address(summonStorm)), address(0));
        engine.executeWithSlotMoves(battleKey, _side(0, 0, NO_OP_MOVE_INDEX, 0), _rest());
        int32 undebuffedTick = _hp(1, 0);

        _field(IMoveSet(address(summonStorm)), address(kingsLeisure));
        engine.executeWithSlotMoves(battleKey, _side(0, 0, NO_OP_MOVE_INDEX, 0), _rest());
        int32 debuffedTick = _hp(1, 0);

        assertTrue(debuffedTick > undebuffedTick, "halved SpATK weakens the storm");
    }

    /// @dev Singles has no slot-1 lanes, so the storm reaches exactly the two actives. Roster mon 0 is
    ///      the mon an unwritten activeMonExt would alias into those lanes: benched on side 0, active
    ///      on side 1, so one run covers both ways the alias leaks.
    function test_storm_singles_hitsOnlyTheTwoActives() public {
        Mon[] memory aTeam = new Mon[](3);
        aTeam[0] = _mkMon(2000, 50, filler, address(0));
        aTeam[1] = _mkMon(2000, 100, IMoveSet(address(summonStorm)), address(0));
        aTeam[2] = _mkMon(2000, 40, filler, address(0));
        Mon[] memory bTeam = new Mon[](3);
        bTeam[0] = _mkMon(2000, 10, filler, address(0));
        bTeam[1] = _mkMon(2000, 8, filler, address(0));
        bTeam[2] = _mkMon(2000, 5, filler, address(0));
        _startWithMode(aTeam, bTeam, IRuleset(address(0)), BATTLE_MODE_SINGLES);

        // Leads: A sends in mon 1, B keeps mon 0 on the field. Then A summons.
        engine.executeWithMoves(battleKey, SWITCH_MOVE_INDEX, 0, 1, SWITCH_MOVE_INDEX, 0, 0);
        engine.executeWithMoves(battleKey, 0, 0, 0, NO_OP_MOVE_INDEX, 0, 0);

        assertTrue(_stormIsUp(), "storm summoned");
        assertEq(_hp(0, 0), 0, "benched mon 0 is outside the storm");
        assertTrue(_hp(0, 1) < 0, "caster takes its own storm");
        assertTrue(_hp(1, 0) < 0, "opposing active hit");

        // Both are single ticks on identical mons, so only DEFAULT_VOL's +/-10% separates them —
        // a second tick from an aliased lane cannot hide inside this bound.
        assertLt(-_hp(1, 0), (-_hp(0, 1) * 3) / 2, "the active is hit once, not once per lane");
    }

    // ---------------------------------------------------------------------
    // Grand Respite
    // ---------------------------------------------------------------------

    /// @dev Arms silently, then detonates on the next rest — and the rest still regenerates stamina.
    function test_grandRespite_firesOnNextRest() public {
        _field(IMoveSet(address(grandRespite)), address(0));

        engine.executeWithSlotMoves(battleKey, _side(0, targetBits(B0), NO_OP_MOVE_INDEX, 0), _rest());
        assertEq(_hp(1, 0), 0, "arming does no damage");
        assertEq(_stamina(0, 0), -2, "arming costs 2 stamina");

        engine.executeWithSlotMoves(battleKey, _rest(), _rest());
        assertTrue(_hp(1, 0) < 0, "the rest detonated the strike");
        assertEq(_stamina(0, 0), -2, "the strike rides the rest for free");

        (bool exists,,) = engine.getEffectData(battleKey, 0, 0, address(grandRespite));
        assertFalse(exists, "one-shot");
    }

    /// @dev Slot-bound: a replacement occupying the marked slot eats the strike. B0 outspeeds Mulong
    ///      so its switch resolves first — rest and switch share SWITCH_PRIORITY, so speed decides.
    function test_grandRespite_followsTheLatchedSlot() public {
        Mon[] memory aTeam = new Mon[](3);
        aTeam[0] = _mkMon(2000, 100, IMoveSet(address(grandRespite)), address(0));
        aTeam[1] = _mkMon(2000, 50, filler, address(0));
        aTeam[2] = _mkMon(2000, 40, filler, address(0));
        Mon[] memory bTeam = new Mon[](3);
        bTeam[0] = _mkMon(2000, 200, filler, address(0));
        bTeam[1] = _mkMon(2000, 8, filler, address(0));
        bTeam[2] = _mkMon(2000, 5, filler, address(0));
        _startDoubles(aTeam, bTeam);
        _turn0Leads();

        engine.executeWithSlotMoves(battleKey, _side(0, targetBits(B0), NO_OP_MOVE_INDEX, 0), _rest());
        engine.executeWithSlotMoves(battleKey, _rest(), _side(SWITCH_MOVE_INDEX, 2, NO_OP_MOVE_INDEX, 0));

        assertEq(_hp(1, 0), 0, "the mon that left is untouched");
        assertTrue(_hp(1, 2) < 0, "the replacement in the marked slot takes it");
    }

    // ---------------------------------------------------------------------
    // Cloud Strike
    // ---------------------------------------------------------------------

    /// @dev Storm raises Cloud Strike's power.
    function test_cloudStrike_strongerUnderStorm() public {
        _field(IMoveSet(address(cloudStrike)), address(0));
        engine.executeWithSlotMoves(battleKey, _side(0, targetBits(B0), NO_OP_MOVE_INDEX, 0), _rest());
        int32 plain = _hp(1, 0);
        assertTrue(plain < 0, "hit landed");

        // Same field, but with a storm up before the strike.
        Mon[] memory aTeam = new Mon[](3);
        aTeam[0] = _withSecond(_mkMon(2000, 100, IMoveSet(address(summonStorm)), address(0)), cloudStrike);
        aTeam[0].stats.stamina = 6; // Summon Storm + Cloud Strike, with no regen in this ruleset
        aTeam[1] = _mkMon(2000, 50, filler, address(0));
        aTeam[2] = _mkMon(2000, 40, filler, address(0));
        Mon[] memory bTeam = new Mon[](3);
        bTeam[0] = _mkMon(2000, 10, filler, address(0));
        bTeam[1] = _mkMon(2000, 8, filler, address(0));
        bTeam[2] = _mkMon(2000, 5, filler, address(0));
        _startDoubles(aTeam, bTeam);
        _turn0Leads();

        engine.executeWithSlotMoves(battleKey, _side(0, 0, NO_OP_MOVE_INDEX, 0), _rest());
        int32 beforeStrike = _hp(1, 0);
        int32 stormTick = -beforeStrike;
        engine.executeWithSlotMoves(battleKey, _side(1, targetBits(B0), NO_OP_MOVE_INDEX, 0), _rest());
        int32 stormedStrike = beforeStrike - _hp(1, 0) - stormTick;

        assertTrue(_stormIsUp(), "storm active for the strike");
        assertTrue(stormedStrike > -plain, "storm-boosted Cloud Strike hits harder");
    }

    function test_cloudStrike_basePowerReflectsStorm() public {
        _field(IMoveSet(address(cloudStrike)), address(0));
        MoveMeta memory meta = cloudStrike.getMeta(IEngine(address(engine)), battleKey, 0, 0);
        assertEq(meta.basePower, cloudStrike.BASE_POWER(), "no storm");
    }
}
