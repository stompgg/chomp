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
    address constant ALICE = address(1);
    address constant BOB = address(2);
    address constant CPU = address(3);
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
        r.setVariantMons(type(uint256).max);
    }

    function _one(uint256 a) internal pure returns (uint256[] memory out) {
        out = new uint256[](1);
        out[0] = a;
    }

    function _ids(uint256 a, uint256 b) internal pure returns (uint256[] memory out) {
        out = new uint256[](2);
        (out[0], out[1]) = (a, b);
    }

    function _on(bool a) internal pure returns (bool[] memory out) {
        out = new bool[](1);
        out[0] = a;
    }

    /// @dev A block hash whose roll for Alice's `monId` wins or loses.
    function _hashFor(uint256 monId, bool win) internal pure returns (bytes32 h) {
        for (uint256 i = 1;; ++i) {
            h = bytes32(i);
            if ((uint256(keccak256(abi.encode(h, ALICE, monId))) % 10_000 < CHANCE) == win) {
                return h;
            }
        }
    }

    function _attempt(uint256 monId) internal {
        vm.prank(ALICE);
        registry.attemptVariant(monId);
    }

    function _attemptAndReveal(uint256 monId, bool win) internal returns (bool) {
        _attempt(monId);
        uint256 number = vm.getBlockNumber(); // `block.number` would be re-read after the roll
        vm.roll(number + 1);
        vm.setBlockhash(number, _hashFor(monId, win));
        bool won = registry.revealVariant(ALICE);
        skip(1 days);
        return won;
    }

    function _equip(uint256 monId, bool equipped) internal {
        vm.prank(ALICE);
        registry.assignVariants(_one(monId), _on(equipped));
    }

    // ----- Who can attempt -----

    function test_attemptChargesPoints() public {
        vm.expectEmit(address(registry));
        emit Variants.VariantAttempt(ALICE, 3, COST);
        _attempt(3);
        assertEq(registry.pointsBalance(ALICE), 1000 - COST);
        (uint256 owned,) = registry.getVariants(ALICE);
        assertEq(owned, 0, "the result waits for the reveal");
    }

    function test_attemptNeedsAnOwnedMaxLevelMon() public {
        vm.expectRevert(Variants.NotVariantMonOwner.selector);
        _attempt(1);
        vm.expectRevert(Variants.MonNotMaxLevel.selector);
        _attempt(4);
        registry.assignExp(ALICE, _one(4), _one(1));
        _attempt(4);
    }

    function test_attemptNeedsPoints() public {
        vm.prank(BOB);
        registry.firstRoll(0);
        registry.assignExp(BOB, _one(0), _one(MAX_EXP));
        registry.assignPoints(BOB, COST - 1);
        vm.prank(BOB);
        vm.expectRevert(PlayerProfile.InsufficientPoints.selector);
        registry.attemptVariant(0);
        registry.assignPoints(BOB, 1);
        vm.prank(BOB);
        registry.attemptVariant(0);
        assertEq(registry.pointsBalance(BOB), 0);
    }

    function test_attemptNeedsAnEnabledMon() public {
        registry.setVariantMons(1 << 3);
        vm.expectRevert(Variants.VariantNotAvailable.selector);
        _attempt(0);
        _attempt(3);
    }

    function test_attemptNeedsAConfig() public {
        registry.setVariantConfig(0, 0, 0, 0);
        vm.expectRevert(Variants.VariantNotAvailable.selector);
        _attempt(0);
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

    function test_turningAttemptsOffDoesNotWinPendingOnes() public {
        _attempt(0);
        registry.setVariantConfig(0, 0, 0, 0);
        vm.roll(block.number + 1);
        assertFalse(registry.revealVariant(ALICE));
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

    function test_winUnlocksOnce() public {
        _attempt(0);
        vm.roll(block.number + 1);
        vm.setBlockhash(block.number - 1, _hashFor(0, true));
        vm.expectEmit(address(registry));
        emit Variants.VariantResult(ALICE, 0, true, 0);
        vm.prank(BOB); // Anyone can reveal
        assertTrue(registry.revealVariant(ALICE));
        (uint256 owned, uint256 equipped) = registry.getVariants(ALICE);
        assertEq(owned, 1);
        assertEq(equipped, 0, "winning does not equip");
        skip(1 days);
        vm.expectRevert(Variants.VariantAlreadyOwned.selector);
        _attempt(0);
    }

    function test_lossUnlocksNothing() public {
        assertFalse(_attemptAndReveal(0, false));
        (uint256 owned,) = registry.getVariants(ALICE);
        assertEq(owned, 0);
    }

    function test_seventhAttemptAlwaysWins() public {
        // Misses count across mons.
        for (uint256 i; i < GUARANTEED_AT - 1; ++i) {
            assertFalse(_attemptAndReveal(i % 2 == 0 ? 0 : 3, false));
        }
        assertTrue(_attemptAndReveal(3, false));
        // The count starts over after a win.
        assertFalse(_attemptAndReveal(0, false));
    }

    function test_earlyWinResetsMisses() public {
        for (uint256 i; i < 5; ++i) {
            _attemptAndReveal(0, false);
        }
        assertTrue(_attemptAndReveal(0, true));
        for (uint256 i; i < GUARANTEED_AT - 1; ++i) {
            assertFalse(_attemptAndReveal(3, false));
        }
        assertTrue(_attemptAndReveal(3, false));
    }

    // ----- Late reveals -----

    function test_lateRevealReadsTheHistoryContract() public {
        _attempt(0);
        uint256 number = vm.getBlockNumber(); // `block.number` would be re-read after the roll
        vm.etch(HISTORY, address(new MockBlockHashHistory()).code);
        MockBlockHashHistory(HISTORY).set(number, _hashFor(0, true));
        vm.roll(number + 8000);
        assertTrue(registry.revealVariant(ALICE));
    }

    function test_expiredAttemptIsAMissThatCounts() public {
        for (uint256 i; i < GUARANTEED_AT - 1; ++i) {
            _attempt(0);
            vm.roll(block.number + 10_000);
            skip(1 days);
        }
        // The next attempt settles the last one, and this one is the seventh.
        _attempt(0);
        vm.roll(block.number + 10_000);
        assertTrue(registry.revealVariant(ALICE), "the guaranteed win cannot expire");
    }

    // ----- Equip -----

    function test_equipNeedsTheVariant() public {
        vm.expectRevert(Variants.VariantNotOwned.selector);
        _equip(0, true);
        _attemptAndReveal(0, true);
        _equip(0, true);
        (, uint256 equipped) = registry.getVariants(ALICE);
        assertEq(equipped, 1);
        _equip(0, false);
        uint256 owned;
        (owned, equipped) = registry.getVariants(ALICE);
        assertEq(owned, 1);
        assertEq(equipped, 0);
        vm.expectRevert(MonExp.LengthMismatch.selector);
        registry.assignVariants(_ids(0, 3), _on(true));
    }

    function test_equippedVariantShowsInTheRosterWord() public {
        _attemptAndReveal(3, true);
        (Mon[] memory plainTeam,, uint256 plain,,) = registry.getTeams(ALICE, 0, ALICE, 0);
        _equip(3, true);
        // Alice's lead team is 0, 3, 4, 5.
        (Mon[] memory team,, uint256 p0Roster, uint256 p1Roster,) = registry.getTeams(ALICE, 0, ALICE, 0);
        assertEq(p0Roster, plain | (1 << 60));
        assertEq(p1Roster, p0Roster);
        assertEq(abi.encode(team), abi.encode(plainTeam), "looks only");
        registry.publishMonPage();
        (,, p0Roster,,) = registry.getTeams(ALICE, 0, ALICE, 0);
        assertEq(p0Roster, plain | (1 << 60));
    }

    function test_cpuTeamKeepsTheDefaultVariant() public {
        address[] memory cpus = new address[](1);
        cpus[0] = CPU;
        registry.setWhitelistedOpponents(cpus, new address[](0));
        uint8[] memory facets = new uint8[](4);
        uint8[] memory selections = new uint8[](4);
        (selections[0], selections[1], selections[2], selections[3]) = (0xFF, 0xFF, 0xFF, 0xFF);
        vm.prank(ALICE);
        registry.setOpponentTeam(CPU, new uint256[](4), facets, selections);
        (,,, uint256 roster,) = registry.getTeams(ALICE, 0, CPU, uint16(uint160(ALICE)));
        for (uint256 i; i < 4; ++i) {
            assertEq((roster >> (i * 32 + 28)) & 0xF, 0);
        }
    }

    function test_variantsAndMovesShareAWord() public {
        _attemptAndReveal(0, true);
        assertEq(registry.getMoveSelection(ALICE, 0), 0xF, "still the default moves");
        _equip(0, true);
        uint8[] memory selection = new uint8[](1);
        selection[0] = 0x17;
        vm.prank(ALICE);
        registry.assignMoves(_one(0), selection);
        (uint256 owned, uint256 equipped) = registry.getVariants(ALICE);
        assertEq(owned, 1);
        assertEq(equipped, 1);
        _equip(0, false);
        assertEq(registry.getMoveSelection(ALICE, 0), 0x17);
    }

    function test_monInTheSecondBucket() public {
        vm.prank(ALICE);
        registry.roll(14); // Every mon
        registry.assignExp(ALICE, _one(17), _one(MAX_EXP));
        _attemptAndReveal(17, true);
        _equip(17, true);
        (uint256 owned, uint256 equipped) = registry.getVariants(ALICE);
        assertEq(owned, 1 << 17);
        assertEq(equipped, 1 << 17);
    }

    // ----- Migration -----

    function test_migrateKeepsVariantsAndMisses() public {
        _attemptAndReveal(3, true);
        _equip(3, true);
        for (uint256 i; i < GUARANTEED_AT - 1; ++i) {
            _attemptAndReveal(0, false);
        }
        GachaTeamRegistry next = _deploy(registry);
        vm.prank(ALICE);
        next.migrate();
        registry = next;
        (uint256 owned, uint256 equipped) = registry.getVariants(ALICE);
        assertEq(owned, 1 << 3);
        assertEq(equipped, 1 << 3);
        assertTrue(_attemptAndReveal(0, false), "six misses carried over");
    }

    function test_migrateFromARegistryWithoutVariants() public {
        GachaTeamRegistry next = _deploy(registry);
        vm.mockCallRevert(address(registry), abi.encodeWithSelector(registry.variantAttempts.selector), "");
        vm.prank(ALICE);
        next.migrate();
        assertEq(next.pointsBalance(ALICE), 1000);
    }
}
