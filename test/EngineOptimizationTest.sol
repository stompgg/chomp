// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import "../lib/forge-std/src/Test.sol";

import "../src/Constants.sol";
import "../src/Enums.sol";
import "../src/Structs.sol";

import {Engine} from "../src/Engine.sol";
import {IEngine} from "../src/IEngine.sol";
import {IAbility} from "../src/abilities/IAbility.sol";
import {IEffect} from "../src/effects/IEffect.sol";
import {DefaultMatchmaker} from "../src/matchmaker/DefaultMatchmaker.sol";
import {IMoveSet} from "../src/moves/IMoveSet.sol";
import {BattleHelper} from "./abstract/BattleHelper.sol";
import {AlwaysRejectsEffect} from "./mocks/AlwaysRejectsEffect.sol";
import {EffectAttack} from "./mocks/EffectAttack.sol";
import {MockRandomnessOracle} from "./mocks/MockRandomnessOracle.sol";
import {NeverAppliesEffect} from "./mocks/NeverAppliesEffect.sol";
import {TestMoveFactory} from "./mocks/TestMoveFactory.sol";
import {TestTeamRegistry} from "./mocks/TestTeamRegistry.sol";

contract KOOpponentOnSwitchAbility is IAbility {
    function activateOnSwitch(IEngine engine, bytes32 battleKey, uint256 playerIndex, uint256) external {
        uint256 opponentIndex = 1 - playerIndex;
        BattleContext memory ctx = engine.getBattleContext(battleKey);
        uint256 oppActive = opponentIndex == 0 ? ctx.p0ActiveMonIndex : ctx.p1ActiveMonIndex;
        engine.dealDamage(opponentIndex, oppActive, 1000);
    }
}

contract EngineOptimizationTest is Test, BattleHelper {
    Engine engine;
    MockRandomnessOracle mockOracle;
    TestTeamRegistry defaultRegistry;
    DefaultMatchmaker matchmaker;

    function setUp() public {
        mockOracle = new MockRandomnessOracle();
        engine = new Engine(GAME_MOVES_PER_MON);
        defaultRegistry = new TestTeamRegistry();
        matchmaker = new DefaultMatchmaker(engine);
    }

    /// @dev ALWAYS_APPLIES_BIT skips shouldApply; without it, a refusal stands.
    function test_alwaysAppliesBitSkipsShouldApply() public {
        IEffect[2] memory refusing = [IEffect(new AlwaysRejectsEffect()), IEffect(new NeverAppliesEffect())];
        for (uint256 i; i < 2; ++i) {
            IMoveSet move =
                new EffectAttack(refusing[i], EffectAttack.Args({TYPE: Type.Fire, STAMINA_COST: 0, PRIORITY: 1}));
            Mon[] memory team = new Mon[](1);
            team[0] = _switchBattleMon(move, 10, 0);
            defaultRegistry.setTeam(ALICE, team);
            defaultRegistry.setTeam(BOB, team);
            bytes32 battleKey = _startBattle(engine, mockOracle, defaultRegistry, matchmaker);
            _playTurn(engine, battleKey, SWITCH_MOVE_INDEX, SWITCH_MOVE_INDEX, 0, 0);
            _playTurn(engine, battleKey, 0, NO_OP_MOVE_INDEX, 0, 0);
            (EffectInstance[] memory effects,) = engine.getEffects(battleKey, 1, 0);
            assertEq(effects.length, 1 - i);
        }
    }

    /// @dev A replacement's ability can KO the other side's active, so forced switches can come back to back.
    function test_backToBackForcedSwitches() public {
        IMoveSet koMove = new TestMoveFactory().createMove(MoveClass.Physical, Type.Fire, 0, 1000);
        Mon[] memory alice = new Mon[](2);
        alice[0] = alice[1] = _switchBattleMon(koMove, 10, 0);
        Mon[] memory bob = new Mon[](2);
        bob[0] = _switchBattleMon(koMove, 1, 0);
        bob[1] = _switchBattleMon(koMove, 1, uint160(address(new KOOpponentOnSwitchAbility())));
        defaultRegistry.setTeam(ALICE, alice);
        defaultRegistry.setTeam(BOB, bob);
        bytes32 battleKey = _startBattle(engine, mockOracle, defaultRegistry, matchmaker);
        _playTurn(engine, battleKey, SWITCH_MOVE_INDEX, SWITCH_MOVE_INDEX, 0, 0);

        vm.expectRevert(Engine.NotSinglePlayerTurn.selector);
        engine.executeWithSingleMove(battleKey, SWITCH_MOVE_INDEX, 0, 1);
        engine.resetCallContext();

        _playTurn(engine, battleKey, 0, NO_OP_MOVE_INDEX, 0, 0);
        assertEq(engine.getBattleContext(battleKey).playerSwitchForTurnFlag, 1);
        _playForcedSwitch(engine, battleKey, 1);
        assertEq(engine.getBattleContext(battleKey).p1ActiveMonIndex, 1);
        assertEq(engine.getBattleContext(battleKey).playerSwitchForTurnFlag, 0);
        _playForcedSwitch(engine, battleKey, 1);
        assertEq(engine.getBattleContext(battleKey).p0ActiveMonIndex, 1);
        assertEq(engine.getBattleContext(battleKey).playerSwitchForTurnFlag, 2);
    }

    function _switchBattleMon(IMoveSet move, uint32 speed, uint256 ability) internal pure returns (Mon memory mon) {
        mon = Mon({
            stats: MonStats({
                hp: 20,
                stamina: 10,
                speed: speed,
                attack: 1,
                defense: 1,
                specialAttack: 1,
                specialDefense: 1,
                type1: Type.Fire,
                type2: Type.None,
                critBonus: 0
            }),
            moves: new uint256[](1),
            ability: ability
        });
        mon.moves[0] = uint256(uint160(address(move)));
    }
}
