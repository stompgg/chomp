// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {Test} from "forge-std/Test.sol";

import {GAME_MONS_PER_TEAM, GAME_MOVES_PER_MON, SWITCH_MOVE_INDEX} from "../src/Constants.sol";
import {Engine} from "../src/Engine.sol";
import {Type} from "../src/Enums.sol";
import {Mon, MonStats} from "../src/Structs.sol";
import {IMatchmaker} from "../src/matchmaker/IMatchmaker.sol";

import {defaultBattle} from "./abstract/SlotWire.sol";
import {ForceSwitchMove} from "./mocks/ForceSwitchMove.sol";
import {TestTeamRegistry} from "./mocks/TestTeamRegistry.sol";

/// @notice Teams smaller than the Engine's default size: no switch path may reach a lane past the team.
contract SmallTeamTest is Test {
    address constant ALICE = address(0x1);
    address constant BOB = address(0x2);

    Engine engine;
    bytes32 battleKey;

    function setUp() public {
        engine = new Engine(GAME_MONS_PER_TEAM, GAME_MOVES_PER_MON);
        TestTeamRegistry registry = new TestTeamRegistry();
        address[] memory makers = new address[](1);
        makers[0] = address(this);
        vm.prank(ALICE);
        engine.updateMatchmakers(makers, new address[](0));
        vm.prank(BOB);
        engine.updateMatchmakers(makers, new address[](0));

        uint256[] memory moves = new uint256[](1);
        moves[0] = uint256(
            uint160(address(new ForceSwitchMove(ForceSwitchMove.Args({TYPE: Type.Fire, STAMINA_COST: 0, PRIORITY: 3}))))
        );
        Mon[] memory team = new Mon[](2);
        for (uint256 i; i < 2; ++i) {
            team[i] = Mon({
                stats: MonStats({
                    hp: 100,
                    stamina: 5,
                    speed: 10,
                    attack: 10,
                    defense: 10,
                    specialAttack: 10,
                    specialDefense: 10,
                    type1: Type.Fire,
                    type2: Type.None,
                    critBonus: 0
                }),
                ability: 0,
                moves: moves
            });
        }
        registry.setTeam(ALICE, team);
        registry.setTeam(BOB, team);
        (battleKey,) = engine.computeBattleKey(ALICE, BOB);
        engine.startBattle(defaultBattle(ALICE, BOB, registry, address(this), IMatchmaker(address(this))));
        engine.executeWithMoves(battleKey, SWITCH_MOVE_INDEX, 1, 0, SWITCH_MOVE_INDEX, 2, 0);
        engine.resetCallContext();
    }

    function test_switchPastTheTeamIsInvalid() public {
        assertTrue(engine.validatePlayerMoveForBattle(battleKey, SWITCH_MOVE_INDEX, 0, 1));
        assertFalse(engine.validatePlayerMoveForBattle(battleKey, SWITCH_MOVE_INDEX, 0, 2));
    }

    function test_forcedSwitchPastTheTeamIsIgnored() public {
        // ForceSwitchMove payload: bit 0 = side, bits 1+ = target lane. Alice drags Bob to lane 2.
        engine.executeWithMoves(battleKey, 0, 1, uint16(1 | (2 << 1)), 0, 2, uint16(1 | (2 << 1)));
        assertEq(engine.getActiveSlots(battleKey)[2], 0);
    }
}
