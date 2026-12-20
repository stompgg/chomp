// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import "../lib/forge-std/src/Test.sol";

import "../src/Constants.sol";
import "../src/Enums.sol";
import "../src/Structs.sol";

import {Engine} from "../src/Engine.sol";
import {IEngine} from "../src/IEngine.sol";
import {IEngineHook} from "../src/IEngineHook.sol";
import {IAbility} from "../src/abilities/IAbility.sol";
import {DefaultCommitManager} from "../src/commit-manager/DefaultCommitManager.sol";
import {SignedCommitManager} from "../src/commit-manager/SignedCommitManager.sol";
import {IEffect} from "../src/effects/IEffect.sol";
import {DefaultMatchmaker} from "../src/matchmaker/DefaultMatchmaker.sol";
import {IMoveSet} from "../src/moves/IMoveSet.sol";
import {IRandomnessOracle} from "../src/rng/IRandomnessOracle.sol";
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
    DefaultCommitManager commitManager;
    Engine engine;
    MockRandomnessOracle mockOracle;
    TestTeamRegistry defaultRegistry;
    DefaultMatchmaker matchmaker;

    function setUp() public {
        mockOracle = new MockRandomnessOracle();
        engine = new Engine(GAME_MOVES_PER_MON);
        commitManager = new DefaultCommitManager(engine);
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
            bytes32 battleKey = _startBattle(engine, mockOracle, defaultRegistry, matchmaker, address(commitManager));
            _commitRevealExecuteForAliceAndBob(
                engine, commitManager, battleKey, SWITCH_MOVE_INDEX, SWITCH_MOVE_INDEX, 0, 0
            );
            _commitRevealExecuteForAliceAndBob(engine, commitManager, battleKey, 0, NO_OP_MOVE_INDEX, 0, 0);
            (EffectInstance[] memory effects,) = engine.getEffects(battleKey, 1, 0);
            assertEq(effects.length, 1 - i);
        }
    }

    // --- SignedCommitManager's single-player forced switch ---

    function test_executeSinglePlayerMove_revertsWhenNotForcedSwitcher() public {
        (Engine testEngine, SignedCommitManager signedManager, bytes32 battleKey) =
            _startSignedInlineSwitchBattle(false);

        _forceP1Switch(testEngine, signedManager, battleKey);

        vm.startPrank(ALICE);
        vm.expectRevert(DefaultCommitManager.PlayerNotAllowed.selector);
        signedManager.executeSinglePlayerMove(battleKey, SWITCH_MOVE_INDEX, uint104(0), uint16(1));
        vm.stopPrank();
    }

    function test_executeSinglePlayerMove_revertsOnTwoPlayerTurn() public {
        (Engine testEngine, SignedCommitManager signedManager, bytes32 battleKey) =
            _startSignedInlineSwitchBattle(false);

        _commitRevealExecuteForAliceAndBob(
            testEngine, signedManager, battleKey, SWITCH_MOVE_INDEX, SWITCH_MOVE_INDEX, uint16(0), uint16(0)
        );

        vm.startPrank(BOB);
        vm.expectRevert(SignedCommitManager.NotSinglePlayerTurn.selector);
        signedManager.executeSinglePlayerMove(battleKey, SWITCH_MOVE_INDEX, uint104(0), uint16(1));
        vm.stopPrank();
    }

    function test_revealMove_stillHandlesSinglePlayerForcedSwitch() public {
        (Engine testEngine, SignedCommitManager signedManager, bytes32 battleKey) =
            _startSignedInlineSwitchBattle(false);

        _forceP1Switch(testEngine, signedManager, battleKey);

        vm.prank(BOB);
        signedManager.revealMove(battleKey, SWITCH_MOVE_INDEX, uint104(0), uint16(1), true);
        testEngine.resetCallContext();

        BattleContext memory activeMons = testEngine.getBattleContext(battleKey);
        assertEq(activeMons.p1ActiveMonIndex, 1, "P1 should switch through normal reveal fallback");
        assertEq(
            uint256(testEngine.getBattleContext(battleKey).playerSwitchForTurnFlag),
            2,
            "Battle should return to two-player turns"
        );
    }

    function test_executeSinglePlayerMove_allowsNormalCommitRevealAfterBackToBackFastSwitches() public {
        (Engine testEngine, SignedCommitManager signedManager, bytes32 battleKey) = _startSignedInlineSwitchBattle(true);

        _forceP1Switch(testEngine, signedManager, battleKey);
        _executeSinglePlayerMoveAndReset(testEngine, signedManager, battleKey, BOB, uint16(1));

        assertEq(
            uint256(testEngine.getBattleContext(battleKey).playerSwitchForTurnFlag), 0, "P0 should be forced to switch"
        );

        _executeSinglePlayerMoveAndReset(testEngine, signedManager, battleKey, ALICE, uint16(1));
        assertEq(
            uint256(testEngine.getBattleContext(battleKey).playerSwitchForTurnFlag),
            2,
            "Battle should return to two-player turns"
        );

        uint256 turnBefore = testEngine.getTurnIdForBattleState(battleKey);
        _commitRevealExecuteForAliceAndBob(
            testEngine, signedManager, battleKey, NO_OP_MOVE_INDEX, NO_OP_MOVE_INDEX, uint16(0), uint16(0)
        );

        assertEq(
            testEngine.getTurnIdForBattleState(battleKey),
            turnBefore + 1,
            "Normal fallback should execute after consecutive fast switches"
        );
    }

    function _forceP1Switch(Engine testEngine, SignedCommitManager signedManager, bytes32 battleKey) internal {
        _commitRevealExecuteForAliceAndBob(
            testEngine, signedManager, battleKey, SWITCH_MOVE_INDEX, SWITCH_MOVE_INDEX, uint16(0), uint16(0)
        );
        _commitRevealExecuteForAliceAndBob(
            testEngine, signedManager, battleKey, 0, NO_OP_MOVE_INDEX, uint16(0), uint16(0)
        );

        assertEq(
            uint256(testEngine.getBattleContext(battleKey).playerSwitchForTurnFlag), 1, "P1 should be forced to switch"
        );
    }

    function _executeSinglePlayerMoveAndReset(
        Engine testEngine,
        SignedCommitManager signedManager,
        bytes32 battleKey,
        address player,
        uint16 monIndex
    ) internal {
        vm.prank(player);
        signedManager.executeSinglePlayerMove(battleKey, SWITCH_MOVE_INDEX, uint104(0), monIndex);
        testEngine.resetCallContext();
    }

    function _startSignedInlineSwitchBattle(bool bobSwitchAbility)
        internal
        returns (Engine testEngine, SignedCommitManager signedManager, bytes32 battleKey)
    {
        testEngine = new Engine(1);
        signedManager = new SignedCommitManager(testEngine);
        DefaultMatchmaker localMatchmaker = new DefaultMatchmaker(testEngine);
        TestTeamRegistry registry = new TestTeamRegistry();
        TestMoveFactory moveFactory = new TestMoveFactory();
        IMoveSet koMove = moveFactory.createMove(MoveClass.Physical, Type.Fire, 0, 1000);

        uint256 bobMon1Ability;
        if (bobSwitchAbility) {
            bobMon1Ability = uint256(uint160(address(new KOOpponentOnSwitchAbility())));
        }

        Mon[] memory aliceTeam = new Mon[](3);
        aliceTeam[0] = _switchBattleMon(koMove, 10, 0);
        aliceTeam[1] = _switchBattleMon(koMove, 10, 0);
        aliceTeam[2] = _switchBattleMon(koMove, 10, 0);

        Mon[] memory bobTeam = new Mon[](3);
        bobTeam[0] = _switchBattleMon(koMove, 1, 0);
        bobTeam[1] = _switchBattleMon(koMove, 1, bobMon1Ability);
        bobTeam[2] = _switchBattleMon(koMove, 1, 0);

        registry.setTeam(ALICE, aliceTeam);
        registry.setTeam(BOB, bobTeam);

        battleKey = _startBattle(
            testEngine,
            IRandomnessOracle(address(0)),
            registry,
            localMatchmaker,
            new IEngineHook[](0),
            IRuleset(address(0)),
            address(signedManager)
        );
        vm.stopPrank();
        testEngine.resetCallContext();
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
