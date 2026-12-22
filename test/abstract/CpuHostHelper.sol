// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import "../../lib/forge-std/src/Test.sol";

import "../../src/Constants.sol";
import "../../src/Enums.sol";
import "../../src/Structs.sol";

import {Engine} from "../../src/Engine.sol";
import {CPU} from "../../src/cpu/CPU.sol";

import {CustomAttack} from "../mocks/CustomAttack.sol";
import {MockGachaRNG} from "../mocks/MockGachaRNG.sol";
import {SeedableTeamRegistry} from "../mocks/SeedableTeamRegistry.sol";
import {TestTypeCalculator} from "../mocks/TestTypeCalculator.sol";

/// @notice Real CPU host and registry over mock moves: ALICE and BOB each own a team and trust the host.
abstract contract CpuHostHelper is Test {
    address constant ALICE = address(0xA11CE);
    address constant BOB = address(0xB0B);
    uint256 constant CATALOG = 9;

    Engine engine;
    SeedableTeamRegistry registry;
    CPU cpu;

    function setUp() public virtual {
        vm.warp(2 days);
        engine = new Engine(GAME_MOVES_PER_MON);
        registry = new SeedableTeamRegistry(GAME_MONS_PER_TEAM, GAME_MOVES_PER_MON, engine, new MockGachaRNG());
        cpu = new CPU(engine, registry, new address[](0));
        address[] memory cpus = new address[](1);
        cpus[0] = address(cpu);
        registry.setWhitelistedOpponents(cpus, new address[](0));

        TestTypeCalculator typeCalc = new TestTypeCalculator();
        uint256[] memory moves = new uint256[](5);
        for (uint256 i; i < moves.length; ++i) {
            moves[i] = uint256(
                uint160(
                    address(
                        new CustomAttack(
                            typeCalc,
                            CustomAttack.Args({
                                TYPE: Type.Fire, BASE_POWER: 200, ACCURACY: 100, STAMINA_COST: 0, PRIORITY: 3
                            })
                        )
                    )
                )
            );
        }
        for (uint256 i; i < CATALOG; ++i) {
            MonStats memory stats = MonStats({
                hp: 100,
                stamina: 5,
                speed: uint32(100 - i),
                attack: 100,
                defense: 10,
                specialAttack: 10,
                specialDefense: 10,
                type1: Type.Fire,
                type2: Type.None,
                critBonus: 0
            });
            registry.createMon(i, stats, moves, new uint256[](0), new bytes32[](0), new bytes32[](0));
        }
        _join(ALICE);
        _join(BOB);
    }

    function _join(address player) internal {
        uint256[] memory ids = new uint256[](4);
        for (uint256 i; i < 4; ++i) {
            ids[i] = i;
        }
        registry.seedTeam(player, ids, new uint8[](4));
        address[] memory makers = new address[](1);
        makers[0] = address(cpu);
        vm.prank(player);
        engine.updateMatchmakers(makers, new address[](0));
    }

    /// @dev Opponent mons 4-7, facet 1, default moves.
    function _setup(uint256 mode) internal pure returns (uint256 setup) {
        for (uint256 i; i < 4; ++i) {
            setup |= ((4 + i) | (1 << 8)) << (24 * i);
        }
        setup |= mode << 112;
    }

    function _start(address player) internal returns (bytes32 battleKey) {
        vm.warp(vm.getBlockTimestamp() + 1);
        vm.prank(player);
        battleKey = cpu.startBattle(_setup(BATTLE_MODE_SINGLES), IRuleset(INLINE_STAMINA_REGEN_RULESET));
        engine.resetCallContext();
        vm.warp(vm.getBlockTimestamp() + 1);
    }

    /// @dev The player's faster lead one-shots everything; the CPU only sends in replacements.
    function _winningStream() internal pure returns (bytes memory moves) {
        moves = _turn(SWITCH_MOVE_INDEX, 0, SWITCH_MOVE_INDEX, 0);
        for (uint16 i; i < 4; ++i) {
            moves = abi.encodePacked(moves, _turn(0, 0, NO_OP_MOVE_INDEX, 0));
            if (i < 3) {
                moves = abi.encodePacked(moves, _turn(NO_OP_MOVE_INDEX, 0, SWITCH_MOVE_INDEX, i + 1));
            }
        }
    }

    function _turn(uint8 m0, uint16 e0, uint8 m1, uint16 e1) internal pure returns (bytes memory) {
        return abi.encodePacked(m0, e0, uint104(7), m1, e1);
    }

    function _play(address player, bytes32 battleKey, bytes memory moves) internal returns (address winner) {
        vm.prank(player);
        winner = cpu.executeGame(battleKey, moves);
        engine.resetCallContext();
    }
}
