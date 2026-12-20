// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {Test} from "forge-std/Test.sol";

import {BATTLE_MODE_DOUBLES, GAME_MONS_PER_TEAM, GAME_MOVES_PER_MON, SWITCH_MOVE_INDEX} from "../../src/Constants.sol";
import {Engine} from "../../src/Engine.sol";
import {MonStateIndexName, Type} from "../../src/Enums.sol";
import {IRuleset} from "../../src/IRuleset.sol";
import {Battle, Mon, MonStats} from "../../src/Structs.sol";
import {IMatchmaker} from "../../src/matchmaker/IMatchmaker.sol";
import {IMoveSet} from "../../src/moves/IMoveSet.sol";

import {TestTeamRegistry} from "../mocks/TestTeamRegistry.sol";
import {TestTypeCalculator} from "../mocks/TestTypeCalculator.sol";
import {defaultBattle, sideWord} from "./SlotWire.sol";

/// @dev Shared plumbing for 2-slot (Doubles / Multi) engine tests that drive the Engine directly:
///      this contract is the matchmaker and the move manager, so every turn's salts are chosen by
///      the test. Wire-format helpers live in `SlotWire.sol`; this base adds the mock-mon builders,
///      battle start, the per-side turn word, and HP / stamina reads.
abstract contract DoublesHelper is Test {
    address constant ALICE = address(0x1);
    address constant BOB = address(0x2);

    // Absolute slots
    uint256 constant A0 = 0;
    uint256 constant A1 = 1;
    uint256 constant B0 = 2;
    uint256 constant B1 = 3;

    Engine engine;
    TestTeamRegistry registry;
    TestTypeCalculator typeCalc;
    bytes32 battleKey;

    /// @dev Deploys the engine, registry and type calculator (in that order, so later deployments
    ///      keep their addresses) and approves this contract as matchmaker for ALICE and BOB.
    function _setUpDoubles() internal {
        engine = new Engine(GAME_MONS_PER_TEAM, GAME_MOVES_PER_MON);
        registry = new TestTeamRegistry();
        typeCalc = new TestTypeCalculator();
        _approveThisMatchmaker(ALICE);
        _approveThisMatchmaker(BOB);
    }

    function _approveThisMatchmaker(address seat) internal {
        address[] memory toAdd = new address[](1);
        toAdd[0] = address(this);
        vm.prank(seat);
        engine.updateMatchmakers(toAdd, new address[](0));
    }

    // --- mock mons ----------------------------------------------------------

    /// @dev Default mock stats: stamina 5, every combat stat 10, Air/None (neutral into the Fire
    ///      mock attacks). Callers overwrite the fields they vary.
    function _stats(uint32 hp, uint32 speed) internal pure returns (MonStats memory) {
        return MonStats({
            hp: hp,
            stamina: 5,
            speed: speed,
            attack: 10,
            defense: 10,
            specialAttack: 10,
            specialDefense: 10,
            type1: Type.Air,
            type2: Type.None,
            critBonus: 0
        });
    }

    function _mon(MonStats memory stats, uint256[] memory moves, uint256 ability) internal pure returns (Mon memory) {
        return Mon({stats: stats, ability: ability, moves: moves});
    }

    function _moves(IMoveSet move0) internal pure returns (uint256[] memory moves) {
        moves = new uint256[](1);
        moves[0] = uint256(uint160(address(move0)));
    }

    /// @dev `move1` may be `address(0)` for an empty second slot.
    function _moves(IMoveSet move0, IMoveSet move1) internal pure returns (uint256[] memory moves) {
        moves = new uint256[](2);
        moves[0] = uint256(uint160(address(move0)));
        moves[1] = uint256(uint160(address(move1)));
    }

    /// @dev Default stats, one move, no ability. `view` so a suite can override it with a kit
    ///      that reads its own deployed moves/abilities.
    function _mkMon(uint32 hp, uint32 speed, IMoveSet move0) internal view virtual returns (Mon memory) {
        return _mon(_stats(hp, speed), _moves(move0), 0);
    }

    // --- battle start -------------------------------------------------------

    function _startDoubles(Mon[] memory aTeam, Mon[] memory bTeam) internal {
        _startWithMode(aTeam, bTeam, IRuleset(address(0)), BATTLE_MODE_DOUBLES);
    }

    function _startDoubles(Mon[] memory aTeam, Mon[] memory bTeam, IRuleset ruleset) internal {
        _startWithMode(aTeam, bTeam, ruleset, BATTLE_MODE_DOUBLES);
    }

    /// @dev ALICE vs BOB in `battleMode`. Warps one second: game over in the start block reverts.
    function _startWithMode(Mon[] memory aTeam, Mon[] memory bTeam, IRuleset ruleset, uint8 battleMode) internal {
        registry.setTeam(ALICE, aTeam);
        registry.setTeam(BOB, bTeam);
        Battle memory battle = defaultBattle(ALICE, BOB, registry, address(this), IMatchmaker(address(this)));
        battle.ruleset = ruleset;
        (battleKey,) = engine.computeBattleKey(ALICE, BOB);
        engine.startBattleWithMode(battle, battleMode);
        vm.warp(vm.getBlockTimestamp() + 1);
    }

    // --- turns --------------------------------------------------------------

    /// @dev Salt carried by every `_side` word. Suites override it to keep their recorded rng.
    function _sideSalt() internal pure virtual returns (uint104) {
        return uint104(0xABCDEF);
    }

    function _side(uint8 m0, uint16 e0, uint8 m1, uint16 e1) internal pure returns (uint256) {
        return sideWord(m0, e0, m1, e1, _sideSalt());
    }

    /// @dev Turn 0: each side sends roster mons 0 and 1 into slots 0 and 1.
    function _turn0Leads() internal {
        engine.executeWithSlotMoves(
            battleKey,
            _side(SWITCH_MOVE_INDEX, 0, SWITCH_MOVE_INDEX, 1),
            _side(SWITCH_MOVE_INDEX, 0, SWITCH_MOVE_INDEX, 1)
        );
    }

    // --- reads --------------------------------------------------------------

    function _hp(uint256 side, uint256 monIndex) internal view returns (int32) {
        return engine.getMonStateForBattle(battleKey, side, monIndex, MonStateIndexName.Hp);
    }

    function _stamina(uint256 side, uint256 monIndex) internal view returns (int32) {
        return engine.getMonStateForBattle(battleKey, side, monIndex, MonStateIndexName.Stamina);
    }
}
