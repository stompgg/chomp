// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import "../src/Constants.sol";
import "../src/Structs.sol";

import {Engine} from "../src/Engine.sol";
import {MoveClass, Type} from "../src/Enums.sol";
import {IEngine} from "../src/IEngine.sol";
import {DefaultCommitManager} from "../src/commit-manager/DefaultCommitManager.sol";
import {IEffect} from "../src/effects/IEffect.sol";
import {TargetLib} from "../src/lib/TargetLib.sol";
import {DefaultMatchmaker} from "../src/matchmaker/DefaultMatchmaker.sol";
import {IMatchmaker} from "../src/matchmaker/IMatchmaker.sol";
import {BattleHelper} from "./abstract/BattleHelper.sol";
import {defaultBattle, sideWord} from "./abstract/SlotWire.sol";
import {MockRandomnessOracle} from "./mocks/MockRandomnessOracle.sol";
import {OrderLog, OrderProbeMove} from "./mocks/OrderProbeMove.sol";
import {InstallEffectMove, SidePriorityEffect} from "./mocks/SidePriorityEffect.sol";
import {TestTeamRegistry} from "./mocks/TestTeamRegistry.sol";

/// OnComputeOrder: an order-modifier effect ("side 0 gets +1 priority") changes who acts first.
contract OrderHookTest is BattleHelper {
    // Lanes: 0 probe, 1 install globally, 2 install on self, 3 probe.
    uint8 constant PROBE = 0;
    uint8 constant GLOBAL = 1;
    uint8 constant LOCAL = 2;

    Engine engine;
    DefaultCommitManager commitManager;
    MockRandomnessOracle oracle;
    TestTeamRegistry registry;
    DefaultMatchmaker matchmaker;
    OrderLog log_;
    OrderProbeMove probe;
    InstallEffectMove installGlobal;
    InstallEffectMove installLocal;

    function setUp() public {
        oracle = new MockRandomnessOracle();
        registry = new TestTeamRegistry();
        engine = new Engine(GAME_MONS_PER_TEAM, GAME_MOVES_PER_MON);
        commitManager = new DefaultCommitManager(IEngine(address(engine)));
        matchmaker = new DefaultMatchmaker(engine);
        log_ = new OrderLog();
        probe = new OrderProbeMove(DEFAULT_PRIORITY, log_);
        SidePriorityEffect side0 = new SidePriorityEffect(0);
        installGlobal = new InstallEffectMove(IEffect(address(side0)), true);
        installLocal = new InstallEffectMove(IEffect(address(side0)), false);
    }

    function _mon(uint32 speed) internal view returns (Mon memory m) {
        uint256[] memory moves = new uint256[](4);
        moves[0] = uint256(uint160(address(probe)));
        moves[1] = uint256(uint160(address(installGlobal)));
        moves[2] = uint256(uint160(address(installLocal)));
        moves[3] = uint256(uint160(address(probe)));
        m = Mon({
            stats: MonStats({
                hp: 1000,
                stamina: 5,
                speed: speed,
                attack: 100,
                defense: 100,
                specialAttack: 100,
                specialDefense: 100,
                type1: Type.Math,
                type2: Type.None,
                critBonus: 0
            }),
            moves: moves,
            ability: 0
        });
    }

    /// Alice (side 0) speed 10 vs Bob speed 100, two mons each.
    function _singles() internal returns (bytes32 k) {
        Mon[] memory a = new Mon[](2);
        (a[0], a[1]) = (_mon(10), _mon(10));
        Mon[] memory b = new Mon[](2);
        (b[0], b[1]) = (_mon(100), _mon(100));
        registry.setTeam(ALICE, a);
        registry.setTeam(BOB, b);
        k = _startBattle(engine, oracle, registry, matchmaker, address(commitManager));
        _commitRevealExecuteForAliceAndBob(engine, commitManager, k, SWITCH_MOVE_INDEX, SWITCH_MOVE_INDEX, 0, 0);
    }

    function _turn(bytes32 k, uint8 aliceMove, uint8 bobMove, uint16 aliceExtra) internal returns (uint256 turn) {
        turn = engine.getTurnIdForBattleState(k);
        uint16 bobExtra = bobMove == SWITCH_MOVE_INDEX ? 1 : 0;
        _commitRevealExecuteForAliceAndBob(engine, commitManager, k, aliceMove, bobMove, aliceExtra, bobExtra);
    }

    function test_singlesGlobalOrderHookRaisesSide0() public {
        bytes32 k = _singles();
        assertEq(log_.firstMover(_turn(k, PROBE, PROBE, 0)), 2, "faster Bob acts first");
        _turn(k, GLOBAL, PROBE, 0);
        assertEq(log_.firstMover(_turn(k, PROBE, PROBE, 0)), 1, "+1 priority puts Alice first");
    }

    function test_singlesLocalOrderHookFollowsItsMon() public {
        bytes32 k = _singles();
        _turn(k, LOCAL, PROBE, 0);
        assertEq(log_.firstMover(_turn(k, PROBE, PROBE, 0)), 1, "Alice's own effect puts her first");
        // Benched, the effect's owner is not in the order word.
        _turn(k, SWITCH_MOVE_INDEX, PROBE, 1);
        assertEq(log_.firstMover(_turn(k, PROBE, PROBE, 0)), 2, "the incoming mon has no effect");
    }

    function test_singlesOrderHookLeavesSwitchesFirst() public {
        bytes32 k = _singles();
        _turn(k, GLOBAL, PROBE, 0);
        // Bob's switch stays ahead of Alice's raised move: the move lands on the incoming mon.
        uint256 t = _turn(k, PROBE, SWITCH_MOVE_INDEX, 0);
        assertEq(log_.firstMover(t), 1);
        assertEq(TargetLib.activeAt(log_.firstActives(t), 2), 1, "Alice already sees Bob's incoming mon");
    }

    function test_doublesOrderHookRaisesSide0() public {
        address[] memory toAdd = new address[](1);
        toAdd[0] = address(this);
        vm.prank(ALICE);
        engine.updateMatchmakers(toAdd, new address[](0));
        vm.prank(BOB);
        engine.updateMatchmakers(toAdd, new address[](0));
        // A0 10, A1 20; B0 40, B1 30.
        Mon[] memory a = new Mon[](2);
        (a[0], a[1]) = (_mon(10), _mon(20));
        Mon[] memory b = new Mon[](2);
        (b[0], b[1]) = (_mon(40), _mon(30));
        registry.setTeam(ALICE, a);
        registry.setTeam(BOB, b);
        (bytes32 k,) = engine.computeBattleKey(ALICE, BOB);
        engine.startBattleWithMode(
            defaultBattle(ALICE, BOB, registry, address(this), IMatchmaker(address(this))), BATTLE_MODE_DOUBLES
        );
        vm.warp(vm.getBlockTimestamp() + 1);
        _slotTurn(k, SWITCH_MOVE_INDEX, 0, SWITCH_MOVE_INDEX, 1, SWITCH_MOVE_INDEX, 0, SWITCH_MOVE_INDEX, 1);

        uint256[] memory normal = log_.orderOf(_slotTurn(k, PROBE, 0, PROBE, 0, PROBE, 0, PROBE, 0));
        _assertOrder(normal, [uint256(0x100), 0x101, 0x001, 0x000], "speed order");
        _slotTurn(k, GLOBAL, 0, NO_OP_MOVE_INDEX, 0, NO_OP_MOVE_INDEX, 0, NO_OP_MOVE_INDEX, 0);
        uint256[] memory raised = log_.orderOf(_slotTurn(k, PROBE, 0, PROBE, 0, PROBE, 0, PROBE, 0));
        _assertOrder(raised, [uint256(0x001), 0x000, 0x100, 0x101], "side 0 first, then speed order");
    }

    function _slotTurn(
        bytes32 k,
        uint8 a0,
        uint16 a0x,
        uint8 a1,
        uint16 a1x,
        uint8 b0,
        uint16 b0x,
        uint8 b1,
        uint16 b1x
    ) internal returns (uint256 turn) {
        turn = engine.getTurnIdForBattleState(k);
        engine.executeWithSlotMoves(k, sideWord(a0, a0x, a1, a1x, 0xABC), sideWord(b0, b0x, b1, b1x, 0xDEF));
    }

    function _assertOrder(uint256[] memory got, uint256[4] memory want, string memory label) internal pure {
        assertEq(got.length, 4, label);
        for (uint256 i; i < 4; ++i) {
            assertEq(got[i], want[i], label);
        }
    }
}
