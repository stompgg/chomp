// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import "../src/Constants.sol";
import "../src/Enums.sol";
import "../src/Structs.sol";

import {Engine} from "../src/Engine.sol";
import {IEngineHook} from "../src/IEngineHook.sol";
import {IRuleset} from "../src/IRuleset.sol";
import {DefaultMatchmaker} from "../src/matchmaker/DefaultMatchmaker.sol";
import {IMoveSet} from "../src/moves/IMoveSet.sol";
import {BatchHelper} from "./abstract/BatchHelper.sol";
import {BattleHelper} from "./abstract/BattleHelper.sol";
import {MockRandomnessOracle} from "./mocks/MockRandomnessOracle.sol";
import {TestMoveFactory} from "./mocks/TestMoveFactory.sol";
import {TestTeamRegistry} from "./mocks/TestTeamRegistry.sol";

/// @notice Adversarial + functional tests for the Engine's BUILT-IN dual-signed buffer flow
///         (BUILTIN_DUAL_SIGNED_MANAGER battles): submitTurnMoves / executeBuffered live in the
///         Engine.
contract EngineBuiltInBufferTest is BattleHelper, BatchHelper {
    Engine engine;
    MockRandomnessOracle mockOracle;
    TestTeamRegistry defaultRegistry;
    DefaultMatchmaker matchmaker;
    TestMoveFactory moveFactory;

    // Private keys for signing (addresses derived via vm.addr)
    uint256 constant P0_PK = 0xA11CE;
    uint256 constant P1_PK = 0xB0B;
    address p0;
    address p1;

    function setUp() public {
        p0 = vm.addr(P0_PK);
        p1 = vm.addr(P1_PK);

        mockOracle = new MockRandomnessOracle();
        defaultRegistry = new TestTeamRegistry();
        engine = new Engine(GAME_MOVES_PER_MON);
        matchmaker = new DefaultMatchmaker(engine);
        moveFactory = new TestMoveFactory();

        _setupTeams();
    }

    function _setupTeams() internal {
        IMoveSet testMove = moveFactory.createMove(MoveClass.Physical, Type.Fire, 10, 10);

        // Build on _createMon() from BattleHelper, override stats and add a move
        Mon memory mon = _createMon();
        mon.stats.hp = 100;
        mon.stats.stamina = 100;
        mon.stats.speed = 100;
        mon.stats.attack = 100;
        mon.stats.defense = 100;
        mon.stats.specialAttack = 100;
        mon.stats.specialDefense = 100;
        mon.moves = new uint256[](1);
        mon.moves[0] = uint256(uint160(address(testMove)));

        Mon[] memory team = new Mon[](2);
        team[0] = mon;
        team[1] = mon;

        defaultRegistry.setTeam(p0, team);
        defaultRegistry.setTeam(p1, team);

        uint256[] memory indices = new uint256[](2);
        indices[0] = 0;
        indices[1] = 1;
        defaultRegistry.setIndices(indices);
    }

    function _startBattleWith(address moveManager) internal returns (bytes32) {
        vm.startPrank(p0);
        address[] memory makersToAdd = new address[](1);
        makersToAdd[0] = address(matchmaker);
        address[] memory makersToRemove = new address[](0);
        engine.updateMatchmakers(makersToAdd, makersToRemove);

        vm.startPrank(p1);
        engine.updateMatchmakers(makersToAdd, makersToRemove);

        bytes32 salt = "";
        uint96 p0TeamIndex = 0;
        uint256[] memory p0TeamIndices = defaultRegistry.getMonRegistryIndicesForTeam(p0, p0TeamIndex);
        bytes32 p0TeamHash = keccak256(abi.encodePacked(salt, p0TeamIndex, p0TeamIndices));

        ProposedBattle memory proposal = ProposedBattle({
            p0: p0,
            p0TeamIndex: 0,
            p0TeamHash: p0TeamHash,
            p1: p1,
            p1TeamIndex: 0,
            teamRegistry: defaultRegistry,
            rngOracle: mockOracle,
            ruleset: IRuleset(address(0)),
            engineHooks: new IEngineHook[](0),
            moveManager: moveManager,
            matchmaker: matchmaker
        });

        vm.startPrank(p0);
        bytes32 battleKey = matchmaker.proposeBattle(proposal);

        bytes32 battleIntegrityHash = matchmaker.getBattleProposalIntegrityHash(proposal);
        vm.startPrank(p1);
        matchmaker.acceptBattle(battleKey, 0, battleIntegrityHash);

        vm.startPrank(p0);
        matchmaker.confirmBattle(battleKey, salt, p0TeamIndex);

        return battleKey;
    }

    function _startBuiltIn() internal returns (bytes32 battleKey) {
        battleKey = _startBattleWith(BUILTIN_DUAL_SIGNED_MANAGER);
        vm.stopPrank(); // _startBattleWith leaves an active prank on p0
    }

    /// @dev Build the Engine-domain submit args and call submitTurnMoves (or the combined variant)
    ///      as the parity-correct committer.
    function _submit(
        bytes32 battleKey,
        uint64 turnId,
        uint8 p0m,
        uint16 p0e,
        uint104 p0s,
        uint8 p1m,
        uint16 p1e,
        uint104 p1s,
        bool combined
    ) internal {
        (uint256 packedMoves, bytes32 r, bytes32 vs) = _buildTurnSubmissionForEngine(
            address(engine), battleKey, turnId, p0m, p0e, p0s, p1m, p1e, p1s, P0_PK, P1_PK
        );
        vm.prank(turnId % 2 == 0 ? p0 : p1);
        if (combined) {
            engine.submitTurnMovesAndExecute(battleKey, packedMoves, r, vs);
        } else {
            engine.submitTurnMoves(battleKey, packedMoves, r, vs);
        }
        engine.resetCallContext();
    }

    function _endBattle(bytes32 battleKey) internal {
        vm.warp(vm.getBlockTimestamp() + 2 hours);
        engine.end(battleKey);
        engine.resetCallContext();
    }

    // ----------------------------- functional -----------------------------

    /// @dev Once an execute call returns, a later call in the same transaction must not be able to
    ///      write battle state: a permissionless drain followed by a direct KO.
    function test_builtIn_noWritesAfterExecuteReturns() public {
        bytes32 battleKey = _startBuiltIn();
        _submit(battleKey, 0, SWITCH_MOVE_INDEX, 0, 1, SWITCH_MOVE_INDEX, 0, 2, false);
        WriteAfterExecute attacker = new WriteAfterExecute();
        vm.expectRevert(abi.encodeWithSignature("NoWriteAllowed()"));
        attacker.drainThenKO(engine, battleKey);
    }

    function test_builtIn_happyPath_bufferThenDrain() public {
        bytes32 battleKey = _startBuiltIn();
        // Turn 0: both switch in mon 0 (buffer only).
        _submit(battleKey, 0, SWITCH_MOVE_INDEX, 0, 1, SWITCH_MOVE_INDEX, 0, 2, false);
        (uint64 numExecuted, uint256[] memory turns) = engine.getBufferedTurns(battleKey);
        assertEq(numExecuted, 0, "no turn executed yet");
        assertEq(turns.length, 1, "one turn buffered");
        assertEq(engine.getTurnIdForBattleState(battleKey), 0, "engine turnId unchanged while buffered");

        // Turn 1: both attack with move 0; combined submit drains the whole buffer.
        _submit(battleKey, 1, 0, 0, 3, 0, 0, 4, true);
        (numExecuted, turns) = engine.getBufferedTurns(battleKey);
        assertEq(turns.length, 0, "buffer drained");
        assertEq(engine.getTurnIdForBattleState(battleKey), 2, "both turns executed");
    }

    function test_builtIn_executeBuffered_drainsAccumulated() public {
        bytes32 battleKey = _startBuiltIn();
        _submit(battleKey, 0, SWITCH_MOVE_INDEX, 0, 1, SWITCH_MOVE_INDEX, 0, 2, false);
        _submit(battleKey, 1, 0, 0, 3, 0, 0, 4, false);
        // Permissionless drain by a third party.
        vm.prank(address(0xCAFE));
        engine.executeBuffered(battleKey);
        engine.resetCallContext();
        assertEq(engine.getTurnIdForBattleState(battleKey), 2, "both buffered turns executed");
    }

    function test_builtIn_drainRunsEachTurnOnItsOwnSalts() public {
        bytes32 battleKey = _startBuiltIn();
        _submit(battleKey, 0, SWITCH_MOVE_INDEX, 0, 111, SWITCH_MOVE_INDEX, 0, 222, false);
        _submit(battleKey, 1, NO_OP_MOVE_INDEX, 0, 333, NO_OP_MOVE_INDEX, 0, 444, false);
        _submit(battleKey, 2, NO_OP_MOVE_INDEX, 0, 555, NO_OP_MOVE_INDEX, 0, 666, false);
        for (uint256 salt = 111; salt < 666; salt += 222) {
            bytes memory call = abi.encodeCall(mockOracle.getRNG, (bytes32(salt), bytes32(salt + 111)));
            vm.expectCall(address(mockOracle), call, 1);
        }
        engine.executeBuffered(battleKey);
    }

    // ------------------------------ safety --------------------------------

    function test_builtIn_revert_submitOnExternalManagerBattle() public {
        bytes32 battleKey = _startBattleWith(address(this));
        vm.stopPrank();
        (uint256 packedMoves, bytes32 r, bytes32 vs) = _buildTurnSubmissionForEngine(
            address(engine), battleKey, 0, SWITCH_MOVE_INDEX, 0, 1, SWITCH_MOVE_INDEX, 0, 2, P0_PK, P1_PK
        );
        vm.prank(p0);
        vm.expectRevert(Engine.NotBuiltInManager.selector);
        engine.submitTurnMoves(battleKey, packedMoves, r, vs);
    }

    function test_builtIn_revert_skipAheadImpossible() public {
        bytes32 battleKey = _startBuiltIn();
        // turnId is derived on-chain (always the next undrained turn = 0 here), not caller-chosen, so a
        // would-be "skip ahead to turn 1" submission is just processed as turn 0: p1 signed/built for turn
        // 1 (revealer parity) but turn 0's committer is p0, so p1 submitting is rejected as NotCommitter.
        (uint256 packedMoves, bytes32 r, bytes32 vs) =
            _buildTurnSubmissionForEngine(address(engine), battleKey, 1, 0, 0, 3, 0, 0, 4, P0_PK, P1_PK);
        vm.prank(p1);
        vm.expectRevert(Engine.NotCommitter.selector);
        engine.submitTurnMoves(battleKey, packedMoves, r, vs);
    }

    function test_builtIn_revert_cannotReaddressBufferedTurn() public {
        bytes32 battleKey = _startBuiltIn();
        _submit(battleKey, 0, SWITCH_MOVE_INDEX, 0, 1, SWITCH_MOVE_INDEX, 0, 2, false);
        // Turn 0 is buffered, so the derived next id is now 1 (committer p1). The turn-0 committer p0
        // can't re-address/overwrite turn 0 (turnId is derived, not caller-chosen) → NotCommitter.
        (uint256 packedMoves, bytes32 r, bytes32 vs) = _buildTurnSubmissionForEngine(
            address(engine), battleKey, 0, SWITCH_MOVE_INDEX, 0, 9, SWITCH_MOVE_INDEX, 0, 9, P0_PK, P1_PK
        );
        vm.prank(p0);
        vm.expectRevert(Engine.NotCommitter.selector);
        engine.submitTurnMoves(battleKey, packedMoves, r, vs);
    }

    function test_builtIn_revert_notCommitter() public {
        bytes32 battleKey = _startBuiltIn();
        // Turn 0 committer is p0; p1 (the revealer) cannot submit.
        (uint256 packedMoves, bytes32 r, bytes32 vs) = _buildTurnSubmissionForEngine(
            address(engine), battleKey, 0, SWITCH_MOVE_INDEX, 0, 1, SWITCH_MOVE_INDEX, 0, 2, P0_PK, P1_PK
        );
        vm.prank(p1);
        vm.expectRevert(Engine.NotCommitter.selector);
        engine.submitTurnMoves(battleKey, packedMoves, r, vs);
    }

    function test_builtIn_revert_forgedRevealerSignature() public {
        bytes32 battleKey = _startBuiltIn();
        // Committer p0 builds a valid entry, then we corrupt the revealer signature.
        (uint256 packedMoves, bytes32 r, bytes32 vs) = _buildTurnSubmissionForEngine(
            address(engine), battleKey, 0, SWITCH_MOVE_INDEX, 0, 1, SWITCH_MOVE_INDEX, 0, 2, P0_PK, P1_PK
        );
        vs ^= bytes32(uint256(1) << 8); // corrupt the compact signature
        vm.prank(p0);
        vm.expectRevert();
        engine.submitTurnMoves(battleKey, packedMoves, r, vs);
    }

    function test_builtIn_revert_otherDomainSignatureRejected() public {
        bytes32 battleKey = _startBuiltIn();
        // Signed for some other contract, such as an earlier Engine.
        (uint256 packedMoves, bytes32 r, bytes32 vs) = _buildTurnSubmissionForEngine(
            address(0xBEEF), battleKey, 0, SWITCH_MOVE_INDEX, 0, 1, SWITCH_MOVE_INDEX, 0, 2, P0_PK, P1_PK
        );
        vm.prank(p0);
        vm.expectRevert(Engine.InvalidSignature.selector);
        engine.submitTurnMoves(battleKey, packedMoves, r, vs);
    }

    function test_builtIn_revert_submitAfterComplete() public {
        bytes32 battleKey = _startBuiltIn();
        _endBattle(battleKey); // force-end after MAX_BATTLE_DURATION
        (uint256 packedMoves, bytes32 r, bytes32 vs) = _buildTurnSubmissionForEngine(
            address(engine), battleKey, 0, SWITCH_MOVE_INDEX, 0, 1, SWITCH_MOVE_INDEX, 0, 2, P0_PK, P1_PK
        );
        vm.prank(p0);
        vm.expectRevert(Engine.GameAlreadyOver.selector);
        engine.submitTurnMoves(battleKey, packedMoves, r, vs);
    }

    function test_builtIn_revert_emptyBufferDrain() public {
        bytes32 battleKey = _startBuiltIn();
        vm.expectRevert(Engine.EmptyBuffer.selector);
        engine.executeBuffered(battleKey);
    }

    /// @dev executeWithMoves is moveManager-gated; nobody equals the sentinel.
    function test_builtIn_revert_playersCannotExecuteMovesDirectly() public {
        bytes32 battleKey = _startBuiltIn();
        vm.prank(p0);
        vm.expectRevert(Engine.WrongCaller.selector);
        engine.executeWithMoves(battleKey, 0, 0, 0, 0, 0, 0);
    }

    function test_builtIn_staleBufferOnStorageKeyReuse() public {
        // Battle 1: buffer a turn, then force-end WITHOUT draining (frees the storageKey with a
        // stale moveBuffer entry + stale numBuffered on the now-dead battleData).
        bytes32 key1 = _startBuiltIn();
        _submit(key1, 0, SWITCH_MOVE_INDEX, 0, 7, SWITCH_MOVE_INDEX, 0, 8, false);
        (, uint256[] memory turns1) = engine.getBufferedTurns(key1);
        assertEq(turns1.length, 1, "battle 1 has a buffered turn");
        _endBattle(key1);

        // Battle 2 reuses the freed storageKey. numBuffered lives in BattleData[battleKey] (reinit
        // each battle), so it starts at 0 — the stale moveBuffer slot is simply overwritten.
        bytes32 key2 = _startBuiltIn();
        require(engine.getStorageKey(key2) == key1, "battle 2 should reuse battle 1's storageKey");
        (uint64 exec2, uint256[] memory turns2) = engine.getBufferedTurns(key2);
        assertEq(exec2, 0, "fresh battle starts at turn 0");
        assertEq(turns2.length, 0, "no stale buffered count leaked across the storageKey reuse");
        // First submit of the fresh battle resolves to the derived turn 0 (no stale numBuffered leaked).
        _submit(key2, 0, SWITCH_MOVE_INDEX, 0, 1, SWITCH_MOVE_INDEX, 0, 2, true);
        assertEq(engine.getTurnIdForBattleState(key2), 1, "battle 2 turn 0 executed cleanly");
    }
}

contract WriteAfterExecute {
    function drainThenKO(Engine engine, bytes32 battleKey) external {
        engine.executeBuffered(battleKey);
        engine.updateMonState(0, 0, MonStateIndexName.IsKnockedOut, 1);
    }
}
