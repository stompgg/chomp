// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {GAME_MOVES_PER_MON, SWITCH_MOVE_INDEX} from "../../src/Constants.sol";
import {Engine} from "../../src/Engine.sol";
import {Mon} from "../../src/Structs.sol";
import {DefaultCommitManager} from "../../src/commit-manager/DefaultCommitManager.sol";
import {DefaultMatchmaker} from "../../src/matchmaker/DefaultMatchmaker.sol";
import {IMoveSet} from "../../src/moves/IMoveSet.sol";
import {StandardAttackFactory} from "../../src/moves/StandardAttackFactory.sol";
import {IRandomnessOracle} from "../../src/rng/IRandomnessOracle.sol";

import {MockRandomnessOracle} from "../mocks/MockRandomnessOracle.sol";
import {TestTeamRegistry} from "../mocks/TestTeamRegistry.sol";
import {TestTypeCalculator} from "../mocks/TestTypeCalculator.sol";
import {BattleHelper} from "./BattleHelper.sol";

/// @dev Shared plumbing for singles tests over the commit-reveal flow: the deployed stack, ALICE vs BOB
///      battle start, and one call per turn. The 2-slot counterpart is DoublesHelper.
abstract contract SinglesHelper is BattleHelper {
    Engine engine;
    DefaultCommitManager commitManager;
    TestTypeCalculator typeCalc;
    MockRandomnessOracle mockOracle;
    TestTeamRegistry defaultRegistry;
    DefaultMatchmaker matchmaker;
    StandardAttackFactory attackFactory;

    function _setUpSingles() internal {
        typeCalc = new TestTypeCalculator();
        mockOracle = new MockRandomnessOracle();
        defaultRegistry = new TestTeamRegistry();
        engine = new Engine(GAME_MOVES_PER_MON);
        commitManager = new DefaultCommitManager(engine);
        attackFactory = new StandardAttackFactory(typeCalc);
        matchmaker = new DefaultMatchmaker(engine);
    }

    /// @dev Turn rng source: a settable mock unless a suite wants real salts.
    function _oracle() internal view virtual returns (IRandomnessOracle) {
        return mockOracle;
    }

    /// @dev Starts a battle between the teams already registered for ALICE and BOB.
    function _start() internal returns (bytes32) {
        return _startBattle(engine, _oracle(), defaultRegistry, matchmaker, address(commitManager));
    }

    function _start(Mon[] memory aliceTeam, Mon[] memory bobTeam) internal returns (bytes32) {
        defaultRegistry.setTeam(ALICE, aliceTeam);
        defaultRegistry.setTeam(BOB, bobTeam);
        return _start();
    }

    /// @dev Commits, reveals and executes one full turn.
    function _turn(bytes32 battleKey, uint8 aliceMove, uint8 bobMove, uint16 aliceExtra, uint16 bobExtra) internal {
        _commitRevealExecuteForAliceAndBob(
            engine, commitManager, battleKey, aliceMove, bobMove, aliceExtra, bobExtra
        );
    }

    /// @dev Turn 0 with both leads at index 0.
    function _sendIn(bytes32 battleKey) internal {
        _turn(battleKey, SWITCH_MOVE_INDEX, SWITCH_MOVE_INDEX, 0, 0);
    }

    function _moves(IMoveSet move) internal pure returns (uint256[] memory moves) {
        moves = new uint256[](1);
        moves[0] = uint256(uint160(address(move)));
    }

    function _team(Mon memory mon) internal pure returns (Mon[] memory team) {
        team = new Mon[](1);
        team[0] = mon;
    }

    function _team(Mon memory mon0, Mon memory mon1) internal pure returns (Mon[] memory team) {
        team = new Mon[](2);
        team[0] = mon0;
        team[1] = mon1;
    }
}
