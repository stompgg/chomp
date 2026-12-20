// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import "../lib/forge-std/src/Test.sol";

import "../src/Constants.sol";
import "../src/Enums.sol";
import "../src/Structs.sol";

import {DefaultCommitManager} from "../src/commit-manager/DefaultCommitManager.sol";
import {SinglesHelper} from "./abstract/SinglesHelper.sol";

contract DefaultCommitManagerTest is SinglesHelper {
    address constant CARL = address(3);

    function setUp() public {
        _setUpSingles();
        Mon[] memory team = _team(_createMon());
        defaultRegistry.setTeam(ALICE, team);
        defaultRegistry.setTeam(BOB, team);
    }

    function test_cannotCommitForArbitraryBattleKey() public {
        bytes32 battleKey = _start();
        vm.startPrank(CARL);
        vm.expectRevert(DefaultCommitManager.NotP0OrP1.selector);
        commitManager.commitMove(battleKey, "");
    }

    function test_NotYetRevealed() public {
        bytes32 battleKey = _start();

        // Alice commits
        vm.startPrank(ALICE);
        uint8 moveIndex = SWITCH_MOVE_INDEX;
        bytes32 moveHash = keccak256(abi.encodePacked(moveIndex, uint104(0), uint16(0)));
        commitManager.commitMove(battleKey, moveHash);

        // Alice tries to reveal
        vm.expectRevert(DefaultCommitManager.NotYetRevealed.selector);
        commitManager.revealMove(battleKey, moveIndex, uint104(0), uint16(0), false);
    }

    function test_RevealBeforeSelfCommit() public {
        bytes32 battleKey = _start();
        _sendIn(battleKey);
        _turn(battleKey, NO_OP_MOVE_INDEX, NO_OP_MOVE_INDEX, 0, 0);
        _turn(battleKey, NO_OP_MOVE_INDEX, NO_OP_MOVE_INDEX, 0, 0);
        _turn(battleKey, NO_OP_MOVE_INDEX, NO_OP_MOVE_INDEX, 0, 0);
        // Alice's turn again to move
        vm.startPrank(ALICE);
        vm.expectRevert(DefaultCommitManager.RevealBeforeSelfCommit.selector);
        commitManager.revealMove(battleKey, NO_OP_MOVE_INDEX, uint104(0), 0, false);
    }

    function test_BattleNotYetStarted() public {
        vm.startPrank(ALICE);
        vm.expectRevert(DefaultCommitManager.BattleNotYetStarted.selector);
        commitManager.revealMove(bytes32(0), NO_OP_MOVE_INDEX, uint104(0), 0, false);
        vm.startPrank(BOB);
        vm.expectRevert(DefaultCommitManager.BattleNotYetStarted.selector);
        commitManager.commitMove(bytes32(0), bytes32(0));
    }

    function test_BattleAlreadyComplete() public {
        vm.warp(1);
        bytes32 battleKey = _start();
        // Run past MAX_BATTLE_DURATION so anyone can force-end the stalled battle (awards p0).
        vm.warp(MAX_BATTLE_DURATION + 2);
        engine.end(battleKey);
        vm.startPrank(ALICE);
        vm.expectRevert(DefaultCommitManager.BattleAlreadyComplete.selector);
        commitManager.revealMove(battleKey, NO_OP_MOVE_INDEX, uint104(0), 0, false);
        vm.startPrank(BOB);
        vm.expectRevert(DefaultCommitManager.BattleAlreadyComplete.selector);
        commitManager.commitMove(battleKey, bytes32(0));
    }
}
