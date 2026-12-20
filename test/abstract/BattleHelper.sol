// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import "../../src/Structs.sol";

import {SWITCH_MOVE_INDEX} from "../../src/Constants.sol";
import {Engine} from "../../src/Engine.sol";
import {IEngineHook} from "../../src/IEngineHook.sol";
import {ITeamRegistry} from "../../src/game-layer/ITeamRegistry.sol";
import {DefaultMatchmaker} from "../../src/matchmaker/DefaultMatchmaker.sol";
import {IRandomnessOracle} from "../../src/rng/IRandomnessOracle.sol";

import {Test} from "forge-std/Test.sol";

abstract contract BattleHelper is Test {
    address constant ALICE = address(0x1);
    address constant BOB = address(0x2);

    /// @dev One full singles turn. This contract is every battle's move manager. Foundry runs a whole test in
    ///      one transaction, so the Engine's transient state is cleared by hand after each call.
    function _playTurn(
        Engine engine,
        bytes32 battleKey,
        uint8 aliceMove,
        uint8 bobMove,
        uint16 aliceExtra,
        uint16 bobExtra
    ) internal {
        vm.stopPrank();
        engine.executeWithMoves(battleKey, aliceMove, 0, aliceExtra, bobMove, 0, bobExtra);
        engine.resetCallContext();
    }

    /// @dev The forced switch after a KO, for whichever side the Engine is waiting on.
    function _playForcedSwitch(Engine engine, bytes32 battleKey, uint16 mon) internal {
        vm.stopPrank();
        engine.executeWithSingleMove(battleKey, SWITCH_MOVE_INDEX, 0, mon);
        engine.resetCallContext();
    }

    function _startBattle(
        Engine engine,
        IRandomnessOracle rngOracle,
        ITeamRegistry defaultRegistry,
        DefaultMatchmaker matchmaker
    ) internal returns (bytes32) {
        return _startBattle(engine, rngOracle, defaultRegistry, matchmaker, new IEngineHook[](0));
    }

    function _startBattle(
        Engine engine,
        IRandomnessOracle rngOracle,
        ITeamRegistry defaultRegistry,
        DefaultMatchmaker matchmaker,
        IEngineHook[] memory engineHooks
    ) internal returns (bytes32) {
        return _startBattle(engine, rngOracle, defaultRegistry, matchmaker, engineHooks, IRuleset(address(0)));
    }

    function _startBattle(
        Engine engine,
        IRandomnessOracle rngOracle,
        ITeamRegistry defaultRegistry,
        DefaultMatchmaker matchmaker,
        IEngineHook[] memory engineHooks,
        IRuleset ruleset
    ) internal returns (bytes32) {
        // Both players authorize the matchmaker
        vm.startPrank(ALICE);
        address[] memory makersToAdd = new address[](1);
        makersToAdd[0] = address(matchmaker);
        address[] memory makersToRemove = new address[](0);
        engine.updateMatchmakers(makersToAdd, makersToRemove);

        vm.startPrank(BOB);
        engine.updateMatchmakers(makersToAdd, makersToRemove);

        // Compute p0 team hash
        bytes32 salt = "";
        uint96 p0TeamIndex = 0;
        uint256[] memory p0TeamIndices = defaultRegistry.getMonRegistryIndicesForTeam(ALICE, p0TeamIndex);
        bytes32 p0TeamHash = keccak256(abi.encodePacked(salt, p0TeamIndex, p0TeamIndices));

        // Create proposal
        ProposedBattle memory proposal = ProposedBattle({
            p0: ALICE,
            p0TeamIndex: 0,
            p0TeamHash: p0TeamHash,
            p1: BOB,
            p1TeamIndex: 0,
            teamRegistry: defaultRegistry,
            rngOracle: rngOracle,
            ruleset: ruleset,
            engineHooks: engineHooks,
            moveManager: address(this),
            matchmaker: matchmaker
        });

        // Propose battle
        vm.startPrank(ALICE);
        bytes32 battleKey = matchmaker.proposeBattle(proposal);

        // Accept battle
        bytes32 battleIntegrityHash = matchmaker.getBattleProposalIntegrityHash(proposal);
        vm.startPrank(BOB);
        matchmaker.acceptBattle(battleKey, 0, battleIntegrityHash);

        // Confirm and start battle
        vm.startPrank(ALICE);
        matchmaker.confirmBattle(battleKey, salt, p0TeamIndex);

        return battleKey;
    }

    function _createMon() internal pure returns (Mon memory) {
        return Mon({
            stats: MonStats({
                hp: 1,
                stamina: 10,
                speed: 1,
                attack: 1,
                defense: 1,
                specialAttack: 1,
                specialDefense: 1,
                type1: Type.Yin,
                type2: Type.None,
                critBonus: 0
            }),
            moves: new uint256[](0),
            ability: 0
        });
    }

    /// @dev Layout used by `test/mocks/StatBoostsMove.sol`:
    /// `[boostAmount:8 (signed) | statIndex:4 | monIndex:3 | playerIndex:1]`
    // Packs StatBoostsMove's payload into the 12-bit extraData budget:
    // [boostAmount:7 | statIndex:3 | monIndex:2]. The boost always targets the submitter's
    // own side (the mock reads the side from its attackerPlayerIndex param).
    function _packStatBoost(uint256 monIndex, uint256 statIndex, int32 boostAmount) internal pure returns (uint16) {
        return uint16((monIndex & 0x3) | ((statIndex & 0x7) << 2) | ((uint256(uint32(boostAmount)) & 0x7F) << 5));
    }
}
