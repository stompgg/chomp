// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import "../lib/forge-std/src/Test.sol";

import "../src/Constants.sol";
import "../src/Structs.sol";

import {Engine} from "../src/Engine.sol";
import {GachaTeamRegistry} from "../src/game-layer/GachaTeamRegistry.sol";
import {MonExp} from "../src/game-layer/MonExp.sol";
import {PlayerProfile} from "../src/game-layer/PlayerProfile.sol";
import {Variants} from "../src/game-layer/Variants.sol";
import {Ownable} from "../src/lib/Ownable.sol";
import {MockGachaRNG} from "./mocks/MockGachaRNG.sol";

/// @dev EIP-2935's history contract, for the lookback past the 256 blocks `blockhash` covers.
contract MockBlockHashHistory {
    mapping(uint256 => bytes32) public hashes;

    function set(uint256 number, bytes32 value) external {
        hashes[number] = value;
    }

    fallback(bytes calldata input) external returns (bytes memory) {
        bytes32 value = hashes[abi.decode(input, (uint256))];
        require(value != 0);
        return abi.encode(value);
    }
}

contract VariantsTest is Test {
    // Alice's roll for mon 0 is 77 with the first hash (wins below CHANCE) and 1102 with the second.
    bytes32 constant WINNING_HASH = bytes32(uint256(15));
    bytes32 constant LOSING_HASH = bytes32(uint256(29));

    address constant ALICE = address(1);
    address constant BOB = address(2);
    address constant HISTORY = 0x0000F90827F1C53a10cb7A02335B175320002935;

    uint16 constant COST = 16;
    uint16 constant CHANCE = 1000; // 10%
    uint8 constant GUARANTEED_AT = 7;
    uint256 constant MAX_EXP = 180;

    // Alice owns 0, 3, 4, 5 (mock RNG is 0): 0 and 3 are maxed, 4 is one exp short, 5 has none.
    Engine engine;
    GachaTeamRegistry registry;

    function setUp() public {
        vm.warp(10 days);
        vm.roll(1000);
        engine = new Engine(GAME_MOVES_PER_MON);
        registry = _deploy(GachaTeamRegistry(address(0)));
        vm.prank(ALICE);
        registry.firstRoll(0);
        registry.assignExp(ALICE, _ids(0, 3), _ids(MAX_EXP, MAX_EXP));
        registry.assignExp(ALICE, _one(4), _one(MAX_EXP - 1));
        registry.assignExp(ALICE, _one(1), _one(MAX_EXP)); // maxed but not owned
        registry.assignPoints(ALICE, 1000);
    }

    function _deploy(GachaTeamRegistry previous) internal returns (GachaTeamRegistry r) {
        r = new GachaTeamRegistry(4, 4, engine, new MockGachaRNG(), previous);
        uint256[] memory moves = new uint256[](5);
        for (uint256 i; i < 5; ++i) {
            moves[i] = (i + 1) << 200;
        }
        MonStats memory stats;
        (stats.hp, stats.stamina, stats.speed, stats.attack) = (100, 5, 100, 100);
        (stats.defense, stats.specialAttack, stats.specialDefense) = (100, 100, 100);
        for (uint256 i; i < 18; ++i) {
            r.createMon(i, stats, moves, _one(1), new bytes32[](0), new bytes32[](0));
        }
        r.setVariantConfig(COST, CHANCE, GUARANTEED_AT, 1 days);
        r.setVariantMons(type(uint184).max);
    }

    function _one(uint256 a) internal pure returns (uint256[] memory out) {
        out = new uint256[](1);
        out[0] = a;
    }

    function _ids(uint256 a, uint256 b) internal pure returns (uint256[] memory out) {
        out = new uint256[](2);
        (out[0], out[1]) = (a, b);
    }

    function _attempt(uint256 monId) internal {
        vm.prank(ALICE);
        registry.attemptVariant(monId);
    }

    function _attemptAndReveal(uint256 monId, bool win) internal {
        _attempt(monId);
        vm.roll(vm.getBlockNumber() + 1);
        registry.setVariantConfig(COST, win ? 10_000 : 0, GUARANTEED_AT, 1 days);
        assertEq(registry.revealVariant(ALICE), win);
        skip(1 days);
    }

    function _assign(uint256 mons, uint256 equipped) internal {
        vm.prank(ALICE);
        registry.assignVariants(mons, equipped);
    }

    function _assertVariants(uint256 owned, uint256 equipped) internal view {
        (uint256 actualOwned, uint256 actualEquipped) = registry.getVariants(ALICE);
        assertEq(actualOwned, owned, "owned");
        assertEq(actualEquipped, equipped, "equipped");
    }

    // ----- Who can attempt -----

    function test_attemptNeedsAnOwnedMaxLevelMon() public {
        vm.expectRevert(Variants.NotVariantMonOwner.selector);
        _attempt(1);
        vm.expectRevert(Variants.MonNotMaxLevel.selector);
        _attempt(4);
        registry.assignExp(ALICE, _one(4), _one(1));
        _attempt(4);
    }

    function test_attemptChargesPoints() public {
        registry.setVariantConfig(1001, CHANCE, GUARANTEED_AT, 1 days);
        vm.expectRevert(PlayerProfile.InsufficientPoints.selector);
        _attempt(3);
        registry.assignPoints(ALICE, 1);
        vm.expectEmit(address(registry));
        emit Variants.VariantAttempt(ALICE, 3, 1001);
        _attempt(3);
        assertEq(registry.pointsBalance(ALICE), 0);
    }

    function test_attemptNeedsAnEnabledMon() public {
        registry.setVariantMons(1 << 3);
        registry.setVariantConfig(COST, CHANCE, GUARANTEED_AT, 1 days); // keeps the mons
        vm.expectRevert(Variants.VariantNotAvailable.selector);
        _attempt(0);
        _attempt(3);
    }

    function test_oneAttemptPerDayAcrossMons() public {
        _attempt(0);
        vm.roll(block.number + 1);
        registry.revealVariant(ALICE);
        skip(1 days - 1);
        vm.expectRevert(Variants.VariantOnCooldown.selector);
        _attempt(3);
        skip(1);
        _attempt(3);
    }

    function test_onlyOwnerConfigures() public {
        vm.startPrank(ALICE);
        vm.expectRevert(Ownable.Unauthorized.selector);
        registry.setVariantConfig(0, 10_000, 1, 0);
        vm.expectRevert(Ownable.Unauthorized.selector);
        registry.setVariantMons(1);
    }

    // ----- Reveal -----

    function test_revealWaitsForTheNextBlock() public {
        vm.expectRevert(Variants.NoVariantToReveal.selector);
        registry.revealVariant(ALICE);
        _attempt(0);
        vm.expectRevert(Variants.VariantNotReady.selector);
        registry.revealVariant(ALICE);
        vm.roll(block.number + 1);
        registry.revealVariant(ALICE);
        vm.expectRevert(Variants.NoVariantToReveal.selector);
        registry.revealVariant(ALICE);
    }

    function test_attemptBlockHashDecides() public {
        uint256 number = vm.getBlockNumber(); // `block.number` would be re-read after the roll
        _attempt(0);
        vm.roll(number + 1);
        vm.setBlockhash(number, LOSING_HASH);
        assertFalse(registry.revealVariant(ALICE));
        _assertVariants(0, 0);

        skip(1 days);
        _attempt(0);
        vm.roll(number + 2);
        vm.setBlockhash(number + 1, WINNING_HASH);
        vm.expectEmit(address(registry));
        emit Variants.VariantResult(ALICE, 0, 0);
        vm.prank(BOB); // Anyone can reveal
        assertTrue(registry.revealVariant(ALICE));
        _assertVariants(1, 0);

        skip(1 days);
        vm.expectRevert(Variants.VariantAlreadyOwned.selector);
        _attempt(0);
    }

    /// @dev Misses count across mons, start over after a win, and the guaranteed win needs no reveal.
    function test_seventhAttemptInARowWinsAtOnce() public {
        _attemptAndReveal(0, false);
        _attemptAndReveal(0, true);
        registry.assignExp(ALICE, _one(4), _one(1));
        for (uint256 i; i < GUARANTEED_AT - 1; ++i) {
            _attemptAndReveal(i % 2 == 0 ? 3 : 4, false);
        }
        _assertVariants(1, 0);
        _attempt(3);
        _assertVariants(1 | (1 << 3), 0);
        Variants.VariantAttempts memory state = registry.variantAttempts(ALICE);
        assertEq(state.pendingBlock, 0);
        assertEq(state.misses, 0);
    }

    function test_lateRevealReadsTheHistoryContract() public {
        _attempt(0);
        uint256 number = vm.getBlockNumber();
        vm.etch(HISTORY, address(new MockBlockHashHistory()).code);
        MockBlockHashHistory(HISTORY).set(number, WINNING_HASH);
        vm.roll(number + 8000);
        assertTrue(registry.revealVariant(ALICE));
    }

    function test_expiredAttemptIsAMissThatCounts() public {
        registry.setVariantConfig(COST, 10_000, GUARANTEED_AT, 1 days);
        _attempt(0);
        vm.roll(vm.getBlockNumber() + 10_000);
        skip(1 days);
        _attempt(3); // settles the last one
        _assertVariants(0, 0);
        assertEq(registry.variantAttempts(ALICE).misses, 1);
    }

    /// @dev The attempt shares its word with the points and streak a battle end rebuilds.
    function test_battleEndKeepsThePendingAttempt() public {
        _attemptAndReveal(0, false);
        _attempt(3);
        BattleEndContext memory ctx;
        (ctx.p0, ctx.p1, ctx.winner, ctx.p1KOBitmap) = (ALICE, BOB, ALICE, 0xF);
        vm.mockCall(address(engine), abi.encodeCall(engine.getBattleEndContext, (bytes32(0))), abi.encode(ctx));
        bytes memory before = abi.encode(registry.variantAttempts(ALICE));
        uint256 points = registry.pointsBalance(ALICE);
        vm.prank(address(engine));
        registry.onBattleEnd(bytes32(0));
        assertGt(registry.pointsBalance(ALICE), points);
        assertEq(abi.encode(registry.variantAttempts(ALICE)), before);
    }

    // ----- Equip -----

    /// @dev Mons 0 and 17 sit in different storage words.
    function test_assignSetsOnlyTheListedMons() public {
        vm.prank(ALICE);
        registry.roll(14); // Every mon
        registry.assignExp(ALICE, _one(17), _one(MAX_EXP));
        _attemptAndReveal(0, true);
        vm.expectRevert(Variants.VariantNotOwned.selector);
        _assign(1 | (1 << 17), 1 | (1 << 17));
        _attemptAndReveal(17, true);

        _assign(1 | (1 << 17), type(uint256).max);
        _assertVariants(1 | (1 << 17), 1 | (1 << 17));
        _assign(1 << 17, 0);
        _assertVariants(1 | (1 << 17), 1);
    }

    function test_equippedVariantShowsInTheRosterWord() public {
        _attemptAndReveal(3, true);
        (Mon[] memory plainTeam,, uint256 plain,,) = registry.getTeams(ALICE, 0, ALICE, 0);
        _assign(1 << 3, 1 << 3);
        // Alice's lead team is 0, 3, 4, 5.
        (Mon[] memory team,, uint256 p0Roster, uint256 p1Roster,) = registry.getTeams(ALICE, 0, ALICE, 0);
        assertEq(p0Roster, plain | (1 << 60));
        assertEq(p1Roster, p0Roster);
        assertEq(abi.encode(team), abi.encode(plainTeam), "looks only");
        registry.publishMonPage();
        (,, p0Roster,,) = registry.getTeams(ALICE, 0, ALICE, 0);
        assertEq(p0Roster, plain | (1 << 60));
    }

    function test_variantsAndMovesShareAWord() public {
        _attemptAndReveal(0, true);
        assertEq(registry.getMoveSelection(ALICE, 0), 0xF, "still the default moves");
        _assign(1, 1);
        uint8[] memory selection = new uint8[](1);
        selection[0] = 0x17;
        vm.prank(ALICE);
        registry.assignMoves(_one(0), selection);
        _assertVariants(1, 1);
        _assign(1, 0);
        assertEq(registry.getMoveSelection(ALICE, 0), 0x17);
    }

    // ----- Batching -----

    function _loadoutCalls(uint8 moveSelection) internal view returns (bytes[] memory calls) {
        (uint256[] memory positions, uint256[] memory swapped) = (_ids(0, 1), _ids(3, 0));
        uint8[] memory selection = new uint8[](1);
        selection[0] = moveSelection;
        calls = new bytes[](3);
        calls[0] = abi.encodeCall(registry.updateTeam, (0, positions, swapped));
        calls[1] = abi.encodeCall(registry.assignVariants, (1 << 3, 1 << 3));
        calls[2] = abi.encodeCall(registry.assignMoves, (_one(0), selection));
    }

    function test_multicallAppliesEveryCallAsTheCaller() public {
        _attemptAndReveal(3, true);
        bytes[] memory calls = _loadoutCalls(0x17);
        vm.prank(ALICE);
        registry.multicall(calls);
        assertEq(registry.getMonRegistryIndicesForTeam(ALICE, 0)[0], 3);
        _assertVariants(1 << 3, 1 << 3);
        assertEq(registry.getMoveSelection(ALICE, 0), 0x17);
    }

    function test_multicallRevertsWholeWithTheCallsOwnError() public {
        _attemptAndReveal(3, true);
        bytes[] memory calls = _loadoutCalls(0);
        vm.prank(ALICE);
        vm.expectRevert(MonExp.EmptyMoveSelection.selector);
        registry.multicall(calls);
        assertEq(registry.getMonRegistryIndicesForTeam(ALICE, 0)[0], 0);
        _assertVariants(1 << 3, 0);
    }

    // ----- Migration -----

    function test_migrateKeepsVariantsAndThePendingAttempt() public {
        _attemptAndReveal(3, true);
        _assign(1 << 3, 1 << 3);
        _attempt(0);
        bytes memory before = abi.encode(registry.variantAttempts(ALICE));
        registry = _deploy(registry);
        vm.prank(ALICE);
        registry.migrate();
        _assertVariants(1 << 3, 1 << 3);
        assertEq(abi.encode(registry.variantAttempts(ALICE)), before);
    }
}
