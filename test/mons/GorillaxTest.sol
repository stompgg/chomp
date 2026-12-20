// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import "../../src/Constants.sol";
import "../../src/Structs.sol";

import {MonStateIndexName, MoveClass, Type} from "../../src/Enums.sol";

import {IEffect} from "../../src/effects/IEffect.sol";
import {ATTACK_PARAMS} from "../../src/moves/StandardAttackStructs.sol";
import {SinglesHelper} from "../abstract/SinglesHelper.sol";

import {Angery} from "../../src/mons/gorillax/Angery.sol";
import {RockPull} from "../../src/mons/gorillax/RockPull.sol";

contract GorillaxTest is SinglesHelper {
    function setUp() public {
        _setUpSingles();
    }

    function test_angery() public {
        Angery angery = new Angery();

        // Create a team with a mon that has Angery ability
        uint256[] memory moves = new uint256[](1);
        uint256 hpScale = 100;

        // Strong attack is exactly max hp / threshold
        moves[0] = uint256(
            uint160(
                address(
                    attackFactory.createAttack(
                        ATTACK_PARAMS({
                            BASE_POWER: uint32(hpScale),
                            STAMINA_COST: 1,
                            ACCURACY: 100,
                            PRIORITY: 1,
                            MOVE_TYPE: Type.Liquid,
                            EFFECT_ACCURACY: 0,
                            MOVE_CLASS: MoveClass.Physical,
                            CRIT_RATE: 0,
                            VOLATILITY: 0,
                            NAME: "Strong",
                            EFFECT: IEffect(address(0))
                        })
                    )
                )
            )
        );
        Mon memory angeryMon = Mon({
            stats: MonStats({
                hp: uint32(int32(angery.MAX_HP_DENOM()) * int32(uint32(hpScale))),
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
            ability: uint160(address(angery))
        });

        Mon[] memory team = _team(angeryMon);

        // Start a battle
        bytes32 battleKey = _start(team, team);

        // First move: Both players select their first mon (index 0)
        _sendIn(battleKey);

        // Alice chooses to attack, Bob chooses to do nothing for CHARGE_COUNT rounds
        for (uint256 i; i < angery.CHARGE_COUNT(); i++) {
            _turn(battleKey, 0, NO_OP_MOVE_INDEX, 0, 0);
        }

        // Bobs's mon started with  HP = MAX_HP_DENOM * hpScale, it took 3 * hpScale damage
        // And it heals for hpScale
        // So it should have taken 2 * hpScale damage
        int32 bobMonHPDelta = engine.getMonStateForBattle(battleKey, 1, 0, MonStateIndexName.Hp);
        assertEq(bobMonHPDelta, int32(-2 * int32(uint32(hpScale))));
    }

    function test_rockPull() public {
        RockPull rockPull = new RockPull(typeCalc);
        uint256[] memory moves = _moves(rockPull);

        Mon memory gorillax = Mon({
            stats: MonStats({
                hp: 1000,
                stamina: 6,
                speed: 5,
                attack: 10, // Our own ATK is 2x our defense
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

        Mon memory otherMon = Mon({
            stats: MonStats({
                hp: 1000,
                stamina: 5,
                speed: 5,
                attack: 10,
                defense: 10, // Same defense here to ensure things work as intended
                specialAttack: 5,
                specialDefense: 5,
                type1: Type.Liquid,
                type2: Type.None,
                critBonus: 0
            }),
            moves: moves,
            ability: 0
        });

        Mon[] memory aliceTeam = _team(gorillax, otherMon);

        Mon[] memory bobTeam = _team(otherMon, otherMon);

        // Start a battle
        bytes32 battleKey = _start(aliceTeam, bobTeam);

        // First move: Both players select their first mon (index 0)
        _sendIn(battleKey);

        // Alice uses Rock Pull, Bob switches to mon index 1
        _turn(battleKey, 0, SWITCH_MOVE_INDEX, 0, uint16(1));

        // Assert that Bob's mon index 0 took damage
        int32 bobMonHPDelta = -1 * engine.getMonStateForBattle(battleKey, 1, 0, MonStateIndexName.Hp);
        // Custom attacks route through the engine's real type chart (TypeCalcLib) since the
        // dispatchCustomAttack consolidation — this matchup resolves 0.5x (the injected mock
        // used to return 1x here).
        assertApproxEqRel(
            bobMonHPDelta, int32(rockPull.OPPONENT_BASE_POWER()) / 2, 2e17, "Damage dealt to opponent is within range"
        );

        // Alice uses Rock Pull, Bob does not switch
        _turn(battleKey, 0, NO_OP_MOVE_INDEX, 0, 0);

        // Assert that Alice's mon index 0 took damage
        int32 aliceMonHPDelta = -1 * engine.getMonStateForBattle(battleKey, 0, 0, MonStateIndexName.Hp);
        // Note we multiply by 2 here to account for the self-damage, our stats are imbalanced to ensure the math is working as expected
        assertApproxEqRel(
            aliceMonHPDelta, int32(2 * rockPull.SELF_DAMAGE_BASE_POWER()), 2e17, "Damage dealt to self is within range"
        );
    }
}
