// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import "../lib/forge-std/src/Test.sol";

import "../src/Constants.sol";
import "../src/Enums.sol";
import "../src/Structs.sol";

import {DefaultRuleset} from "../src/DefaultRuleset.sol";
import {Engine} from "../src/Engine.sol";
import {IEngineHook} from "../src/IEngineHook.sol";
import {IEffect} from "../src/effects/IEffect.sol";
import {StaminaRegen} from "../src/effects/StaminaRegen.sol";
import {IMoveSet} from "../src/moves/IMoveSet.sol";

import {SinglesHelper} from "./abstract/SinglesHelper.sol";
import {CustomAttack} from "./mocks/CustomAttack.sol";

/// @notice Regression tests for stale BattleConfig state leaking across battles via the
///         MappingAllocator storage-key recycling scheme. Each test runs battle 1 to completion,
///         then asserts battle 2 — which recycles battle 1's config storage — starts from a clean slate.
contract RecycledKeyHygieneTest is SinglesHelper {
    IMoveSet koAttack; // move 0: KOs any small-hp mon
    IMoveSet staminaSink; // move 1: no damage, costs 1 stamina

    function setUp() public {
        _setUpSingles();
        koAttack = IMoveSet(
            address(
                new CustomAttack(
                    typeCalc,
                    CustomAttack.Args({TYPE: Type.Fire, BASE_POWER: 100, ACCURACY: 100, STAMINA_COST: 0, PRIORITY: 1})
                )
            )
        );
        staminaSink = IMoveSet(
            address(
                new CustomAttack(
                    typeCalc,
                    CustomAttack.Args({TYPE: Type.Fire, BASE_POWER: 0, ACCURACY: 100, STAMINA_COST: 1, PRIORITY: 1})
                )
            )
        );

        uint256[] memory moves = new uint256[](2);
        moves[0] = uint256(uint160(address(koAttack)));
        moves[1] = uint256(uint160(address(staminaSink)));
        Mon memory mon = Mon({
            stats: MonStats({
                hp: 10,
                stamina: 5,
                speed: 2,
                attack: 1,
                defense: 1,
                specialAttack: 1,
                specialDefense: 1,
                type1: Type.Fire,
                type2: Type.None,
                critBonus: 0
            }),
            moves: moves,
            ability: 0
        });
        Mon[] memory team = _team(mon);
        defaultRegistry.setTeam(ALICE, team);
        defaultRegistry.setTeam(BOB, team);
    }

    function _startBattleWithRuleset(IRuleset ruleset) internal returns (bytes32) {
        return _startBattle(engine, mockOracle, defaultRegistry, matchmaker, new IEngineHook[](0), ruleset);
    }

    /// @dev Runs a full battle: send-in turn, then a mutual KO-move turn (priority player wins).
    function _runBattleToGameOver(IRuleset ruleset) internal returns (bytes32 battleKey, bytes32 storageKey) {
        battleKey = _startBattleWithRuleset(ruleset);
        storageKey = engine.getStorageKey(battleKey);
        _sendIn(battleKey);
        // A battle cannot start and end in the same block
        vm.warp(vm.getBlockTimestamp() + 1);
        _turn(battleKey, 0, 0, 0, 0);
        assertTrue(engine.getWinner(battleKey) != address(0), "battle 1 should be over");
    }

    function test_recycledKey_globalEffectsLengthCleared() public {
        IEffect[] memory effects = new IEffect[](1);
        effects[0] = IEffect(address(new StaminaRegen()));
        DefaultRuleset regenRuleset = new DefaultRuleset(engine, effects);
        (, bytes32 storageKey1) = _runBattleToGameOver(IRuleset(address(regenRuleset)));

        // Battle 2 uses an external ruleset that returns ZERO effects: battle 1's global effect
        // must not stay live.
        DefaultRuleset emptyRuleset = new DefaultRuleset(engine, new IEffect[](0));
        bytes32 battleKey2 = _startBattleWithRuleset(IRuleset(address(emptyRuleset)));
        assertEq(engine.getStorageKey(battleKey2), storageKey1, "expected recycled storage key");

        (BattleConfigView memory cfg,) = engine.getBattle(battleKey2);
        assertEq(cfg.globalEffects.length, 0, "stale global effect leaked into battle 2");

        _sendIn(battleKey2);
        _turn(battleKey2, 1, 1, 0, 0);
        assertEq(engine.getMonStateForBattle(battleKey2, 0, 0, MonStateIndexName.Stamina), -1, "p0 should not regen");
        assertEq(engine.getMonStateForBattle(battleKey2, 1, 0, MonStateIndexName.Stamina), -1, "p1 should not regen");
    }

    /// @dev Engine.startBattle's team-store block is hand-unrolled to exactly 4 lanes (see the
    ///      comment there); this pins the constant so a future change can't silently desync them.
    function test_moveLaneCountMatchesUnrolledCopy() public pure {
        assertEq(MOVE_LANES_PER_MON, 4, "update Engine.startBattle's unrolled lane copies");
    }

    function test_recycledKey_moveLanesZeroFilled() public {
        // Battle 1 uses 2-move mons end-to-end (writes move lanes 0 and 1 on the config storage)
        (, bytes32 storageKey1) = _runBattleToGameOver(IRuleset(address(0)));

        // Battle 2 on the recycled key uses ONE-move mons: lane 1 must read zero — battle 1's
        // koAttack word must not survive as a playable move.
        uint256[] memory oneMove = _moves(staminaSink);
        Mon memory mon = Mon({
            stats: MonStats({
                hp: 10,
                stamina: 5,
                speed: 2,
                attack: 1,
                defense: 1,
                specialAttack: 1,
                specialDefense: 1,
                type1: Type.Fire,
                type2: Type.None,
                critBonus: 0
            }),
            moves: oneMove,
            ability: 0
        });
        Mon[] memory team = _team(mon);
        defaultRegistry.setTeam(ALICE, team);
        defaultRegistry.setTeam(BOB, team);
        bytes32 battleKey2 =
            _startBattle(engine, mockOracle, defaultRegistry, matchmaker, new IEngineHook[](0), IRuleset(address(0)));
        assertEq(engine.getStorageKey(battleKey2), storageKey1, "expected recycled storage key");
        assertEq(engine.getMoveForMonForBattle(battleKey2, 0, 0, 1), 0, "stale move lane leaked");
        (BattleConfigView memory cfg,) = engine.getBattle(battleKey2);
        assertEq(cfg.teams[0][0].moves.length, 1, "view should reflect the stored move count");
    }
}
