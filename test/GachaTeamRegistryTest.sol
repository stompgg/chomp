// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import "../lib/forge-std/src/Test.sol";

import "../src/Constants.sol";
import "../src/Enums.sol";
import "../src/Structs.sol";

import {Engine} from "../src/Engine.sol";
import {IEngine} from "../src/IEngine.sol";
import {Facets} from "../src/game-layer/Facets.sol";
import {GachaTeamRegistry} from "../src/game-layer/GachaTeamRegistry.sol";
import {MonExp} from "../src/game-layer/MonExp.sol";
import {MonOwnership} from "../src/game-layer/MonOwnership.sol";
import {MonRegistry} from "../src/game-layer/MonRegistry.sol";
import {PackedTeamStore} from "../src/game-layer/PackedTeamStore.sol";
import {PlayerProfile} from "../src/game-layer/PlayerProfile.sol";
import {Quests} from "../src/game-layer/Quests.sol";

import {Ownable} from "../src/lib/Ownable.sol";
import {MockGachaRNG} from "./mocks/MockGachaRNG.sol";

/// @dev Teams have 2 mons. Alice owns {0, 3, 4, 5} and starts with no team; battle ends are driven through a mocked
///      Engine context.
contract GachaTeamRegistryTest is Test {
    address constant ALICE = address(1);
    address constant BOB = address(2);
    address constant CPU = address(0xC9);
    address constant PEER_CPU = address(0xCA);
    address constant RELAYER = address(0xBEEF);
    address constant ASSIGNER = address(0xA551);
    address constant MOVE_ADDRESS = address(111);
    address constant ABILITY_ADDRESS = address(222);

    uint256 constant MONS_PER_TEAM = 2;
    uint256 constant MOVES_PER_MON = 1;
    uint256 constant UNOWNED_MON = 1;
    uint8 constant ALL_KO = 0x3;
    bytes32 constant BATTLE_KEY = bytes32(uint256(0xBA771E1));
    bytes32 constant GACHA_EVENT_SIG = keccak256("GachaEvent(bytes32,uint256,uint256)");

    GachaTeamRegistry registry;
    Engine engine;
    MockGachaRNG mockRNG;

    function setUp() public {
        vm.warp(2 days); // a nonzero day, so nothing looks already played today
        engine = new Engine(GAME_MOVES_PER_MON);
        mockRNG = new MockGachaRNG();
        registry = _newRegistry();
        // Start from an empty quest pool, so a test's own quest is always the active one.
        while (registry.getQuestPoolLength() > 0) {
            registry.removeQuest(0);
        }
        _createMonsUpTo(6);
        registry.setAssigners(_addrs(ASSIGNER), new address[](0));
        registry.setWhitelistedOpponents(_addrs(CPU), new address[](0));
        vm.startPrank(ALICE);
        registry.firstRoll(0);
        registry.deleteTeam(0);
        vm.stopPrank();
    }

    // ----- Builders -----

    function _newRegistry() internal returns (GachaTeamRegistry) {
        return new GachaTeamRegistry(MONS_PER_TEAM, MOVES_PER_MON, engine, mockRNG, GachaTeamRegistry(address(0)));
    }

    function _createMonsUpTo(uint256 count) internal {
        MonStats memory stats = MonStats(100, 10, 10, 10, 10, 10, 10, Type.Fire, Type.None, 0);
        uint256[] memory moves = _ids(uint160(MOVE_ADDRESS));
        uint256[] memory abilities = _ids(uint160(ABILITY_ADDRESS));
        for (uint256 i = registry.getMonCount(); i < count; ++i) {
            registry.createMon(i, stats, moves, abilities, new bytes32[](0), new bytes32[](0));
        }
    }

    function _ids(uint256 a) internal pure returns (uint256[] memory out) {
        out = new uint256[](1);
        out[0] = a;
    }

    function _ids(uint256 a, uint256 b) internal pure returns (uint256[] memory out) {
        out = new uint256[](2);
        (out[0], out[1]) = (a, b);
    }

    function _u8(uint8 a) internal pure returns (uint8[] memory out) {
        out = new uint8[](1);
        out[0] = a;
    }

    function _u8(uint8 a, uint8 b) internal pure returns (uint8[] memory out) {
        out = new uint8[](2);
        (out[0], out[1]) = (a, b);
    }

    function _addrs(address a) internal pure returns (address[] memory out) {
        out = new address[](1);
        out[0] = a;
    }

    function _phantomSlot(address user) internal pure returns (uint256) {
        return uint16(uint160(user));
    }

    function _assertTeam(address player, uint256 slot, uint256 a, uint256 b) internal view {
        assertEq(registry.getMonRegistryIndicesForTeam(player, slot), _ids(a, b));
    }

    function _assertOrder(uint256[5] memory want, uint256 count) internal view {
        uint256[] memory slots = registry.getOrderedLiveTeams(ALICE);
        assertEq(slots.length, count);
        assertEq(registry.getTeamCount(ALICE), count);
        for (uint256 i; i < count; ++i) {
            assertEq(slots[i], want[i]);
        }
    }

    // ----- Battle ends -----

    /// @dev Alice's slot-0 team {0, 3} against Bob's starter team {0, 3} or the CPU.
    function _ctx(address opponent, address winner, uint8 aliceKO, uint8 opponentKO)
        internal
        pure
        returns (BattleEndContext memory ctx)
    {
        (ctx.p0, ctx.p1, ctx.winner) = (ALICE, opponent, winner);
        (ctx.p0KOBitmap, ctx.p1KOBitmap) = (aliceKO, opponentKO);
        ctx.turnId = 5;
    }

    function _endBattle(BattleEndContext memory ctx) internal {
        vm.mockCall(address(engine), abi.encodeCall(IEngine.getBattleEndContext, (BATTLE_KEY)), abi.encode(ctx));
        vm.prank(address(engine));
        registry.onBattleEnd(BATTLE_KEY);
    }

    /// @dev Alice beats the CPU without a loss; returns the points she gained.
    function _win() internal returns (uint256) {
        uint256 before = registry.pointsBalance(ALICE);
        _endBattle(_ctx(CPU, ALICE, 0, ALL_KO));
        return registry.pointsBalance(ALICE) - before;
    }

    function _aliceMakesTeam() internal {
        vm.prank(ALICE);
        registry.createTeam(_ids(0, 3));
    }

    function _winPts(uint256 streakDay, bool quest) internal pure returns (uint256) {
        return (GACHA_POINTS_PER_WIN + streakDay) * (quest ? QUEST_REWARD_MULT : 1);
    }

    function _skip(uint256 time) internal {
        vm.warp(vm.getBlockTimestamp() + time);
    }

    // ----- Teams -----

    function test_createTeam_storesTheMons() public {
        vm.prank(ALICE);
        assertEq(registry.createTeam(_ids(0, 3)), 0);
        _assertTeam(ALICE, 0, 0, 3);
        Mon[] memory team = registry.getTeam(ALICE, 0);
        assertEq(team.length, MONS_PER_TEAM);
        for (uint256 i; i < MONS_PER_TEAM; ++i) {
            assertEq(team[i].moves[0], uint160(MOVE_ADDRESS));
            assertEq(team[i].ability, uint160(ABILITY_ADDRESS));
        }
    }

    function test_createTeam_rejectsBadTeams() public {
        vm.startPrank(ALICE);
        vm.expectRevert(MonOwnership.NotOwner.selector);
        registry.createTeam(_ids(0, UNOWNED_MON));
        vm.expectRevert(PackedTeamStore.DuplicateMonId.selector);
        registry.createTeam(_ids(3, 3));
        vm.expectRevert(PackedTeamStore.InvalidTeamSize.selector);
        registry.createTeam(_ids(0));
    }

    function test_updateTeam_rejectsBadEdits() public {
        vm.startPrank(ALICE);
        registry.createTeam(_ids(0, 3));
        registry.createTeam(_ids(4, 5));
        vm.expectRevert(MonOwnership.NotOwner.selector);
        registry.updateTeam(0, _ids(0), _ids(UNOWNED_MON));
        vm.expectRevert(PackedTeamStore.DuplicateMonId.selector);
        registry.updateTeam(0, _ids(0, 1), _ids(4, 4));
        vm.expectRevert(PackedTeamStore.DuplicateMonId.selector);
        registry.updateTeam(0, _ids(1), _ids(0)); // collides with the untouched position
        vm.expectRevert(PackedTeamStore.InvalidTeamSize.selector);
        registry.updateTeam(0, _ids(0, 1), _ids(4));
        // The first position past the team, and one inside the next team's lane.
        vm.expectRevert(PackedTeamStore.InvalidMonPosition.selector);
        registry.updateTeam(0, _ids(MONS_PER_TEAM), _ids(4));
        vm.expectRevert(PackedTeamStore.InvalidMonPosition.selector);
        registry.updateTeam(0, _ids(8), _ids(4));
        vm.expectRevert(PackedTeamStore.TeamNotLive.selector);
        registry.updateTeam(2, _ids(0), _ids(4));
    }

    /// @dev Four teams share a storage word; the fifth starts the next one.
    function test_updateTeam_leavesOtherTeamsAlone() public {
        vm.startPrank(ALICE);
        registry.createTeam(_ids(0, 3));
        registry.createTeam(_ids(0, 4));
        registry.createTeam(_ids(0, 5));
        registry.createTeam(_ids(3, 4));
        registry.createTeam(_ids(3, 5));
        registry.updateTeam(0, _ids(0, 1), _ids(4, 5));
        registry.updateTeam(3, _ids(1), _ids(5)); // one position
        registry.updateTeam(4, _ids(1, 0), _ids(0, 4)); // out of order
        _assertTeam(ALICE, 0, 4, 5);
        _assertTeam(ALICE, 1, 0, 4);
        _assertTeam(ALICE, 2, 0, 5);
        _assertTeam(ALICE, 3, 3, 5);
        _assertTeam(ALICE, 4, 4, 0);
    }

    function test_deletedSlotIsUnusableThenReused() public {
        vm.startPrank(ALICE);
        for (uint256 i; i < 5; ++i) {
            registry.createTeam(_ids(0, 3));
        }
        _assertOrder([uint256(0), 1, 2, 3, 4], 5);
        registry.deleteTeam(2);
        _assertOrder([uint256(0), 1, 3, 4, 0], 4);
        vm.expectRevert(PackedTeamStore.InvalidTeamIndex.selector);
        registry.getMonRegistryIndicesForTeam(ALICE, 2);
        vm.expectRevert(PackedTeamStore.TeamNotLive.selector);
        registry.updateTeam(2, _ids(0), _ids(5));
        vm.expectRevert(PackedTeamStore.TeamNotLive.selector);
        registry.deleteTeam(2);

        // The lowest free slot is taken again, and goes last in display order.
        assertEq(registry.createTeam(_ids(4, 5)), 2);
        _assertOrder([uint256(0), 1, 3, 4, 2], 5);
        (uint256[] memory slots, uint256[][] memory teams) = registry.getPlayerTeams(ALICE);
        assertEq(slots, registry.getOrderedLiveTeams(ALICE));
        assertEq(teams[3], _ids(0, 3));
        assertEq(teams[4], _ids(4, 5));
    }

    function test_teamCap() public {
        vm.startPrank(ALICE);
        for (uint256 i; i < 16; ++i) {
            registry.createTeam(_ids(0, 3));
        }
        vm.expectRevert(PackedTeamStore.TeamCapReached.selector);
        registry.createTeam(_ids(0, 4));
        vm.expectRevert(PackedTeamStore.InvalidTeamIndex.selector);
        registry.deleteTeam(16);
        registry.deleteTeam(7);
        assertEq(registry.createTeam(_ids(4, 5)), 7);
        vm.expectRevert(PackedTeamStore.TeamCapReached.selector);
        registry.createTeam(_ids(0, 4));
    }

    // ----- Owner-only settings -----

    function test_onlyOwnerConfigures() public {
        vm.startPrank(ALICE);
        vm.expectRevert(Ownable.Unauthorized.selector);
        registry.setWhitelistedOpponents(_addrs(ALICE), new address[](0));
        vm.expectRevert(Ownable.Unauthorized.selector);
        registry.setPhantomRelayers(_addrs(ALICE), true);
        vm.expectRevert(Ownable.Unauthorized.selector);
        registry.setAssigners(_addrs(ALICE), new address[](0));
        vm.expectRevert(Ownable.Unauthorized.selector);
        registry.advanceDays(1);
    }

    function test_whitelistAndAssignersToggle() public {
        registry.setWhitelistedOpponents(_addrs(PEER_CPU), _addrs(CPU));
        assertTrue(registry.isWhitelistedOpponent(PEER_CPU));
        assertFalse(registry.isWhitelistedOpponent(CPU));
        registry.setAssigners(_addrs(BOB), _addrs(ASSIGNER));
        assertTrue(registry.isAssigner(BOB));
        assertFalse(registry.isAssigner(ASSIGNER));
    }

    function test_createMon_idsAreSequential() public {
        MonStats memory stats;
        uint256[] memory none = new uint256[](0);
        vm.expectRevert(MonRegistry.NonSequentialMonId.selector);
        registry.createMon(8, stats, none, none, new bytes32[](0), new bytes32[](0));
        registry.createMon(6, stats, none, none, new bytes32[](0), new bytes32[](0));
    }

    // ----- CPU teams -----

    /// @dev Each user configures their own copy of a CPU's team, with any mons, owned or not, repeats included.
    function test_opponentTeamsArePerUser() public {
        vm.prank(ALICE);
        registry.setOpponentTeam(CPU, _ids(4, 5), _u8(1, 2), _u8(3, 4));
        vm.prank(ALICE);
        registry.setOpponentTeam(CPU, _ids(UNOWNED_MON, UNOWNED_MON), _u8(5, 0), _u8(0x0F, 0x17)); // overwrites
        vm.prank(CPU);
        registry.setOpponentTeamFor(BOB, _ids(2, 3), _u8(0, 12), _u8(1, 0));

        _assertTeam(CPU, _phantomSlot(ALICE), UNOWNED_MON, UNOWNED_MON);
        _assertTeam(CPU, _phantomSlot(BOB), 2, 3);
        assertEq(abi.encode(registry.getOpponentTeamFacets(ALICE, CPU)), abi.encode(_u8(5, 0)));
        assertEq(abi.encode(registry.getOpponentTeamFacets(BOB, CPU)), abi.encode(_u8(0, 12)));
        assertEq(abi.encode(registry.getOpponentTeamMoves(ALICE, CPU)), abi.encode(_u8(0x0F, 0x17)));
        assertEq(abi.encode(registry.getOpponentTeamMoves(BOB, CPU)), abi.encode(_u8(1, 0)));
    }

    function test_opponentTeam_onlyForWhitelistedCpus() public {
        vm.expectRevert(GachaTeamRegistry.NotWhitelistedOpponent.selector);
        registry.setOpponentTeam(PEER_CPU, _ids(0, 1), _u8(0, 0), _u8(0, 0));
        vm.expectRevert(GachaTeamRegistry.NotWhitelistedOpponent.selector);
        registry.setOpponentTeamFor(BOB, _ids(0, 1), _u8(0, 0), _u8(0, 0));
    }

    /// @dev The peer entry needs a whitelisted opponent and a caller that is a CPU or an approved relayer.
    function test_opponentTeamForPeer_gates() public {
        registry.setPhantomRelayers(_addrs(RELAYER), true);
        _expectPeerWriteRejected(CPU); // PEER_CPU isn't whitelisted yet
        _expectPeerWriteRejected(RELAYER);
        registry.setWhitelistedOpponents(_addrs(PEER_CPU), new address[](0));
        _expectPeerWriteRejected(ALICE);

        vm.prank(CPU);
        registry.setOpponentTeamForPeer(ALICE, PEER_CPU, _ids(2, 0), _u8(0, 0), _u8(0, 0));
        _assertTeam(PEER_CPU, _phantomSlot(ALICE), 2, 0);
        vm.prank(RELAYER);
        registry.setOpponentTeamForPeer(ALICE, PEER_CPU, _ids(4, 5), _u8(0, 0), _u8(0, 0));
        _assertTeam(PEER_CPU, _phantomSlot(ALICE), 4, 5);

        registry.setPhantomRelayers(_addrs(RELAYER), false);
        _expectPeerWriteRejected(RELAYER);
    }

    function _expectPeerWriteRejected(address caller) internal {
        vm.prank(caller);
        vm.expectRevert(GachaTeamRegistry.NotWhitelistedOpponent.selector);
        registry.setOpponentTeamForPeer(ALICE, PEER_CPU, _ids(0, 1), _u8(0, 0), _u8(0, 0));
    }

    function test_opponentTeam_rejectsBadLoadouts() public {
        vm.expectRevert(Facets.FacetArgsLengthMismatch.selector);
        registry.setOpponentTeam(CPU, _ids(0, 1), _u8(0), _u8(0, 0));
        vm.expectRevert(Facets.FacetArgsLengthMismatch.selector);
        registry.setOpponentTeam(CPU, _ids(0, 1), _u8(0, 0), _u8(0));
        vm.expectRevert(Facets.InvalidFacetId.selector);
        registry.setOpponentTeam(CPU, _ids(0, 1), _u8(0, 13), _u8(0, 0));
    }

    /// @dev Only HP is large enough here for 5% to show. Players' own facets are in RegistryRulesTest.
    function test_opponentFacetsReachBattleStats() public {
        _aliceMakesTeam();
        vm.prank(ALICE);
        registry.setOpponentTeam(CPU, _ids(0, 1), _u8(1, 7), _u8(0, 0)); // HP up; HP down
        (Mon[] memory mine, Mon[] memory theirs,,,) = registry.getTeams(ALICE, 0, CPU, _phantomSlot(ALICE));
        assertEq(mine[0].stats.hp, 100);
        assertEq(theirs[0].stats.hp, 105);
        assertEq(theirs[1].stats.hp, 95);
    }

    // ----- Battle rewards -----

    /// @dev (2 alive or 1 KO'd + streak on the first game of the day) x 2, whoever the opponent is.
    function test_battleExp() public {
        _aliceMakesTeam();
        vm.prank(BOB);
        registry.firstRoll(0);
        _endBattle(_ctx(CPU, ALICE, 0x1, ALL_KO));
        assertEq(registry.getExp(ALICE, 0), 4, "KO'd, streak 1");
        assertEq(registry.getExp(ALICE, 3), 6, "alive, streak 1");
        assertEq(registry.getExp(CPU, 0), 0, "CPUs earn nothing");
        _endBattle(_ctx(BOB, ALICE, 0, ALL_KO));
        assertEq(registry.getExp(ALICE, 0), 8, "no streak on the second game");
        assertEq(registry.getExp(BOB, 0), 4, "loser, streak 1");
        _skip(1 days);
        _win();
        assertEq(registry.getExp(ALICE, 0), 16, "streak 2");
    }

    /// @dev The bonus comes once per 24h, but any battle keeps the streak alive, so playing every 23h still builds it.
    function test_streakGrowsAcrossSubDayGames() public {
        _aliceMakesTeam();
        assertEq(_win(), _winPts(1, false) + GACHA_FIRST_GAME_EVER_BONUS);
        uint256[4] memory streak = [uint256(0), 2, 0, 3];
        for (uint256 i; i < 4; ++i) {
            _skip(23 hours);
            assertEq(_win(), _winPts(streak[i], false));
        }
        _skip(36 hours + 1);
        assertEq(_win(), _winPts(1, false), "absence resets it");
        for (uint256 day = 2; day < 8; ++day) {
            _skip(1 days);
            assertEq(_win(), _winPts(day < 5 ? day : 5, false), "capped at 5");
        }
    }

    function test_noRewardsUnlessASideIsWipedOut() public {
        _aliceMakesTeam();
        vm.recordLogs();
        _endBattle(_ctx(CPU, ALICE, 0x1, 0x2));
        assertEq(vm.getRecordedLogs().length, 0);
        assertEq(registry.pointsBalance(ALICE), 0);
        assertEq(registry.getExp(ALICE, 3), 0);
    }

    function test_levelCurve() public view {
        uint256[12] memory exp = [uint256(4), 10, 18, 28, 40, 54, 70, 88, 108, 130, 154, 180];
        for (uint256 i; i < 12; ++i) {
            assertEq(registry.levelForExp(exp[i] - 1), i);
            assertEq(registry.levelForExp(exp[i]), i + 1);
        }
        assertEq(registry.levelForExp(type(uint256).max), 12);
    }

    // ----- GachaEvent -----

    /// @dev Alice's half of the last battle's event. Layout is in game-layer/CLAUDE.md.
    function _aliceEvent() internal view returns (uint256 packed) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        Vm.Log memory log = logs[logs.length - 1];
        assertEq(log.topics[0], GACHA_EVENT_SIG);
        assertEq(log.topics[1], BATTLE_KEY);
        (packed,) = abi.decode(log.data, (uint256, uint256));
    }

    /// @dev For her first battle, when every facet she has was drawn in it.
    function _assertGachaEvent(uint256 points, uint256 exp, uint256 flags, uint256 mult, uint256 outcome, uint256 day)
        internal
        view
    {
        uint256 packed = _aliceEvent();
        assertEq(uint16(packed), points, "points");
        assertEq(uint64(packed >> 16), exp | (exp << 8), "exp lanes");
        for (uint256 i; i < 8; ++i) {
            uint256 drawn = (packed >> (80 + i * 12)) & 0xFFF;
            (uint16 unlocked,) = registry.getFacetData(ALICE, i == 0 ? 0 : 3);
            assertEq(drawn, i < 2 ? unlocked : 0, "facets drawn");
        }
        assertEq(uint8(packed >> 176), flags, "bonus flags");
        assertEq(uint8(packed >> 184), mult, "exp multiplier");
        assertEq(uint8(packed >> 192), outcome, "outcome");
        assertEq(packed >> 200, day, "streak day");
    }

    function test_gachaEvent_firstWinWithQuest() public {
        registry.addQuest(_turnsQuest(10));
        _aliceMakesTeam();
        vm.recordLogs();
        _win();
        assertEq(registry.getLevel(ALICE, 0), 2); // so the event carries two facets per mon
        // FIRST_ROLL | FIRST_GAME | QUEST; exp (2 + 1) x 4.
        _assertGachaEvent(_winPts(1, true) + GACHA_FIRST_GAME_EVER_BONUS, 12, 0xB, 4, 1, 1);
    }

    function test_gachaEvent_lossDrawAndRepeat() public {
        _aliceMakesTeam();
        uint256 fresh = vm.snapshotState();
        uint256 firstLoss = GACHA_POINTS_PER_LOSS + 1 + GACHA_FIRST_GAME_EVER_BONUS;
        vm.recordLogs();
        _endBattle(_ctx(CPU, address(0), ALL_KO, ALL_KO));
        _assertGachaEvent(firstLoss, 4, 0x3, 2, 2, 1);
        vm.revertToState(fresh);
        _endBattle(_ctx(CPU, CPU, ALL_KO, 0));
        _assertGachaEvent(firstLoss, 4, 0x3, 2, 0, 1);
        vm.revertToState(fresh);
        _win();
        uint256 points = _win();
        assertEq(points, _winPts(0, false));
        uint256 packed = _aliceEvent();
        assertEq(uint16(packed), points);
        assertEq(uint8(packed >> 176), 0, "no bonuses on the second game");
        assertEq(uint8(packed >> 184), 2);
    }

    // ----- Facets -----

    function test_eachLevelUnlocksOneFacet() public {
        _aliceMakesTeam();
        uint256 level;
        uint16 unlocked;
        while (level < 12) {
            _win();
            _skip(1 days);
            uint256 newLevel = registry.getLevel(ALICE, 0);
            (uint16 bitmap,) = registry.getFacetData(ALICE, 0);
            assertEq(bitmap & unlocked, unlocked, "kept");
            assertEq(_bits(bitmap), newLevel, "one per level");
            (level, unlocked) = (newLevel, bitmap);
        }
        assertEq(unlocked, 0xFFF);
        _win();
        (unlocked,) = registry.getFacetData(ALICE, 0);
        assertEq(unlocked, 0xFFF, "nothing left to draw");
    }

    function _bits(uint256 x) internal pure returns (uint256 count) {
        for (; x != 0; x &= x - 1) {
            ++count;
        }
    }

    function test_assignFacets_rejects() public {
        vm.startPrank(ALICE);
        vm.expectRevert(Facets.FacetArgsLengthMismatch.selector);
        registry.assignFacets(_ids(0, 3), _u8(0));
        vm.expectRevert(Facets.NotFacetOwner.selector);
        registry.assignFacets(_ids(UNOWNED_MON), _u8(0));
        vm.expectRevert(Facets.FacetNotUnlocked.selector);
        registry.assignFacets(_ids(0), _u8(1));
        vm.expectRevert(Facets.InvalidFacetId.selector);
        registry.assignFacets(_ids(0), _u8(13));
    }

    // ----- Quests -----

    /// @dev Passes when the battle lasted at most `turns`; battles here last 5.
    function _turnsQuest(int16 turns) internal pure returns (Quests.Predicate[] memory preds) {
        preds = new Quests.Predicate[](1);
        preds[0] = Quests.Predicate({op: Quests.Op.TURNS, cmp: Quests.Cmp.LE, negate: false, arg: 0, operand: turns});
    }

    function test_quests_addEditRemove() public {
        registry.addQuest(_turnsQuest(10));
        assertEq(registry.getQuestPoolLength(), 1);
        (uint256 original,) = registry.getQuest(0);
        registry.editQuest(0, _turnsQuest(5));
        (uint256 edited, uint256 count) = registry.getQuest(0);
        assertTrue(edited != original);
        assertEq(count, 1);

        // Removing one moves the last quest into its place.
        registry.addQuest(_turnsQuest(6));
        registry.addQuest(_turnsQuest(10));
        registry.removeQuest(0);
        assertEq(registry.getQuestPoolLength(), 2);
        (uint256 moved,) = registry.getQuest(0);
        assertEq(moved, original);
        registry.removeQuest(1);
        (moved,) = registry.getQuest(0);
        assertEq(moved, original);
        vm.expectRevert(Quests.InvalidQuestId.selector);
        registry.getQuest(1);
        vm.expectRevert(Quests.TooManyPredicates.selector);
        registry.addQuest(new Quests.Predicate[](7));
    }

    function test_quests_constructorSeedsThePool() public {
        assertEq(_newRegistry().getQuestPoolLength(), 12);
    }

    /// @dev The active quest is keccak(day) % pool size; the owner's offset shifts the day.
    function test_quests_activeQuestFollowsTheDay() public {
        uint32 day = 2;
        (uint32 activeDay, uint32 questId) = registry.getActiveQuest();
        assertEq(activeDay, day);
        assertEq(questId, 0, "empty pool");
        for (uint256 i; i < 7; ++i) {
            registry.addQuest(_turnsQuest(10));
        }
        for (uint256 i; i < 6; ++i) {
            (activeDay, questId) = registry.getActiveQuest();
            assertEq(activeDay, day);
            assertEq(questId, uint256(keccak256(abi.encode(day))) % 7);
            if (i % 2 == 0) {
                _skip(1 days);
            } else {
                registry.advanceDays(1);
            }
            ++day;
        }
        assertEq(registry.dayOffset(), 3);
    }

    function test_quests_payOncePerDay() public {
        registry.addQuest(_turnsQuest(10));
        _aliceMakesTeam();
        assertEq(_win(), _winPts(1, true) + GACHA_FIRST_GAME_EVER_BONUS);
        assertEq(_win(), _winPts(0, false), "already done today");
        registry.advanceDays(1);
        assertEq(_win(), _winPts(0, true), "a new quest day, but not a new streak day");
        _skip(1 days);
        BattleEndContext memory ctx = _ctx(CPU, ALICE, 0, ALL_KO);
        ctx.turnId = 11;
        uint256 before = registry.pointsBalance(ALICE);
        _endBattle(ctx);
        assertEq(registry.pointsBalance(ALICE) - before, _winPts(2, false), "failed quest");
        assertEq(_win(), _winPts(0, true), "a failure doesn't use up the day");
    }

    // ----- Assigners -----

    function test_onlyAssignersGrant() public {
        vm.startPrank(BOB);
        vm.expectRevert(PlayerProfile.NotAssigner.selector);
        registry.assignPoints(ALICE, 100);
        vm.expectRevert(PlayerProfile.NotAssigner.selector);
        registry.assignExp(ALICE, _ids(0), _ids(5));
    }

    function test_assignPoints_accumulatesAndKeepsFlags() public {
        registry.setWhitelistedOpponents(_addrs(ALICE), new address[](0));
        vm.startPrank(ASSIGNER);
        registry.assignPoints(ALICE, 50);
        registry.assignPoints(ALICE, type(uint48).max - 51);
        assertEq(registry.pointsBalance(ALICE), type(uint48).max - 1);
        assertTrue(registry.isWhitelistedOpponent(ALICE));
        vm.expectRevert(PlayerProfile.PointsOverflow.selector);
        registry.assignPoints(ALICE, 2);
    }

    function test_assignExp_rejects() public {
        vm.startPrank(ASSIGNER);
        vm.expectRevert(MonExp.LengthMismatch.selector);
        registry.assignExp(ALICE, _ids(0, 1), _ids(5));
        vm.expectRevert(MonExp.InvalidMonId.selector);
        registry.assignExp(ALICE, _ids(6), _ids(5));
    }

    /// @dev Repeated mons add up, including across storage words (16 mons each), and levels draw facets.
    function test_assignExp_accumulatesInAnyOrder() public {
        _createMonsUpTo(17);
        uint256[] memory mons = new uint256[](4);
        uint256[] memory amounts = new uint256[](4);
        (mons[0], mons[1], mons[2], mons[3]) = (0, 16, 0, 1);
        (amounts[0], amounts[1], amounts[2], amounts[3]) = (3, 4, 7, 1);
        vm.prank(ASSIGNER);
        registry.assignExp(ALICE, mons, amounts);
        assertEq(registry.getExp(ALICE, 0), 10);
        assertEq(registry.getExp(ALICE, 1), 1);
        assertEq(registry.getExp(ALICE, 16), 4);
        uint256[3] memory facets = [uint256(2), 0, 1];
        for (uint256 i; i < 3; ++i) {
            (uint16 unlocked,) = registry.getFacetData(ALICE, i == 2 ? 16 : i);
            assertEq(_bits(unlocked), facets[i], "one facet per level");
        }
    }

    function test_expStopsAtTheCap() public {
        _aliceMakesTeam();
        vm.prank(ASSIGNER);
        registry.assignExp(ALICE, _ids(0, 3), _ids(type(uint64).max, 65534));
        assertEq(registry.getExp(ALICE, 0), 65535);
        _win();
        assertEq(registry.getExp(ALICE, 0), 65535);
        assertEq(registry.getExp(ALICE, 3), 65535);
        assertEq(registry.getExp(ALICE, 1), 0, "no spill into the next mon");
    }
}
