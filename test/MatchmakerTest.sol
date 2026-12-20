// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import "../lib/forge-std/src/Test.sol";

import "../src/Constants.sol";
import "../src/Enums.sol";
import "../src/Structs.sol";

import {IEngineHook} from "../src/IEngineHook.sol";
import {DefaultMatchmaker} from "../src/matchmaker/DefaultMatchmaker.sol";
import {SinglesHelper} from "./abstract/SinglesHelper.sol";

contract MatchmakerTest is SinglesHelper {
    function setUp() public {
        _setUpSingles();
        address[] memory makers = new address[](1);
        makers[0] = address(matchmaker);
        vm.startPrank(ALICE);
        engine.updateMatchmakers(makers, new address[](0));
        vm.startPrank(BOB);
        engine.updateMatchmakers(makers, new address[](0));
        Mon[] memory team = _team(_createMon());
        defaultRegistry.setTeam(ALICE, team);
        defaultRegistry.setTeam(BOB, team);
    }

    /// @dev What p0 commits to for ALICE's team 0 with an empty salt.
    function _aliceTeamHash() internal view returns (bytes32) {
        return keccak256(
            abi.encodePacked(bytes32(""), uint96(0), defaultRegistry.getMonRegistryIndicesForTeam(ALICE, 0))
        );
    }

    function _proposal(address p0, address p1, bytes32 p0TeamHash) internal view returns (ProposedBattle memory) {
        return ProposedBattle({
            p0: p0,
            p0TeamIndex: 0,
            p0TeamHash: p0TeamHash,
            p1: p1,
            p1TeamIndex: 0,
            teamRegistry: defaultRegistry,
            rngOracle: mockOracle,
            ruleset: IRuleset(address(0)),
            engineHooks: new IEngineHook[](0),
            moveManager: address(commitManager),
            matchmaker: matchmaker
        });
    }

    function test_P0P1SameError() public {
        ProposedBattle memory proposal = _proposal(ALICE, ALICE, _aliceTeamHash());

        // Propose battle as Alice
        vm.startPrank(ALICE);
        vm.expectRevert(DefaultMatchmaker.P0P1Same.selector);
        matchmaker.proposeBattle(proposal);
    }

    function test_ProposerNotP0() public {
        ProposedBattle memory proposal = _proposal(BOB, ALICE, _aliceTeamHash());

        // Propose battle as Alice
        vm.startPrank(ALICE);
        vm.expectRevert(DefaultMatchmaker.ProposerNotP0.selector);
        matchmaker.proposeBattle(proposal);
    }

    function test_AcceptorNotP1() public {
        ProposedBattle memory proposal = _proposal(ALICE, BOB, _aliceTeamHash());

        // Propose battle as Alice
        vm.startPrank(ALICE);
        bytes32 battleKey = matchmaker.proposeBattle(proposal);

        bytes32 battleIntegrityHash = matchmaker.getBattleProposalIntegrityHash(proposal);
        vm.expectRevert(DefaultMatchmaker.AcceptorNotP1.selector);
        matchmaker.acceptBattle(battleKey, 0, battleIntegrityHash);
    }

    function test_ConfirmerNotP0() public {
        ProposedBattle memory proposal = _proposal(ALICE, BOB, _aliceTeamHash());

        // Propose battle as Alice
        vm.startPrank(ALICE);
        bytes32 battleKey = matchmaker.proposeBattle(proposal);

        // Accept battle as Bob
        vm.startPrank(BOB);
        bytes32 battleIntegrityHash = matchmaker.getBattleProposalIntegrityHash(proposal);
        matchmaker.acceptBattle(battleKey, 0, battleIntegrityHash);

        vm.expectRevert(DefaultMatchmaker.ConfirmerNotP0.selector);
        matchmaker.confirmBattle(battleKey, "", 0);
    }

    function test_BattleChangedBeforeAcceptance() public {
        bytes32 salt = "";
        bytes32 p0TeamHash = _aliceTeamHash();

        ProposedBattle memory proposal = _proposal(ALICE, BOB, p0TeamHash);

        // Propose battle as Alice
        vm.startPrank(ALICE);
        bytes32 battleKey = matchmaker.proposeBattle(proposal);

        // Accept battle as Bob but change parameters to be from expected
        vm.startPrank(BOB);
        proposal.p0TeamHash = salt;
        bytes32 battleIntegrityHash = matchmaker.getBattleProposalIntegrityHash(proposal);
        vm.expectRevert(DefaultMatchmaker.BattleChangedBeforeAcceptance.selector);
        matchmaker.acceptBattle(battleKey, 0, battleIntegrityHash);
    }

    function test_InvalidP0TeamHash() public {
        ProposedBattle memory proposal = _proposal(ALICE, BOB, "");

        // Propose battle as Alice
        vm.startPrank(ALICE);
        bytes32 battleKey = matchmaker.proposeBattle(proposal);

        // Accept battle as Bob
        vm.startPrank(BOB);
        bytes32 battleIntegrityHash = matchmaker.getBattleProposalIntegrityHash(proposal);
        matchmaker.acceptBattle(battleKey, 0, battleIntegrityHash);

        // Accept battle as Alice, provide wrong team index for hash
        vm.startPrank(ALICE);
        vm.expectRevert(DefaultMatchmaker.InvalidP0TeamHash.selector);
        matchmaker.confirmBattle(battleKey, "", 0);
    }

    function test_BattleNotAccepted() public {
        ProposedBattle memory proposal = _proposal(ALICE, BOB, "");

        // Propose battle as Alice
        vm.startPrank(ALICE);
        bytes32 battleKey = matchmaker.proposeBattle(proposal);

        // Attempt to start the battle
        vm.expectRevert(DefaultMatchmaker.BattleNotAccepted.selector);
        matchmaker.confirmBattle(battleKey, "", 0);
    }

    function test_sameBattleKeySameTwoPlayers() public {
        ProposedBattle memory proposal = _proposal(ALICE, BOB, "");

        // Propose battle as Alice
        vm.startPrank(ALICE);
        bytes32 battleKey = matchmaker.proposeBattle(proposal);

        // Propose battle as Bob
        proposal.p0 = BOB;
        proposal.p1 = ALICE;

        vm.startPrank(BOB);
        bytes32 battleKey2 = matchmaker.proposeBattle(proposal);

        // Ensure both keys are the same
        assertEq(battleKey, battleKey2);
    }

    function test_confirmStillFailsIfNoAcceptOnFastBattle() public {
        uint96 p0TeamIndex = 0;

        ProposedBattle memory proposal = _proposal(ALICE, BOB, matchmaker.FAST_BATTLE_SENTINAL_HASH());

        // Propose battle as Alice
        vm.startPrank(ALICE);
        bytes32 battleKey = matchmaker.proposeBattle(proposal);

        // Attempt to confirm battle as Alice
        vm.expectRevert(DefaultMatchmaker.BattleNotAccepted.selector);
        matchmaker.confirmBattle(battleKey, "", p0TeamIndex);
    }

    function test_fastBattleSucceeds() public {
        ProposedBattle memory proposal = _proposal(ALICE, BOB, matchmaker.FAST_BATTLE_SENTINAL_HASH());

        // Propose battle as Alice
        vm.startPrank(ALICE);
        bytes32 battleKey = matchmaker.proposeBattle(proposal);

        // Accept battle as Bob
        vm.startPrank(BOB);
        bytes32 battleIntegrityHash = matchmaker.getBattleProposalIntegrityHash(proposal);
        matchmaker.acceptBattle(battleKey, 0, battleIntegrityHash);

        // Check that the battle has started on the Engine
        (, BattleData memory battleData) = engine.getBattle(battleKey);
        assertEq(battleData.p0, ALICE);
        assertEq(battleData.p1, BOB);

        // Check that Alice and Bob can commit/reveal/reveal to switch to mon index 0
        _sendIn(battleKey);
    }

    function test_fastBattleSucceedsAndNoSubsequentAccept() public {
        ProposedBattle memory proposal = _proposal(ALICE, address(0), matchmaker.FAST_BATTLE_SENTINAL_HASH());

        // Propose battle as Alice
        vm.startPrank(ALICE);
        bytes32 battleKey = matchmaker.proposeBattle(proposal);

        // Accept battle as Bob
        vm.startPrank(BOB);
        bytes32 battleIntegrityHash = matchmaker.getBattleProposalIntegrityHash(proposal);
        matchmaker.acceptBattle(battleKey, 0, battleIntegrityHash);

        // Attempt to accept the battle again as Bob
        vm.expectRevert(DefaultMatchmaker.AlreadyAccepted.selector);
        matchmaker.acceptBattle(battleKey, 0, battleIntegrityHash);
    }

}
