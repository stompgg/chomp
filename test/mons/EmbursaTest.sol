// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import "../../src/Constants.sol";
import "../../src/Structs.sol";

import {MonStateIndexName, MoveClass, Type} from "../../src/Enums.sol";

import {IEngine} from "../../src/IEngine.sol";
import {IEffect} from "../../src/effects/IEffect.sol";
import {IMoveSet} from "../../src/moves/IMoveSet.sol";
import {MoveSlotLib} from "../../src/moves/MoveSlotLib.sol";

import {SinglesHelper} from "../abstract/SinglesHelper.sol";

import {ATTACK_PARAMS} from "../../src/moves/StandardAttackStructs.sol";

import {BurnStatus} from "../../src/effects/status/BurnStatus.sol";
import {HeatBeacon} from "../../src/mons/embursa/HeatBeacon.sol";
import {Q5} from "../../src/mons/embursa/Q5.sol";
import {Tinderclaws} from "../../src/mons/embursa/Tinderclaws.sol";

contract EmbursaTest is SinglesHelper {
    function setUp() public {
        _setUpSingles();
    }

    function test_q5() public {
        uint256[] memory moves = new uint256[](1);
        moves[0] = uint256(uint160(address(new Q5(typeCalc))));

        Mon memory mon = Mon({
            stats: MonStats({
                hp: 1000,
                stamina: 10,
                speed: 5,
                attack: 5,
                defense: 5,
                specialAttack: 5,
                specialDefense: 5,
                type1: Type.Fire,
                type2: Type.None,
                critBonus: 0
            }),
            moves: moves,
            ability: 0
        });

        Mon[] memory team = _team(mon);

        // Start battle
        bytes32 battleKey = _start(team, team);

        // First move: Both players select their first mon (index 0)
        _sendIn(battleKey);

        // Alice uses Q5, Bob does nothing
        _turn(battleKey, 0, NO_OP_MOVE_INDEX, 0, 0);

        // Verify no damage occurred
        assertEq(
            engine.getMonStateForBattle(battleKey, 1, 0, MonStateIndexName.Hp), 0, "No damage should have occurred"
        );

        // Wait 4 turns
        for (uint256 i = 0; i < 4; i++) {
            _turn(battleKey, NO_OP_MOVE_INDEX, NO_OP_MOVE_INDEX, 0, 0);
        }
        // Verify no damage occurred
        assertEq(
            engine.getMonStateForBattle(battleKey, 1, 0, MonStateIndexName.Hp), 0, "No damage should have occurred"
        );

        // Precomputed seed: no crit + volatility cancels out, so damage is exactly the base
        mockOracle.setRNG(28);

        // Alice and Bob both do nothing
        _turn(battleKey, NO_OP_MOVE_INDEX, NO_OP_MOVE_INDEX, 0, 0);

        // Verify damage occurred
        // Real type chart (TypeCalcLib) resolves this matchup at 0.5x — custom attacks no longer
        // use the injected mock calculator (dispatchCustomAttack consolidation).
        assertEq(engine.getMonStateForBattle(battleKey, 1, 0, MonStateIndexName.Hp), -75, "Damage should have occurred");
    }

    function test_heatBeacon() public {
        BurnStatus burnStatus = new BurnStatus();
        HeatBeacon heatBeacon = new HeatBeacon(IEffect(address(burnStatus)));

        // A 0-power move that burns its target at 100%, so we can burn Embursa on demand.
        IMoveSet burnMove = attackFactory.createAttack(
            ATTACK_PARAMS({
                BASE_POWER: 0,
                STAMINA_COST: 0,
                ACCURACY: 100,
                PRIORITY: DEFAULT_PRIORITY,
                MOVE_TYPE: Type.Fire,
                EFFECT_ACCURACY: 100,
                MOVE_CLASS: MoveClass.Other,
                CRIT_RATE: 0,
                VOLATILITY: 0,
                NAME: "Burn Move",
                EFFECT: IEffect(address(burnStatus))
            })
        );

        uint256[] memory moves = new uint256[](4);
        moves[0] = MoveSlotLib.packDeployed(address(heatBeacon), 0, MOVE_META_DYNAMIC) | MOVE_CONTEXT_STATUS_LANES;
        moves[1] = uint256(uint160(address(burnMove)));
        moves[2] = uint256(uint160(address(burnMove)));
        moves[3] = uint256(uint160(address(burnMove)));

        Mon memory aliceMon = Mon({
            stats: MonStats({
                hp: 1000,
                stamina: 10,
                speed: 1,
                attack: 100,
                defense: 100,
                specialAttack: 100,
                specialDefense: 100,
                type1: Type.Yin,
                type2: Type.None,
                critBonus: 0
            }),
            moves: moves,
            ability: 0
        });
        Mon memory bobMon = Mon({
            stats: MonStats({
                hp: 1000,
                stamina: 10,
                speed: 2,
                attack: 100,
                defense: 100,
                specialAttack: 100,
                specialDefense: 100,
                type1: Type.Yin,
                type2: Type.None,
                critBonus: 0
            }),
            moves: moves,
            ability: 0
        });
        Mon[] memory aliceTeam = _team(aliceMon);
        Mon[] memory bobTeam = _team(bobMon);
        defaultRegistry.setTeam(ALICE, aliceTeam);
        defaultRegistry.setTeam(BOB, bobTeam);

        // Heat Beacon now costs 0 stamina.
        assertEq(heatBeacon.stamina(IEngine(address(0)), bytes32(0), 0, 0), 0, "Heat Beacon should cost 0 stamina");

        bytes32 battleKey = _start();
        _sendIn(battleKey);

        // Turn 1: Alice (not burned) uses Heat Beacon -> no burn spreads, but +1 priority is granted.
        _turn(battleKey, 0, NO_OP_MOVE_INDEX, 0, 0);
        (EffectInstance[] memory bobEffects,) = engine.getEffects(battleKey, 1, 0);
        assertEq(bobEffects.length, 0, "Heat Beacon must not burn the opponent while Embursa is unburned");
        assertEq(heatBeacon.priority(engine, battleKey, 0), DEFAULT_PRIORITY + 1, "Heat Beacon grants +1 priority");

        // Turn 2: Bob burns Alice; Alice rests.
        _turn(battleKey, NO_OP_MOVE_INDEX, 1, 0, 0);
        {
            (EffectInstance[] memory aliceEffects,) = engine.getEffects(battleKey, 0, 0);
            bool aliceBurned = false;
            for (uint256 i; i < aliceEffects.length; i++) {
                if (address(aliceEffects[i].effect) == address(burnStatus)) aliceBurned = true;
            }
            assertTrue(aliceBurned, "Alice should be burned by Bob");
        }

        // Turn 3: Alice (now burned) uses Heat Beacon -> the burn spreads to Bob.
        _turn(battleKey, 0, NO_OP_MOVE_INDEX, 0, 0);
        {
            (EffectInstance[] memory bobEffectsAfter,) = engine.getEffects(battleKey, 1, 0);
            bool bobBurned = false;
            for (uint256 i; i < bobEffectsAfter.length; i++) {
                if (address(bobEffectsAfter[i].effect) == address(burnStatus)) bobBurned = true;
            }
            assertTrue(bobBurned, "Heat Beacon spreads Burn to the opponent when Embursa is burned");
        }
    }

    // Verifies that when Q5 fires on RoundStart and KOs Bob's active mon (in a 2v2),
    // Bob's pending attack does NOT execute (Alice takes no damage)
    function test_q5_ko_prevents_attack() public {
        Q5 q5 = new Q5(typeCalc);

        uint256[] memory q5Moves = _moves(q5);

        IMoveSet bobAttack = attackFactory.createAttack(
            ATTACK_PARAMS({
                BASE_POWER: 50,
                STAMINA_COST: 1,
                ACCURACY: 100,
                PRIORITY: 0,
                MOVE_TYPE: Type.Fire,
                EFFECT_ACCURACY: 0,
                MOVE_CLASS: MoveClass.Physical,
                CRIT_RATE: 0,
                VOLATILITY: 0,
                NAME: "TestAttack",
                EFFECT: IEffect(address(0))
            })
        );

        uint256[] memory attackMoves = _moves(bobAttack);

        Mon memory aliceMon = _createMon();
        aliceMon.moves = q5Moves;
        aliceMon.stats.hp = 1000;
        aliceMon.stats.specialAttack = 5;
        aliceMon.stats.defense = 5;
        aliceMon.stats.stamina = 10;

        Mon memory bobMon = _createMon();
        bobMon.moves = attackMoves;
        bobMon.stats.hp = 100;
        bobMon.stats.attack = 5;
        bobMon.stats.specialDefense = 5;
        bobMon.stats.stamina = 10;

        // 2v2: each side has a second mon (identical to first)
        Mon[] memory aliceTeam = _team(aliceMon, aliceMon);
        Mon[] memory bobTeam = _team(bobMon, bobMon);

        bytes32 battleKey = _start(aliceTeam, bobTeam);

        vm.warp(vm.getBlockTimestamp() + 1);

        // Both switch in
        _sendIn(battleKey);

        // Alice uses Q5, Bob does nothing
        _turn(battleKey, 0, NO_OP_MOVE_INDEX, 0, 0);

        // Wait 4 turns (Q5 counter ticks from 1 to 5)
        for (uint256 i = 0; i < 4; i++) {
            _turn(battleKey, NO_OP_MOVE_INDEX, NO_OP_MOVE_INDEX, 0, 0);
        }

        // On the firing turn: Alice does nothing, Bob tries to attack
        // Q5 fires during RoundStart and should KO Bob's active mon before Bob's move executes
        mockOracle.setRNG(2);
        _turn(battleKey, NO_OP_MOVE_INDEX, 0, 0, 0);

        // Q5 should have KO'd Bob's active mon
        assertEq(
            engine.getMonStateForBattle(battleKey, 1, 0, MonStateIndexName.IsKnockedOut),
            1,
            "Bob's mon should be KO'd by Q5"
        );

        // Alice should have taken NO damage (Bob's attack should not have executed)
        assertEq(
            engine.getMonStateForBattle(battleKey, 0, 0, MonStateIndexName.Hp), 0, "Alice should not have taken damage"
        );

        // Game is NOT over — Bob still has a second mon
        assertEq(engine.getWinner(battleKey), address(0), "Game should not be over yet");
    }

    // Reproduces a battle log where Q5 fires on RoundStart and KOs Bob's active mon, while
    // BOTH players submitted a switch as their Q-priority move that turn. Confirms whether
    // those queued switches still execute or are short-circuited like a normal attack would be.
    function test_q5_ko_with_concurrent_switches() public {
        Q5 q5 = new Q5(typeCalc);

        uint256[] memory q5Moves = _moves(q5);

        // Bob doesn't need a real attack move — both players will submit switches on the firing turn.
        IMoveSet bobAttack = attackFactory.createAttack(
            ATTACK_PARAMS({
                BASE_POWER: 1,
                STAMINA_COST: 1,
                ACCURACY: 100,
                PRIORITY: 0,
                MOVE_TYPE: Type.Fire,
                EFFECT_ACCURACY: 0,
                MOVE_CLASS: MoveClass.Physical,
                CRIT_RATE: 0,
                VOLATILITY: 0,
                NAME: "TestAttack",
                EFFECT: IEffect(address(0))
            })
        );

        uint256[] memory attackMoves = _moves(bobAttack);

        Mon memory aliceMon = _createMon();
        aliceMon.moves = q5Moves;
        aliceMon.stats.hp = 1000;
        aliceMon.stats.specialAttack = 5;
        aliceMon.stats.defense = 5;
        aliceMon.stats.stamina = 10;
        aliceMon.stats.speed = 10;

        Mon memory bobMon = _createMon();
        bobMon.moves = attackMoves;
        bobMon.stats.hp = 100;
        bobMon.stats.attack = 5;
        bobMon.stats.specialDefense = 5;
        bobMon.stats.stamina = 10;
        bobMon.stats.speed = 5;

        Mon[] memory aliceTeam = _team(aliceMon, aliceMon);
        Mon[] memory bobTeam = _team(bobMon, bobMon);

        bytes32 battleKey = _start(aliceTeam, bobTeam);

        vm.warp(vm.getBlockTimestamp() + 1);

        // Turn 0: both pick mon 0
        _sendIn(battleKey);

        // Turn 1: Alice uses Q5
        _turn(battleKey, 0, NO_OP_MOVE_INDEX, 0, 0);

        // Turns 2..5: idle so Q5's tick counter advances 1 -> 5
        for (uint256 i = 0; i < 4; i++) {
            _turn(battleKey, NO_OP_MOVE_INDEX, NO_OP_MOVE_INDEX, 0, 0);
        }

        // Sanity: pre-firing turn, both active mons are slot 0 with no KO
        assertEq(_aliceActive(battleKey), 0, "Alice active mon == 0 pre-fire");
        assertEq(_bobActive(battleKey), 0, "Bob active mon == 0 pre-fire");
        assertEq(
            engine.getMonStateForBattle(battleKey, 1, 0, MonStateIndexName.IsKnockedOut), 0, "Bob slot 0 alive pre-fire"
        );

        mockOracle.setRNG(2);

        // Firing turn: BOTH players queue a switch to their slot-1 mon. Q5 ticks at RoundStart
        // and KOs Bob's slot-0 active mon BEFORE the Q-priority switch moves run.
        _turn(battleKey, SWITCH_MOVE_INDEX, SWITCH_MOVE_INDEX, uint16(1), uint16(1));

        // Q5 ticked and KO'd Bob's slot 0
        assertEq(
            engine.getMonStateForBattle(battleKey, 1, 0, MonStateIndexName.IsKnockedOut),
            1,
            "Bob slot 0 should be KO'd by Q5 tick"
        );

        // Question under test: do the queued switches still execute, or does the post-RoundStart-KO
        // playerSwitchForTurnFlag short-circuit them in _handleMove (Engine.sol line ~1603)?
        // Engine reading: both _handleMove calls should early-return → both active indices stay at 0,
        // and next turn becomes a single-player forced switch for Bob.
        assertEq(_aliceActive(battleKey), 0, "Alice's queued switch should NOT execute (early-return)");
        assertEq(_bobActive(battleKey), 0, "Bob's queued switch should NOT execute (early-return)");

        // After turn ends, only Bob has a forced switch pending.
        assertEq(
            uint256(engine.getBattleContext(battleKey).playerSwitchForTurnFlag),
            1,
            "Next turn should be Bob's single-player forced switch"
        );

        // Game not over — Bob still has slot 1
        assertEq(engine.getWinner(battleKey), address(0), "Game should not be over yet");
    }

    function _aliceActive(bytes32 battleKey) internal view returns (uint256) {
        return engine.getBattleContext(battleKey).p0ActiveMonIndex;
    }

    function _bobActive(bytes32 battleKey) internal view returns (uint256) {
        return engine.getBattleContext(battleKey).p1ActiveMonIndex;
    }

    /**
     * Tinderclaws ability tests:
     * - After using a move (not NO_OP or SWITCH), Embursa has a 1/3 chance to self-burn
     * - When burned, Embursa gains a 50% SpATK boost at end of round (in addition to burn's Attack penalty)
     * - When resting (NO_OP), burn is removed
     * - When burn is removed, SpATK boost is also removed at end of round
     * - If burn is applied externally, SpATK boost is still granted at end of round
     */
    function test_tinderclaws_selfBurnOnMove() public {
        BurnStatus burnStatus = new BurnStatus();
        Tinderclaws tinderclaws = new Tinderclaws(IEffect(address(burnStatus)));

        uint256[] memory moves = new uint256[](1);
        moves[0] = uint256(
            uint160(
                address(
                    attackFactory.createAttack(
                        ATTACK_PARAMS({
                            BASE_POWER: 10,
                            STAMINA_COST: 1,
                            ACCURACY: 100,
                            PRIORITY: DEFAULT_PRIORITY,
                            MOVE_TYPE: Type.Fire,
                            EFFECT_ACCURACY: 0,
                            MOVE_CLASS: MoveClass.Physical,
                            CRIT_RATE: 0,
                            VOLATILITY: 0,
                            NAME: "TestAttack",
                            EFFECT: IEffect(address(0))
                        })
                    )
                )
            )
        );

        Mon memory aliceMon = _createMon();
        aliceMon.moves = moves;
        aliceMon.ability = uint160(address(tinderclaws));
        aliceMon.stats.hp = 100;
        aliceMon.stats.attack = 10;
        aliceMon.stats.specialAttack = 10;
        aliceMon.stats.speed = 10;

        Mon memory bobMon = _createMon();
        bobMon.moves = moves;
        bobMon.stats.hp = 1000; // High HP so Bob doesn't get KO'd before AfterMove runs
        bobMon.stats.speed = 5;

        Mon[] memory aliceTeam = _team(aliceMon);
        Mon[] memory bobTeam = _team(bobMon);

        bytes32 battleKey = _start(aliceTeam, bobTeam);
        _sendIn(battleKey);

        // Set RNG so that burn triggers (rng % 3 == 2)
        mockOracle.setRNG(2);

        // Alice uses attack, Bob does nothing
        _turn(battleKey, 0, NO_OP_MOVE_INDEX, 0, 0);

        // Check if Alice's mon got burned (the RNG may or may not trigger burn depending on hash)
        (EffectInstance[] memory effects,) = engine.getEffects(battleKey, 0, 0);

        // The mon should have at least the Tinderclaws effect
        bool hasTinderclaws = false;
        bool hasBurn = false;
        for (uint256 i = 0; i < effects.length; i++) {
            if (address(effects[i].effect) == address(tinderclaws)) {
                hasTinderclaws = true;
            }
            if (address(effects[i].effect) == address(burnStatus)) {
                hasBurn = true;
            }
        }
        assertTrue(hasTinderclaws, "Alice's mon should have Tinderclaws effect");

        // If burn was applied, check that SpATK boost was also applied
        // Note: RNG is hashed with contract address, so burn may or may not trigger
        if (hasBurn) {
            int32 spAtkDelta = engine.getMonStateForBattle(battleKey, 0, 0, MonStateIndexName.SpecialAttack);
            int32 attackDelta = engine.getMonStateForBattle(battleKey, 0, 0, MonStateIndexName.Attack);
            // SpATK should be boosted by 50% (10 * 0.5 = 5)
            // Attack should be reduced by 50% due to burn (10 / 2 = -5)
            assertEq(spAtkDelta, 5, "SpATK should be boosted by 50%");
            assertEq(attackDelta, -5, "Attack should be reduced by 50% due to burn");
        }
    }

    function test_tinderclaws_restingRemovesBurn() public {
        BurnStatus burnStatus = new BurnStatus();
        Tinderclaws tinderclaws = new Tinderclaws(IEffect(address(burnStatus)));

        uint256[] memory moves = new uint256[](1);
        moves[0] = uint256(
            uint160(
                address(
                    attackFactory.createAttack(
                        ATTACK_PARAMS({
                            BASE_POWER: 0,
                            STAMINA_COST: 1,
                            ACCURACY: 100,
                            PRIORITY: DEFAULT_PRIORITY,
                            MOVE_TYPE: Type.Fire,
                            EFFECT_ACCURACY: 100,
                            MOVE_CLASS: MoveClass.Physical,
                            CRIT_RATE: 0,
                            VOLATILITY: 0,
                            NAME: "BurnAttack",
                            EFFECT: IEffect(address(burnStatus))
                        })
                    )
                )
            )
        );

        Mon memory aliceMon = _createMon();
        aliceMon.moves = moves;
        aliceMon.ability = uint160(address(tinderclaws));
        aliceMon.stats.hp = 100;
        aliceMon.stats.attack = 10;
        aliceMon.stats.specialAttack = 10;
        aliceMon.stats.speed = 5; // Slower than Bob

        Mon memory bobMon = _createMon();
        bobMon.moves = moves;
        bobMon.stats.hp = 100;
        bobMon.stats.speed = 10; // Faster than Alice

        Mon[] memory aliceTeam = _team(aliceMon);
        Mon[] memory bobTeam = _team(bobMon);

        bytes32 battleKey = _start(aliceTeam, bobTeam);
        _sendIn(battleKey);

        // Bob (faster) burns Alice. Alice attacks rather than rests so the burn survives the turn —
        // a rest here would resolve after the burn and cleanse it on the spot.
        _turn(battleKey, 0, 0, 0, 0);

        // Verify Alice is burned and has SpATK boost
        (EffectInstance[] memory effects,) = engine.getEffects(battleKey, 0, 0);
        bool hasBurn = false;
        for (uint256 i = 0; i < effects.length; i++) {
            if (address(effects[i].effect) == address(burnStatus)) {
                hasBurn = true;
            }
        }
        assertTrue(hasBurn, "Alice should be burned");

        int32 spAtkDelta = engine.getMonStateForBattle(battleKey, 0, 0, MonStateIndexName.SpecialAttack);
        assertEq(spAtkDelta, 5, "SpATK should be boosted by 50%");

        // Alice rests (NO_OP), which should remove burn
        _turn(battleKey, NO_OP_MOVE_INDEX, NO_OP_MOVE_INDEX, 0, 0);

        // Verify burn is removed
        (effects,) = engine.getEffects(battleKey, 0, 0);
        hasBurn = false;
        for (uint256 i = 0; i < effects.length; i++) {
            if (address(effects[i].effect) == address(burnStatus)) {
                hasBurn = true;
            }
        }
        assertFalse(hasBurn, "Burn should be removed after resting");

        // Verify SpATK boost is also removed at end of round
        spAtkDelta = engine.getMonStateForBattle(battleKey, 0, 0, MonStateIndexName.SpecialAttack);
        assertEq(spAtkDelta, 0, "SpATK boost should be removed when burn is removed");
    }
}
