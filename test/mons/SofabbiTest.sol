// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import "../../src/Constants.sol";
import "../../src/Structs.sol";
import {Test} from "forge-std/Test.sol";

import {Engine} from "../../src/Engine.sol";
import {MonStateIndexName, MoveClass, Type} from "../../src/Enums.sol";
import {IEngine} from "../../src/IEngine.sol";
import {DefaultCommitManager} from "../../src/commit-manager/DefaultCommitManager.sol";
import {IEffect} from "../../src/effects/IEffect.sol";
import {StandardAttack} from "../../src/moves/StandardAttack.sol";
import {StandardAttackFactory} from "../../src/moves/StandardAttackFactory.sol";
import {ATTACK_PARAMS} from "../../src/moves/StandardAttackStructs.sol";
import {TypeCalculator} from "../../src/types/TypeCalculator.sol";
import {MockRandomnessOracle} from "../mocks/MockRandomnessOracle.sol";
import {TestTeamRegistry} from "../mocks/TestTeamRegistry.sol";
import {TestTypeCalculator} from "../mocks/TestTypeCalculator.sol";

import {BattleHelper} from "../abstract/BattleHelper.sol";

import {DefaultMatchmaker} from "../../src/matchmaker/DefaultMatchmaker.sol";
import {AllIn} from "../../src/mons/sofabbi/AllIn.sol";
import {CarrotHarvest} from "../../src/mons/sofabbi/CarrotHarvest.sol";
import {Gachachacha} from "../../src/mons/sofabbi/Gachachacha.sol";
import {GuestFeature} from "../../src/mons/sofabbi/GuestFeature.sol";
import {SnackBreak} from "../../src/mons/sofabbi/SnackBreak.sol";

contract SofabbiTest is Test, BattleHelper {
    Engine engine;
    DefaultCommitManager commitManager;
    TestTypeCalculator typeCalc;
    MockRandomnessOracle mockOracle;
    TestTeamRegistry defaultRegistry;
    CarrotHarvest carrotHarvest;
    DefaultMatchmaker matchmaker;

    function setUp() public {
        typeCalc = new TestTypeCalculator();
        mockOracle = new MockRandomnessOracle();
        defaultRegistry = new TestTeamRegistry();
        engine = new Engine(GAME_MONS_PER_TEAM, GAME_MOVES_PER_MON);
        commitManager = new DefaultCommitManager(IEngine(address(engine)));

        // Initialize the CarrotHarvest ability
        carrotHarvest = new CarrotHarvest();
        matchmaker = new DefaultMatchmaker(engine);
    }

    function test_carrotHarvestAppliesOnSwitchIn() public {
        // Create move arrays
        uint256[] memory moves = new uint256[](0);

        // Create a mon with CarrotHarvest ability
        Mon memory sofabbiMon = Mon({
            stats: MonStats({
                hp: 10,
                stamina: 5,
                speed: 5,
                attack: 5,
                defense: 5,
                specialAttack: 5,
                specialDefense: 5,
                type1: Type.Nature,
                type2: Type.None,
                critBonus: 0
            }),
            moves: moves,
            ability: uint160(address(carrotHarvest))
        });

        // Create a second mon without the ability
        Mon memory regularMon = Mon({
            stats: MonStats({
                hp: 10,
                stamina: 5,
                speed: 5,
                attack: 5,
                defense: 5,
                specialAttack: 5,
                specialDefense: 5,
                type1: Type.Liquid,
                type2: Type.None,
                critBonus: 0
            }),
            moves: moves,
            ability: 0
        });

        // Create teams with two mons each
        Mon[] memory aliceTeam = new Mon[](2);
        aliceTeam[0] = sofabbiMon;
        aliceTeam[1] = regularMon;

        Mon[] memory bobTeam = new Mon[](2);
        bobTeam[0] = regularMon;
        bobTeam[1] = regularMon;

        // Register teams
        defaultRegistry.setTeam(BattleHelper.ALICE, aliceTeam);
        defaultRegistry.setTeam(BattleHelper.BOB, bobTeam);

        // Start a battle
        bytes32 battleKey = _startBattle(engine, mockOracle, defaultRegistry, matchmaker, address(commitManager));

        // First move: Both players select their first mon (index 0)
        _commitRevealExecuteForAliceAndBob(
            engine, commitManager, battleKey, SWITCH_MOVE_INDEX, SWITCH_MOVE_INDEX, uint16(0), uint16(0)
        );

        // Verify that the CarrotHarvest effect was applied to Alice's mon
        (EffectInstance[] memory carrotEffects,) = engine.getEffects(battleKey, 0, 0);
        assertEq(carrotEffects.length, 1);

        // Now have Alice switch to her second mon
        _commitRevealExecuteForAliceAndBob(
            engine, commitManager, battleKey, SWITCH_MOVE_INDEX, NO_OP_MOVE_INDEX, uint16(1), 0
        );

        // Now have Alice switch back to her first mon
        _commitRevealExecuteForAliceAndBob(
            engine, commitManager, battleKey, SWITCH_MOVE_INDEX, NO_OP_MOVE_INDEX, uint16(0), 0
        );

        // Verify that the CarrotHarvest effect is still only applied once
        // (should still have only one targeted effect)
        (EffectInstance[] memory effects,) = engine.getEffects(battleKey, 0, 0);
        assertEq(effects.length, 1);
        assertEq(address(effects[0].effect), address(carrotHarvest));
    }

    function test_carrotHarvestTriggersAtEndOfRoundWhenRNGReturnsTrue() public {
        // Create move arrays
        uint256[] memory moves = new uint256[](0);

        // Create a mon with CarrotHarvest ability
        Mon memory sofabbiMon = Mon({
            stats: MonStats({
                hp: 10,
                stamina: 5,
                speed: 5,
                attack: 5,
                defense: 5,
                specialAttack: 5,
                specialDefense: 5,
                type1: Type.Nature,
                type2: Type.None,
                critBonus: 0
            }),
            moves: moves,
            ability: uint160(address(carrotHarvest))
        });
        Mon memory regularMon = Mon({
            stats: MonStats({
                hp: 10,
                stamina: 5,
                speed: 5,
                attack: 5,
                defense: 5,
                specialAttack: 5,
                specialDefense: 5,
                type1: Type.Liquid,
                type2: Type.None,
                critBonus: 0
            }),
            moves: moves,
            ability: 0
        });

        // Set up teams
        Mon[] memory team = new Mon[](2);
        team[0] = sofabbiMon;
        team[1] = regularMon;

        defaultRegistry.setTeam(ALICE, team);
        defaultRegistry.setTeam(BOB, team);

        // Start battle
        bytes32 battleKey = _startBattle(engine, mockOracle, defaultRegistry, matchmaker, address(commitManager));

        // CarrotHarvest folds the owner (player, mon) identity into the regen roll, so seeds are
        // precomputed for the per-owner outcome: 4 = both mons regen, 2 = neither regens.
        mockOracle.setRNG(4);

        // First move: Both players select their first mon (index 0)
        _commitRevealExecuteForAliceAndBob(
            engine, commitManager, battleKey, SWITCH_MOVE_INDEX, SWITCH_MOVE_INDEX, uint16(0), uint16(0)
        );

        // Verify that staminaDelta is 1 for both mons
        assertEq(engine.getMonStateForBattle(battleKey, 0, 0, MonStateIndexName.Stamina), 1);
        assertEq(engine.getMonStateForBattle(battleKey, 1, 0, MonStateIndexName.Stamina), 1);

        // Neither mon regens
        mockOracle.setRNG(2);

        // Alice and Bob both do nothing
        _commitRevealExecuteForAliceAndBob(engine, commitManager, battleKey, NO_OP_MOVE_INDEX, NO_OP_MOVE_INDEX, 0, 0);

        // Verify that staminaDelta is still 1 for both mons
        assertEq(engine.getMonStateForBattle(battleKey, 0, 0, MonStateIndexName.Stamina), 1);
        assertEq(engine.getMonStateForBattle(battleKey, 1, 0, MonStateIndexName.Stamina), 1);
    }

    function test_guestFeature() public {
        TypeCalculator calc = new TypeCalculator();

        GuestFeature gf = new GuestFeature(calc);
        uint256[] memory moves = new uint256[](1);
        moves[0] = uint256(uint160(address(gf)));

        /**
         *     Air (defender)
         *     Ice (2x)
         *     Earth (0x)
         *     Nature (1/2x)
         */

        Mon memory airMon = Mon({
            stats: MonStats({
                hp: 1000,
                stamina: 100,
                speed: 5,
                attack: 5,
                defense: 5,
                specialAttack: 5,
                specialDefense: 5,
                type1: Type.Air,
                type2: Type.None,
                critBonus: 0
            }),
            moves: moves,
            ability: 0
        });
        Mon memory iceMon = Mon({
            stats: MonStats({
                hp: 1000,
                stamina: 5,
                speed: 5,
                attack: 5,
                defense: 5,
                specialAttack: 5,
                specialDefense: 5,
                type1: Type.Ice,
                type2: Type.None,
                critBonus: 0
            }),
            moves: moves,
            ability: 0
        });
        Mon memory earthMon = Mon({
            stats: MonStats({
                hp: 1000,
                stamina: 5,
                speed: 5,
                attack: 5,
                defense: 5,
                specialAttack: 5,
                specialDefense: 5,
                type1: Type.Earth,
                type2: Type.None,
                critBonus: 0
            }),
            moves: moves,
            ability: 0
        });
        Mon memory natureMon = Mon({
            stats: MonStats({
                hp: 1000,
                stamina: 5,
                speed: 5,
                attack: 5,
                defense: 5,
                specialAttack: 5,
                specialDefense: 5,
                type1: Type.Nature,
                type2: Type.None,
                critBonus: 0
            }),
            moves: moves,
            ability: 0
        });

        Mon[] memory team = new Mon[](4);
        team[0] = airMon;
        team[1] = iceMon;
        team[2] = earthMon;
        team[3] = natureMon;

        defaultRegistry.setTeam(ALICE, team);
        defaultRegistry.setTeam(BOB, team);

        bytes32 battleKey = _startBattle(engine, mockOracle, defaultRegistry, matchmaker, address(commitManager));

        // First move: Both players select their first mon (index 0, the Air mon)
        _commitRevealExecuteForAliceAndBob(
            engine, commitManager, battleKey, SWITCH_MOVE_INDEX, SWITCH_MOVE_INDEX, uint16(0), uint16(0)
        );

        // Damage is returned in negative, so that's why there are some weird sign cancellations below

        // Alice uses Guest Feature targeting mon index 1, it should deal 2x damage
        _commitRevealExecuteForAliceAndBob(engine, commitManager, battleKey, 0, NO_OP_MOVE_INDEX, uint16(1), uint16(0));
        int32 bobDmg = engine.getMonStateForBattle(battleKey, 1, 0, MonStateIndexName.Hp);
        assertApproxEqRel(-1 * bobDmg, int32(2 * gf.BASE_POWER()), 2e17);

        // Alice uses Guest Feature targeting mon index 2, it should deal 0 damage
        _commitRevealExecuteForAliceAndBob(engine, commitManager, battleKey, 0, NO_OP_MOVE_INDEX, uint16(2), uint16(0));
        int32 newBobDmg = engine.getMonStateForBattle(battleKey, 1, 0, MonStateIndexName.Hp);
        assertEq(newBobDmg, bobDmg, "No damage");

        // Alice uses Guest Feature targeting mon index 3, it should deal 1/2 damage
        _commitRevealExecuteForAliceAndBob(engine, commitManager, battleKey, 0, NO_OP_MOVE_INDEX, uint16(3), uint16(0));
        newBobDmg = engine.getMonStateForBattle(battleKey, 1, 0, MonStateIndexName.Hp);
        bobDmg = bobDmg - newBobDmg;
        assertApproxEqRel(bobDmg, int32(gf.BASE_POWER() / 2), 2e17);
    }

    function test_snackBreak() public {
        StandardAttackFactory attackFactory = new StandardAttackFactory(typeCalc);
        SnackBreak sb = new SnackBreak();
        StandardAttack bigAttack = attackFactory.createAttack(
            ATTACK_PARAMS({
                BASE_POWER: 127,
                STAMINA_COST: 1,
                ACCURACY: 100,
                PRIORITY: 0,
                MOVE_TYPE: Type.Liquid,
                EFFECT_ACCURACY: 0,
                MOVE_CLASS: MoveClass.Physical,
                CRIT_RATE: 0,
                VOLATILITY: 0,
                NAME: "foo",
                EFFECT: IEffect(address(0))
            })
        );
        uint256[] memory moves = new uint256[](2);
        moves[0] = uint256(uint160(address(sb)));
        moves[1] = uint256(uint160(address(bigAttack)));
        Mon memory chunkyMon = Mon({
            stats: MonStats({
                hp: 128,
                stamina: 10,
                speed: 5,
                attack: 5,
                defense: 5,
                specialAttack: 5,
                specialDefense: 5,
                // Use Type.Liquid so Liquid attacker → 1x effectiveness in TypeCalcLib
                // (Nature defender would give 0.5x, halving the bigAttack damage).
                type1: Type.Liquid,
                type2: Type.None,
                critBonus: 0
            }),
            moves: moves,
            ability: 0
        });

        Mon[] memory team = new Mon[](1);
        team[0] = chunkyMon;

        defaultRegistry.setTeam(ALICE, team);
        defaultRegistry.setTeam(BOB, team);

        bytes32 battleKey = _startBattle(engine, mockOracle, defaultRegistry, matchmaker, address(commitManager));

        // Both players send in mon index 0
        _commitRevealExecuteForAliceAndBob(
            engine, commitManager, battleKey, SWITCH_MOVE_INDEX, SWITCH_MOVE_INDEX, uint16(0), uint16(0)
        );

        // Alice uses nothing, Bob uses move index 1, puts Alice at 1 HP
        _commitRevealExecuteForAliceAndBob(engine, commitManager, battleKey, NO_OP_MOVE_INDEX, 1, 0, 0);

        int32 hpBefore = engine.getMonStateForBattle(battleKey, 0, 0, MonStateIndexName.Hp);

        // Alice uses Snack Break, Bob does nothing
        _commitRevealExecuteForAliceAndBob(engine, commitManager, battleKey, 0, NO_OP_MOVE_INDEX, 0, 0);

        int32 hpAfter = engine.getMonStateForBattle(battleKey, 0, 0, MonStateIndexName.Hp);

        assertEq(hpAfter - hpBefore, 64, "Healing worked");

        // Alice uses Snack Break, Bob does nothing
        _commitRevealExecuteForAliceAndBob(engine, commitManager, battleKey, 0, NO_OP_MOVE_INDEX, 0, 0);

        int32 hpAfter2 = engine.getMonStateForBattle(battleKey, 0, 0, MonStateIndexName.Hp);

        assertEq(hpAfter2 - hpAfter, 32, "Healing worked, went down");

        // Alice uses Snack Break, Bob does nothing
        _commitRevealExecuteForAliceAndBob(engine, commitManager, battleKey, 0, NO_OP_MOVE_INDEX, 0, 0);

        int32 hpAfter3 = engine.getMonStateForBattle(battleKey, 0, 0, MonStateIndexName.Hp);

        assertEq(hpAfter3 - hpAfter2, 16, "Healing worked, went down");

        // Alice uses Snack Break, Bob does nothing
        _commitRevealExecuteForAliceAndBob(engine, commitManager, battleKey, 0, NO_OP_MOVE_INDEX, 0, 0);

        int32 hpAfter4 = engine.getMonStateForBattle(battleKey, 0, 0, MonStateIndexName.Hp);

        assertEq(hpAfter4 - hpAfter3, 8, "Healing worked, went down");

        // Alice uses Snack Break, Bob does nothing
        _commitRevealExecuteForAliceAndBob(engine, commitManager, battleKey, 0, NO_OP_MOVE_INDEX, 0, 0);

        int32 hpAfter5 = engine.getMonStateForBattle(battleKey, 0, 0, MonStateIndexName.Hp);

        assertEq(hpAfter5, 0, "All healed up");
    }

    function test_gachachacha() public {
        Gachachacha gacha = new Gachachacha(typeCalc);
        uint256[] memory moves = new uint256[](1);
        moves[0] = uint256(uint160(address(gacha)));
        Mon memory mon = Mon({
            stats: MonStats({
                hp: 1024,
                stamina: 100,
                speed: 5,
                attack: 5,
                defense: 5,
                specialAttack: 5,
                specialDefense: 5,
                type1: Type.Nature,
                type2: Type.None,
                critBonus: 0
            }),
            moves: moves,
            ability: 0
        });
        Mon[] memory team = new Mon[](2);
        team[0] = mon;
        team[1] = mon;

        defaultRegistry.setTeam(ALICE, team);
        defaultRegistry.setTeam(BOB, team);

        bytes32 battleKey = _startBattle(engine, mockOracle, defaultRegistry, matchmaker, address(commitManager));

        // Both players send in mon index 0
        _commitRevealExecuteForAliceAndBob(
            engine, commitManager, battleKey, SWITCH_MOVE_INDEX, SWITCH_MOVE_INDEX, uint16(0), uint16(0)
        );

        // Gachachacha mixes the attacker index into rng, so these raw seeds are precomputed such
        // that the mixed chance (Alice = player 0) lands in each branch: 10 (low), 201 (self-KO),
        // 206 (opp-KO).
        mockOracle.setRNG(11);

        // Alice uses an attack, it should do minimal damage
        _commitRevealExecuteForAliceAndBob(engine, commitManager, battleKey, 0, NO_OP_MOVE_INDEX, 0, 0);

        // Check damage dealt to Bob
        int32 bobDamage = engine.getMonStateForBattle(battleKey, 1, 0, MonStateIndexName.Hp);

        assertApproxEqRel(bobDamage, -10, 2e17, "low damage from rng");

        // Self-KO branch
        mockOracle.setRNG(765);

        // Alice uses an attack, it should hurt themselves for a lot
        _commitRevealExecuteForAliceAndBob(engine, commitManager, battleKey, 0, NO_OP_MOVE_INDEX, 0, 0);
        int32 aliceDamage = engine.getMonStateForBattle(battleKey, 0, 0, MonStateIndexName.Hp);
        assertApproxEqRel(aliceDamage, -1024, 2e17, "high self damage from rng");

        // Opp-KO branch
        mockOracle.setRNG(248);

        // Opponent should be close to death (maybe not due to variance)
        _commitRevealExecuteForAliceAndBob(engine, commitManager, battleKey, 0, NO_OP_MOVE_INDEX, 0, 0);
        bobDamage = engine.getMonStateForBattle(battleKey, 1, 0, MonStateIndexName.Hp);
        assertApproxEqRel(bobDamage, -1024, 2e17, "low damage from rng");
    }

    // All In spends ALL current stamina for 30 power per stamina spent.
    function test_allIn_spendsAllStaminaAndScalesPower() public {
        AllIn allIn = new AllIn();
        uint256[] memory aliceMoves = new uint256[](1);
        aliceMoves[0] = uint256(uint160(address(allIn)));
        uint256[] memory bobMoves = new uint256[](1);
        bobMoves[0] = uint256(uint160(address(allIn)));

        // Attack == Defense and no type interaction, so damage ~= base power (volatility +-10%).
        Mon memory sofabbi = _createMon();
        sofabbi.moves = aliceMoves;
        sofabbi.stats.hp = 2000;
        sofabbi.stats.stamina = 5;
        sofabbi.stats.speed = 2;
        sofabbi.stats.attack = 100;
        sofabbi.stats.defense = 100;
        Mon memory bobMon = _createMon();
        bobMon.moves = bobMoves;
        bobMon.stats.hp = 2000;
        bobMon.stats.stamina = 1; // the 1-stamina end of the scale
        bobMon.stats.speed = 1;
        bobMon.stats.attack = 100;
        bobMon.stats.defense = 100;

        Mon[] memory aliceTeam = new Mon[](2);
        aliceTeam[0] = sofabbi;
        aliceTeam[1] = sofabbi;
        Mon[] memory bobTeam = new Mon[](2);
        bobTeam[0] = bobMon;
        bobTeam[1] = bobMon;
        defaultRegistry.setTeam(ALICE, aliceTeam);
        defaultRegistry.setTeam(BOB, bobTeam);
        bytes32 battleKey = _startBattle(engine, mockOracle, defaultRegistry, matchmaker, address(commitManager));
        _commitRevealExecuteForAliceAndBob(engine, commitManager, battleKey, SWITCH_MOVE_INDEX, SWITCH_MOVE_INDEX, 0, 0);

        // Sofabbi at full stamina (5): 150 power, and every point is spent. (This harness runs no
        // stamina-regen ruleset, so nothing comes back at round end.)
        _commitRevealExecuteForAliceAndBob(engine, commitManager, battleKey, 0, NO_OP_MOVE_INDEX, 0, 0);
        int32 fullHit = -engine.getMonStateForBattle(battleKey, 1, 0, MonStateIndexName.Hp);
        assertApproxEqRel(fullHit, 150, 0.11e18, "5 stamina -> ~150 damage");
        assertEq(engine.getMonCurrentValue(battleKey, 0, 0, MonStateIndexName.Stamina), 0, "all stamina spent");

        // Bob at 1 stamina: 30 power.
        _commitRevealExecuteForAliceAndBob(engine, commitManager, battleKey, NO_OP_MOVE_INDEX, 0, 0, 0);
        int32 oneHit = -engine.getMonStateForBattle(battleKey, 0, 0, MonStateIndexName.Hp);
        assertApproxEqRel(oneHit, 30, 0.11e18, "1 stamina -> ~30 damage");
        assertEq(engine.getMonCurrentValue(battleKey, 1, 0, MonStateIndexName.Stamina), 0, "Bob spent his 1 stamina");
    }
}
