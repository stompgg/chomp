// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {Test} from "forge-std/Test.sol";

import "../src/Constants.sol";
import {MonStateIndexName, Type} from "../src/Enums.sol";
import {IEngine} from "../src/IEngine.sol";
import {BattleEndContext, Mon, MonState, MonStats, StatDelta} from "../src/Structs.sol";
import {GachaTeamRegistry} from "../src/game-layer/GachaTeamRegistry.sol";
import {MonRegistry} from "../src/game-layer/MonRegistry.sol";
import {Quests} from "../src/game-layer/Quests.sol";
import {EnumerableSetLib} from "../src/lib/EnumerableSetLib.sol";
import {IGachaRNG} from "../src/rng/IGachaRNG.sol";

/// @dev Exposes the quest evaluator and hands out mons without rolling for them.
contract RegistryProbe is GachaTeamRegistry {
    using EnumerableSetLib for *;

    constructor(IEngine engine) GachaTeamRegistry(4, 4, engine, IGachaRNG(address(0)), GachaTeamRegistry(address(0))) {}

    function give(address player, uint256[] memory ids) external {
        for (uint256 i; i < ids.length; ++i) {
            monsOwned[player].add(ids[i]);
        }
    }

    function extract(Op op, uint256 arg, BattleEndContext memory ctx, uint256 seat) external view returns (int256) {
        return _extract(uint8(op), uint16(arg), ctx, seat, bytes32(0));
    }

    function passes(BattleEndContext memory ctx) external view returns (bool) {
        return _evalActiveQuest(ctx, 0, bytes32(0), 0, 1);
    }
}

/// @notice The registry's rules as tables: every quest opcode and comparison, every facet, and bulk writes that
///         span storage buckets (16 mons each).
contract RegistryRulesTest is Test {
    address constant ALICE = address(0x1);
    address constant BOB = address(0x2);
    address constant CARL = address(0x3);
    address constant DANA = address(0x4);
    address constant ENGINE = address(0xE);

    RegistryProbe registry;
    uint256[] ids; // ALICE's mons, one or two per bucket and not in order

    function setUp() public {
        vm.warp(2 days);
        registry = new RegistryProbe(IEngine(ENGINE));
        uint256[] memory abilities = new uint256[](1);
        abilities[0] = 0xAB;
        for (uint256 i; i < 40; ++i) {
            registry.createMon(i, _stats(), _moves(i, 5), abilities, new bytes32[](0), new bytes32[](0));
        }
        ids = [uint256(33), 2, 17, 5];
        registry.give(ALICE, ids);
        vm.prank(ALICE);
        registry.createTeam(ids);

        address[] memory self = new address[](1);
        self[0] = address(this);
        registry.setAssigners(self, new address[](0));
    }

    /// @dev Every stat differs, so a delta on the wrong one shows.
    function _stats() internal pure returns (MonStats memory) {
        return MonStats({
            hp: 1000,
            stamina: 5,
            speed: 600,
            attack: 200,
            defense: 400,
            specialAttack: 300,
            specialDefense: 500,
            type1: Type.Fire,
            type2: Type.None,
            critBonus: 0
        });
    }

    function _moves(uint256 mon, uint256 count) internal pure returns (uint256[] memory moves) {
        moves = new uint256[](count);
        for (uint256 i; i < count; ++i) {
            moves[i] = _move(mon, i);
        }
    }

    function _move(uint256 mon, uint256 lane) internal pure returns (uint256) {
        return 0x1000 + mon * 16 + lane;
    }

    /// @dev Exp per mon of `ids`: levels 12, 2, 5, 0.
    function _levelUp() internal {
        uint256[] memory exp = new uint256[](4);
        (exp[0], exp[1], exp[2]) = (180, 12, 40);
        registry.assignExp(ALICE, ids, exp);
    }

    // --- quests -------------------------------------------------------------

    function _ctx() internal pure returns (BattleEndContext memory ctx) {
        ctx.p0 = ALICE;
        ctx.p1 = BOB;
        ctx.turnId = 7;
        ctx.p0KOBitmap = 0x0A; // mons 1 and 3
        ctx.p1KOBitmap = 0x01;
        ctx.p0ActiveMonIndex = 2;
        ctx.p1ActiveMonIndex = 3;
    }

    function test_questOpcodes() public {
        _levelUp();
        uint8[] memory facets = new uint8[](4);
        (uint16 unlocked,) = registry.getFacetData(ALICE, 2);
        facets[0] = 12;
        facets[1] = _lowestFacet(unlocked);
        vm.prank(ALICE);
        registry.assignFacets(ids, facets);

        BattleEndContext memory ctx = _ctx();
        _check(Quests.Op.TURNS, 0, ctx, 0, 7);
        _check(Quests.Op.ALIVE_COUNT, 0, ctx, 0, 2);
        _check(Quests.Op.ALIVE_COUNT, 0, ctx, 1, 3);
        _check(Quests.Op.HAS_MON_ID, 17, ctx, 0, 1);
        _check(Quests.Op.HAS_MON_ID, 3, ctx, 0, 0);
        _check(Quests.Op.MON_LEVEL, 33, ctx, 0, 12);
        _check(Quests.Op.MON_LEVEL, 17, ctx, 0, 5);
        _check(Quests.Op.MON_FACET, 33, ctx, 0, 12);
        _check(Quests.Op.MON_FACET, 17, ctx, 0, 0);
        _check(Quests.Op.MON_KO_AT_SLOT, 1, ctx, 0, 1);
        _check(Quests.Op.MON_KO_AT_SLOT, 2, ctx, 0, 0);
        _check(Quests.Op.MON_ALIVE_AT_SLOT, 1, ctx, 0, 0);
        _check(Quests.Op.MON_ALIVE_AT_SLOT, 2, ctx, 0, 1);
        _check(Quests.Op.ACTIVE_SLOT_INDEX, 0, ctx, 0, 2);
        _check(Quests.Op.ACTIVE_SLOT_INDEX, 0, ctx, 1, 3);
        _check(Quests.Op.MIN_LEVEL, 0, ctx, 0, 0);
        _check(Quests.Op.MAX_LEVEL, 0, ctx, 0, 12);
        _check(Quests.Op.FACET_COUNT, 0, ctx, 0, 2);

        _mockState(0, 3, MonStateIndexName.Stamina, -4);
        _check(Quests.Op.MON_STATE, 3 << 4 | uint256(MonStateIndexName.Stamina), ctx, 0, -4);
        _mockHpDeltas(4);
        _check(Quests.Op.MIN_HP_DELTA, 0, ctx, 0, -50);
        _check(Quests.Op.MAX_HP_DELTA, 0, ctx, 0, 0);
    }

    /// @dev In Multi each seat sees its own half of the side: [p0, p2, p1, p3].
    function test_questOpcodes_multiSeats() public {
        BattleEndContext memory ctx = _ctx();
        ctx.isMultiMode = true;
        (ctx.p2, ctx.p3) = (CARL, DANA);
        ctx.p0KOBitmap = 0x71; // p0 lost mon 0; p2 lost mons 0-2
        ctx.p1KOBitmap = 0x80; // p3 lost mon 3
        (ctx.p0ActiveMonIndex, ctx.p0ActiveMonExtIndex) = (1, 7);
        (ctx.p1ActiveMonIndex, ctx.p1ActiveMonExtIndex) = (2, uint8(EMPTY_ACTIVE_LANE));

        int256[4] memory alive = [int256(3), 1, 4, 3];
        int256[4] memory active = [int256(1), 3, 2, -1];
        for (uint256 seat; seat < 4; ++seat) {
            _check(Quests.Op.ALIVE_COUNT, 0, ctx, seat, alive[seat]);
            _check(Quests.Op.ACTIVE_SLOT_INDEX, 0, ctx, seat, active[seat]);
            int32 value = int32(int256(seat) + 11);
            _mockState(seat >> 1, (seat & 1) * 4 + 2, MonStateIndexName.Hp, value);
            _check(Quests.Op.MON_STATE, 2 << 4 | uint256(MonStateIndexName.Hp), ctx, seat, value);
        }
        _mockHpDeltas(8);
        _check(Quests.Op.MIN_HP_DELTA, 0, ctx, 0, -50);
        _check(Quests.Op.MAX_HP_DELTA, 0, ctx, 0, 0);
        _check(Quests.Op.MIN_HP_DELTA, 0, ctx, 1, -90);
        _check(Quests.Op.MAX_HP_DELTA, 0, ctx, 1, -60);
    }

    function _check(Quests.Op op, uint256 arg, BattleEndContext memory ctx, uint256 seat, int256 want) internal view {
        assertEq(
            registry.extract(op, arg, ctx, seat),
            want,
            string.concat("op ", vm.toString(uint256(op)), " arg ", vm.toString(arg), " seat ", vm.toString(seat))
        );
    }

    function _mockState(uint256 side, uint256 mon, MonStateIndexName field, int32 value) internal {
        vm.mockCall(
            ENGINE, abi.encodeCall(IEngine.getMonStateForBattle, (bytes32(0), side, mon, field)), abi.encode(value)
        );
    }

    /// @dev Side 0's HP deltas: the first four span [-50, 0], the next four [-90, -60].
    function _mockHpDeltas(uint256 roster) internal {
        int32[8] memory deltas = [int32(-5), -50, CLEARED_MON_STATE_SENTINEL, -8, -60, -90, -70, -61];
        MonState[] memory states = new MonState[](roster);
        for (uint256 i; i < roster; ++i) {
            states[i].hpDelta = deltas[i];
        }
        vm.mockCall(ENGINE, abi.encodeCall(IEngine.getMonStatesForSide, (bytes32(0), 0)), abi.encode(states));
    }

    /// @dev TURNS is 7: each comparison against 6, 7 and 8, alone and negated, then joined to a second one.
    function test_questComparisons() public {
        bool[3][6] memory want = [
            [false, true, false], // EQ
            [true, false, true], // NE
            [false, false, true], // LT
            [false, true, true], // LE
            [true, false, false], // GT
            [true, true, false] // GE
        ];
        BattleEndContext memory ctx = _ctx();
        registry.editQuest(0, new Quests.Predicate[](0));
        assertTrue(registry.passes(ctx), "no predicates");
        Quests.Predicate[] memory one = new Quests.Predicate[](1);
        Quests.Predicate[] memory two = new Quests.Predicate[](2);
        two[0] = Quests.Predicate(Quests.Op.MON_ALIVE_AT_SLOT, Quests.Cmp.GT, false, 2, -1); // true
        for (uint256 cmp; cmp < 6; ++cmp) {
            for (uint256 i; i < 3; ++i) {
                for (uint256 negate; negate < 2; ++negate) {
                    one[0] = Quests.Predicate(Quests.Op.TURNS, Quests.Cmp(cmp), negate == 1, 0, int16(int256(6 + i)));
                    two[1] = one[0];
                    bool expected = want[cmp][i] != (negate == 1);
                    registry.editQuest(0, one);
                    assertEq(registry.passes(ctx), expected);
                    registry.editQuest(0, two);
                    assertEq(registry.passes(ctx), expected);
                }
            }
        }
        two[0].negate = true;
        registry.editQuest(0, two);
        assertFalse(registry.passes(ctx), "every predicate must pass");
    }

    // --- facets and loadouts ------------------------------------------------

    function test_everyFacetMovesItsTwoStats() public {
        _levelUp();
        uint256[] memory mon = new uint256[](1);
        mon[0] = 33;
        uint8[] memory facet = new uint8[](1);
        for (uint8 f; f <= 12; ++f) {
            facet[0] = f;
            vm.prank(ALICE);
            registry.assignFacets(mon, facet);

            // Groups: HP, attacks, defenses, speed. Three facets boost each, one per other group.
            int256[4] memory pct;
            if (f != 0) {
                uint256 boost = (f - 1) / 3;
                uint256 nerf = (f - 1) % 3;
                pct[boost] = 5;
                pct[nerf < boost ? nerf : nerf + 1] = boost == 3 ? -10 : -5;
            }
            StatDelta memory d = registry.getFacetDeltaForMon(ALICE, 33);
            assertEq(d.hp, 10 * pct[0]);
            assertEq(d.atk, 2 * pct[1]);
            assertEq(d.spAtk, 3 * pct[1]);
            assertEq(d.def, 4 * pct[2]);
            assertEq(d.spDef, 5 * pct[2]);
            assertEq(d.speed, 6 * pct[3]);

            (Mon[] memory team,,,,) = registry.getTeams(ALICE, 0, ALICE, 0);
            MonStats memory s = team[0].stats;
            assertEq(int256(uint256(s.hp)), 1000 + 10 * pct[0]);
            assertEq(int256(uint256(s.attack)), 200 + 2 * pct[1]);
            assertEq(int256(uint256(s.specialAttack)), 300 + 3 * pct[1]);
            assertEq(int256(uint256(s.defense)), 400 + 4 * pct[2]);
            assertEq(int256(uint256(s.specialDefense)), 500 + 5 * pct[2]);
            assertEq(int256(uint256(s.speed)), 600 + 6 * pct[3]);
            assertEq(team[1].stats.hp, 1000, "another mon");
        }
    }

    function test_bulkAssignAcrossBuckets() public {
        _levelUp();
        uint8[] memory facets = new uint8[](4);
        uint8[] memory bitmaps = new uint8[](4);
        for (uint256 i; i < 4; ++i) {
            (uint16 unlocked,) = registry.getFacetData(ALICE, ids[i]);
            facets[i] = _lowestFacet(unlocked); // 0 for the last, still at level 0
            bitmaps[i] = uint8(7 + i);
        }
        assertEq(facets[3], 0);
        vm.startPrank(ALICE);
        registry.assignFacets(ids, facets);
        registry.assignMoves(ids, bitmaps);
        vm.stopPrank();
        for (uint256 i; i < 4; ++i) {
            (uint16 unlocked, uint8 assigned) = registry.getFacetData(ALICE, ids[i]);
            assertEq(assigned, facets[i]);
            assertEq(_lowestFacet(unlocked), facets[i], "unlocks kept");
            assertEq(registry.getMoveSelection(ALICE, ids[i]), bitmaps[i]);
        }
    }

    function _lowestFacet(uint16 unlocked) internal pure returns (uint8) {
        for (uint8 i; i < 12; ++i) {
            if (unlocked >> i & 1 != 0) {
                return i + 1;
            }
        }
        return 0;
    }

    /// @dev The roster word names each mon's id, facet and equipped catalog lanes, for players and CPUs alike.
    function test_rosterWordDescribesTheTeam() public {
        _levelUp();
        uint8[] memory facets = new uint8[](4);
        uint8[] memory bitmaps = new uint8[](4);
        (facets[0], bitmaps[0]) = (12, 0x1D); // mon 33: lanes 0, 2, 3, 4
        bitmaps[1] = 0x06; // mon 2: lanes 1, 2 and two empty
        (bitmaps[2], bitmaps[3]) = (0x0F, 0x0F);
        vm.startPrank(ALICE);
        registry.assignFacets(ids, facets);
        registry.assignMoves(ids, bitmaps);
        vm.stopPrank();

        address[] memory cpus = new address[](1);
        cpus[0] = BOB;
        registry.setWhitelistedOpponents(cpus, new address[](0));
        uint256[] memory cpuMons = new uint256[](4);
        (cpuMons[0], cpuMons[1], cpuMons[2], cpuMons[3]) = (7, 8, 9, 39);
        uint8[] memory cpuFacets = new uint8[](4);
        cpuFacets[3] = 5;
        vm.prank(ALICE);
        registry.setOpponentTeam(BOB, cpuMons, cpuFacets, new uint8[](4));

        (,, uint256 mine, uint256 theirs,) = registry.getTeams(ALICE, 0, BOB, uint16(uint160(ALICE)));
        assertEq(
            mine, _lane(33, 12, 0x4320, 0) | _lane(2, 0, 0xFF21, 1) | _lane(17, 0, 0x3210, 2) | _lane(5, 0, 0x3210, 3)
        );
        assertEq(
            theirs, _lane(7, 0, 0x3210, 0) | _lane(8, 0, 0x3210, 1) | _lane(9, 0, 0x3210, 2) | _lane(39, 5, 0x3210, 3)
        );
    }

    function _lane(uint256 mon, uint256 facet, uint256 moves, uint256 slot) internal pure returns (uint256) {
        return (mon | (facet << 8) | (moves << 12)) << (slot * 32);
    }

    // --- catalog ------------------------------------------------------------

    function test_modifyMon() public {
        uint256[] memory none = new uint256[](0);
        uint256[] memory oldAbility = new uint256[](1);
        oldAbility[0] = 0xAB;
        uint256[] memory newAbility = new uint256[](1);
        newAbility[0] = 0xCD;
        uint256[] memory added = new uint256[](2);
        (added[0], added[1]) = (0x77, 0x78);
        uint256[] memory removed = new uint256[](2);
        (removed[0], removed[1]) = (_move(9, 3), _move(9, 0));
        MonStats memory stats = _stats();
        stats.hp = 1234;

        Mon memory mon = Mon({stats: stats, ability: 0xAB, moves: _moves(9, 4)});
        assertTrue(registry.validateMon(mon, 9));
        registry.modifyMon(9, stats, added, removed, newAbility, oldAbility);

        (MonStats memory got, uint256[] memory moves, uint256[] memory abilities) = registry.getMonData(9);
        assertEq(got.hp, 1234);
        assertEq(moves.length, 5);
        assertEq(moves[0], _move(9, 1));
        assertEq(moves[1], _move(9, 2));
        assertEq(moves[2], _move(9, 4));
        assertEq(moves[3], 0x77);
        assertEq(moves[4], 0x78);
        assertEq(abilities.length, 1);
        assertEq(abilities[0], 0xCD);

        Mon[] memory batch = new Mon[](2);
        uint256[] memory which = new uint256[](2);
        (which[0], which[1]) = (8, 9);
        batch[0] = Mon({stats: stats, ability: 0xAB, moves: _moves(8, 4)});
        batch[1] = Mon({stats: stats, ability: 0xCD, moves: moves});
        assertTrue(registry.validateMonBatch(batch, which));
        batch[1].ability = 0xAB;
        assertFalse(registry.validateMonBatch(batch, which), "removed ability");
        batch[1].ability = 0xCD;
        batch[1].moves = _moves(9, 4);
        assertFalse(registry.validateMonBatch(batch, which), "removed move");

        vm.expectRevert(MonRegistry.TooManyAbilities.selector);
        registry.modifyMon(9, stats, none, none, oldAbility, none);
        vm.expectRevert(MonRegistry.TooManyAbilities.selector);
        registry.modifyMon(9, stats, none, none, added, newAbility);
        vm.expectRevert(MonRegistry.TooManyMoves.selector);
        registry.modifyMon(9, stats, _moves(1, 4), none, none, none);
        registry.modifyMon(9, stats, _moves(1, 3), none, none, none); // exactly full
        registry.modifyMon(9, stats, none, none, none, newAbility);
        registry.modifyMon(9, stats, none, none, newAbility, none); // a bare mon may gain one
        (, moves, abilities) = registry.getMonData(9);
        assertEq(moves.length, 8);
        assertEq(abilities[0], 0xCD);
        vm.expectRevert(MonRegistry.MonNotyetCreated.selector);
        registry.modifyMon(40, stats, none, none, none, none);
    }

    function test_getMonIds() public view {
        assertEq(registry.getMonIds(0, 0).length, 40, "an empty range means all");
        uint256[] memory some = registry.getMonIds(3, 6);
        assertEq(some.length, 3);
        assertEq(some[0], 3);
        assertEq(some[2], 5);
    }
}
