// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import "../lib/forge-std/src/Test.sol";

import "../src/Constants.sol";
import "../src/Enums.sol";
import "../src/Structs.sol";

import {Engine} from "../src/Engine.sol";
import {CPU} from "../src/cpu/CPU.sol";
import {GachaTeamRegistry} from "../src/game-layer/GachaTeamRegistry.sol";
import {SimplePM} from "../src/hooks/SimplePM.sol";
import {IMatchmaker} from "../src/matchmaker/IMatchmaker.sol";

import {defaultBattle} from "./abstract/SlotWire.sol";
import {CustomAttack} from "./mocks/CustomAttack.sol";
import {MockGachaRNG} from "./mocks/MockGachaRNG.sol";
import {SeedableTeamRegistry} from "./mocks/SeedableTeamRegistry.sol";
import {TestTypeCalculator} from "./mocks/TestTypeCalculator.sol";

/// @notice Starting a CPU battle on the real host and registry, and the storage row each player reuses for them.
contract CPUStartTest is Test {
    address constant ALICE = address(0xA11CE);
    address constant BOB = address(0xB0B);
    uint256 constant CATALOG = 9;

    Engine engine;
    SeedableTeamRegistry registry;
    CPU cpu;

    function setUp() public {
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

    function test_setupReachesTheBattle() public {
        uint256 setup = _setup(BATTLE_MODE_DOUBLES);
        setup |= uint256(0x17) << 16; // opponent slot 0 takes catalog lanes 0, 1, 2 and 4
        vm.prank(ALICE);
        bytes32 battleKey = cpu.startBattle(setup, IRuleset(INLINE_STAMINA_REGEN_RULESET));
        engine.resetCallContext();

        (BattleConfigView memory config, BattleData memory data) = engine.getBattle(battleKey);
        assertEq(data.p0, ALICE);
        assertEq(data.p1, address(cpu));
        assertTrue(data.isTwoSlotMode);
        assertEq(config.moveManager, address(cpu));
        assertEq(address(config.rngOracle), address(0));
        (, uint256[] memory catalogMoves,) = registry.getMonData(4);
        assertEq(config.teams[1][0].moves[3], catalogMoves[4]);
        (Mon[] memory mine, Mon[] memory theirs,,) =
            registry.getTeams(ALICE, 0, address(cpu), uint16(uint160(ALICE)));
        assertEq(abi.encode(config.teams[0]), abi.encode(mine));
        assertEq(abi.encode(config.teams[1]), abi.encode(theirs));
    }

    function test_badSetupsRevert() public {
        uint256[2] memory bad = [_setup(BATTLE_MODE_MULTI), _setup(BATTLE_MODE_SINGLES) | (1 << 120)];
        for (uint256 i; i < bad.length; ++i) {
            vm.prank(ALICE);
            vm.expectRevert(CPU.InvalidSetup.selector);
            cpu.startBattle(bad[i], IRuleset(address(0)));
        }
    }

    function test_replacedBattleIsInertAndHasNoWinner() public {
        bytes32 old = _start(ALICE);
        _play(ALICE, old, _turn(SWITCH_MOVE_INDEX, 1, SWITCH_MOVE_INDEX, 0));
        bytes32 current = _start(ALICE);
        assertTrue(old != current, "battle keys stay unique");
        assertEq(engine.getStorageKey(old), old, "the old battle no longer reaches the player's row");
        assertEq(engine.getBattleContext(old).startTimestamp, 0);

        vm.warp(vm.getBlockTimestamp() + 1 days);
        vm.prank(ALICE);
        vm.expectRevert(Engine.WrongCaller.selector);
        cpu.executeGame(old, _winningStream());
        vm.expectRevert(Engine.BattleReplaced.selector);
        engine.end(old);
        vm.prank(ALICE);
        vm.expectRevert(Engine.BattleReplaced.selector);
        engine.forfeit(old);
        engine.resetCallContext();
        assertEq(engine.getWinner(old), address(0));

        assertEq(engine.getTurnIdForBattleState(current), 0, "the new battle starts from its first turn");
        assertEq(_play(ALICE, current, _winningStream()), ALICE);
        assertEq(engine.getWinner(old), address(0));
    }

    function test_finishedBattleStaysReadableUntilTheNextStart() public {
        bytes32 first = _start(ALICE);
        assertEq(_play(ALICE, first, _winningStream()), ALICE);
        assertEq(engine.getKOBitmap(first, 1), 0xF, "final state readable");

        vm.prank(ALICE);
        vm.expectRevert(Engine.GameAlreadyOver.selector);
        engine.forfeit(first);
        vm.prank(address(cpu));
        vm.expectRevert(Engine.GameAlreadyOver.selector);
        engine.executeWithMoves(first, 0, 0, 0, 0, 0, 0);
        engine.resetCallContext();

        bytes32 second = _start(ALICE);
        assertEq(engine.getWinner(first), ALICE, "a finished battle keeps its winner");
        assertEq(engine.getKOBitmap(second, 1), 0, "nothing carries over");
        assertEq(engine.getMonStateForBattle(second, 1, 0, MonStateIndexName.Hp), 0);
    }

    function test_rowsAreReusedAndPerPlayer() public {
        bytes32 a1 = _start(ALICE);
        bytes32 row = engine.getStorageKey(a1);
        bytes32 b1 = _start(BOB);
        assertTrue(engine.getStorageKey(b1) != row, "another player's start leaves the battle alone");
        assertEq(_play(ALICE, a1, _winningStream()), ALICE);
        assertEq(engine.getStorageKey(_start(ALICE)), row, "same row next time");
        assertTrue(row != bytes32(uint256(uint160(ALICE))), "campaign runs keep their own row");
    }

    /// @dev PvP is never replaced, and never picks up a player's CPU row.
    function test_pvpKeepsItsOwnStorage() public {
        address[] memory makers = new address[](1);
        makers[0] = address(this);
        vm.prank(ALICE);
        engine.updateMatchmakers(makers, new address[](0));
        vm.prank(BOB);
        engine.updateMatchmakers(makers, new address[](0));

        bytes32 cpuGame = _start(ALICE);
        _play(ALICE, cpuGame, _winningStream());
        (bytes32 pvp,) = engine.computeBattleKey(ALICE, BOB);
        engine.startBattle(defaultBattle(ALICE, BOB, registry, address(this), IMatchmaker(address(this))));
        engine.resetCallContext();
        assertEq(engine.getStorageKey(pvp), pvp, "the finished CPU row was not pooled");

        uint256 started = engine.getBattleContext(pvp).startTimestamp;
        _start(ALICE);
        assertEq(engine.getBattleContext(pvp).startTimestamp, started, "a CPU start leaves PvP alone");
        vm.prank(ALICE);
        engine.forfeit(pvp);
        assertEq(engine.getWinner(pvp), BOB);
    }

    function test_replacedBattleRefundsBets() public {
        SimplePM pm = new SimplePM(engine);
        bytes32 old = _start(ALICE);
        address[] memory bettors = new address[](2);
        (bettors[0], bettors[1]) = (makeAddr("backs player"), makeAddr("backs cpu"));
        for (uint256 i; i < 2; ++i) {
            vm.deal(bettors[i], 1 ether);
            vm.prank(bettors[i]);
            pm.buyShares{value: 1 ether}(old, i == 0);
        }
        vm.expectRevert(abi.encodeWithSelector(SimplePM.GameNotOver.selector, old));
        pm.claimShares(old, bettors);

        _start(ALICE);
        pm.claimShares(old, bettors);
        assertEq(bettors[0].balance, 1 ether);
        assertEq(bettors[1].balance, 1 ether);
        pm.claimShares(old, bettors);
        assertEq(address(pm).balance, 0, "paid once");
    }
}
