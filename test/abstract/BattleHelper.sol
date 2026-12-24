// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import "../../src/Structs.sol";

import {SWITCH_MOVE_INDEX} from "../../src/Constants.sol";
import {Engine} from "../../src/Engine.sol";
import {IEngineHook} from "../../src/IEngineHook.sol";
import {ITeamRegistry} from "../../src/game-layer/ITeamRegistry.sol";
import {IMatchmaker} from "../../src/matchmaker/IMatchmaker.sol";
import {IRandomnessOracle} from "../../src/rng/IRandomnessOracle.sol";
import {defaultBattle} from "./SlotWire.sol";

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

    function _startBattle(Engine engine, IRandomnessOracle rngOracle, ITeamRegistry registry)
        internal
        returns (bytes32)
    {
        return _startBattle(engine, rngOracle, registry, new IEngineHook[](0), IRuleset(address(0)));
    }

    /// @dev ALICE vs BOB with their registered teams, moves coming from this contract.
    function _startBattle(
        Engine engine,
        IRandomnessOracle rngOracle,
        ITeamRegistry registry,
        IEngineHook[] memory engineHooks,
        IRuleset ruleset
    ) internal returns (bytes32) {
        return _startBattle(engine, rngOracle, registry, engineHooks, ruleset, ALICE, BOB, address(this));
    }

    /// @dev This contract is the matchmaker; both players approve it first.
    function _startBattle(
        Engine engine,
        IRandomnessOracle rngOracle,
        ITeamRegistry registry,
        IEngineHook[] memory engineHooks,
        IRuleset ruleset,
        address p0,
        address p1,
        address moveManager
    ) internal returns (bytes32 battleKey) {
        vm.stopPrank();
        address[] memory approve = new address[](1);
        approve[0] = address(this);
        vm.prank(p0);
        engine.updateMatchmakers(approve, new address[](0));
        vm.prank(p1);
        engine.updateMatchmakers(approve, new address[](0));

        Battle memory battle = defaultBattle(p0, p1, registry, moveManager, IMatchmaker(address(this)));
        (battle.rngOracle, battle.ruleset, battle.engineHooks) = (rngOracle, ruleset, engineHooks);
        (battleKey,) = engine.computeBattleKey(p0, p1);
        engine.startBattle(battle);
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
