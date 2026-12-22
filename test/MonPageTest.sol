// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import "../src/Constants.sol";
import "../src/Enums.sol";
import "../src/Structs.sol";

import {Vm} from "../lib/forge-std/src/Vm.sol";
import {IMatchmaker} from "../src/matchmaker/IMatchmaker.sol";

import {CpuHostHelper} from "./abstract/CpuHostHelper.sol";
import {defaultBattle} from "./abstract/SlotWire.sol";
import {EntryStrikeAbility} from "./mocks/EntryStrikeAbility.sol";

/// @notice The published catalog page: battles read moves and abilities from it, and must not be able to tell.
contract MonPageTest is CpuHostHelper {
    uint256 ability;

    function setUp() public override {
        super.setUp();
        ability = uint256(uint160(address(new EntryStrikeAbility())));
        // Tell the mons apart: rotate the pool, and give every other one an ability.
        for (uint256 i; i < CATALOG; ++i) {
            (MonStats memory stats, uint256[] memory pool,) = registry.getMonData(i);
            uint256[] memory rotated = new uint256[](pool.length);
            for (uint256 j; j < pool.length; ++j) {
                rotated[j] = pool[(i + j) % pool.length];
            }
            registry.modifyMon(i, stats, rotated, pool, _words(i % 2 == 0 ? ability : 0), new uint256[](0));
        }
    }

    function _words(uint256 word) internal pure returns (uint256[] memory out) {
        if (word == 0) {
            return new uint256[](0);
        }
        out = new uint256[](1);
        out[0] = word;
    }

    /// @dev Everything the start tells the world: the stored teams and the start event's data.
    function _startAndRead(uint256 setup) internal returns (bytes32 battleKey, bytes memory teams, bytes memory log) {
        vm.warp(vm.getBlockTimestamp() + 1);
        vm.recordLogs();
        vm.prank(ALICE);
        battleKey = cpu.startBattle(setup, IRuleset(INLINE_STAMINA_REGEN_RULESET));
        engine.resetCallContext();
        vm.warp(vm.getBlockTimestamp() + 1);
        teams = _teams(battleKey);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(engine)) {
                log = logs[i].data;
            }
        }
    }

    function _teams(bytes32 battleKey) internal view returns (bytes memory) {
        (BattleConfigView memory config,) = engine.getBattle(battleKey);
        return abi.encode(config.teams);
    }

    function test_battleIsTheSameWithAndWithoutAPage() public {
        // Loadouts: default, lanes 1-4, two lanes, and one naming an empty lane.
        uint8[4] memory loadouts = [0, 0x1E, 0x11, 0xA1];
        for (uint256 mode; mode < 2; ++mode) {
            uint256 setup = _setup(mode);
            for (uint256 i; i < 4; ++i) {
                setup |= uint256(loadouts[i]) << (24 * i + 16);
            }
            (, bytes memory teams, bytes memory log) = _startAndRead(setup);
            assertEq(registry.monPage(), address(0));
            registry.publishMonPage();
            (bytes32 paged, bytes memory pagedTeams, bytes memory pagedLog) = _startAndRead(setup);
            assertEq(pagedTeams, teams);
            assertEq(pagedLog, log);

            (, uint256[] memory pool,) = registry.getMonData(5);
            assertEq(engine.getMoveForMonForBattle(paged, 1, 1, 3), pool[4]);
            assertEq(engine.getMoveForMonForBattle(paged, 1, 1, 4), 0, "past the last lane");
            // Clear it again for the next mode.
            registry.modifyMon(
                0, registry.getMonStats(0), new uint256[](0), new uint256[](0), new uint256[](0), new uint256[](0)
            );
        }
    }

    function test_pagedGamePlaysTheSame() public {
        _play(ALICE, _start(ALICE), _winningStream()); // so both compared games reuse a row
        bytes32 plain = _start(ALICE);
        address winner = _play(ALICE, plain, _winningStream());
        (BattleConfigView memory before,) = engine.getBattle(plain);
        registry.publishMonPage();
        bytes32 paged = _start(ALICE);
        assertEq(_play(ALICE, paged, _winningStream()), winner);
        (BattleConfigView memory later,) = engine.getBattle(paged);
        assertEq(abi.encode(later.monStates), abi.encode(before.monStates));
        assertEq(abi.encode(later.teams), abi.encode(before.teams));
    }

    /// @dev Editing a mon drops the page until it is published again; battles under way keep the kit they started with.
    function test_editsNeverServeAStalePage() public {
        registry.publishMonPage();
        bytes32 live = _start(ALICE);
        bytes memory before = _teams(live);

        (MonStats memory stats, uint256[] memory pool,) = registry.getMonData(4);
        uint256[] memory removed = _words(pool[0]);
        registry.modifyMon(4, stats, new uint256[](0), removed, new uint256[](0), _words(ability));
        assertEq(registry.monPage(), address(0));
        bytes32 unpublished = _start(BOB);
        assertEq(engine.getMoveForMonForBattle(unpublished, 1, 0, 0), pool[1]);

        registry.publishMonPage();
        bytes32 republished = _start(BOB);
        assertEq(engine.getMoveForMonForBattle(republished, 1, 0, 0), pool[1]);
        assertEq(_teams(live), before);

        registry.createMon(CATALOG, stats, pool, new uint256[](0), new bytes32[](0), new bytes32[](0));
        assertEq(registry.monPage(), address(0), "a new mon isn't on the old page");
    }

    /// @dev Multi's ally mons sit in roster lanes 4-7.
    function test_multiReadsAllyMonsFromThePage() public {
        address[4] memory seats = [ALICE, BOB, makeAddr("p2"), makeAddr("p3")];
        address[] memory makers = new address[](1);
        makers[0] = address(this);
        for (uint256 i; i < 4; ++i) {
            if (i > 1) {
                uint256[] memory ids = new uint256[](4);
                for (uint256 j; j < 4; ++j) {
                    ids[j] = (i + j) % CATALOG;
                }
                registry.seedTeam(seats[i], ids, new uint8[](4));
            }
            vm.prank(seats[i]);
            engine.updateMatchmakers(makers, new address[](0));
        }
        bytes[2] memory teams;
        for (uint256 i; i < 2; ++i) {
            Battle memory battle =
                defaultBattle(seats[0], seats[1], registry, address(this), IMatchmaker(address(this)));
            (battle.p2, battle.p3) = (seats[2], seats[3]);
            (bytes32 battleKey,) = engine.computePartyKey(seats[0], seats[1], seats[2], seats[3]);
            engine.startBattleWithMode(battle, BATTLE_MODE_MULTI);
            engine.resetCallContext();
            teams[i] = _teams(battleKey);
            registry.publishMonPage();
        }
        assertEq(teams[1], teams[0]);
    }

    function test_onlyOwnerPublishes() public {
        vm.prank(ALICE);
        vm.expectRevert();
        registry.publishMonPage();
    }
}
