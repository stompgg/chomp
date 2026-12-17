// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {CleanroomDoublesBase} from "./CleanroomDoublesBase.sol";
import {IKitPublisher} from "./CleanroomReplayBase.sol";
import {DoublesHarness} from "./DoublesHarness.sol";
import {PackedEncoder} from "./PackedEncoder.sol";
import {Vm} from "forge-std/Vm.sol";

/// @notice The packed CPU entry formats (PackedEntries) against the existing stateless formats: every
///         encoding of the same game must reach the same winner, entry count and final frame.
///         - Corpus: the corpus generators' games with seeded salts (raw 19-byte, seeded 8-byte, packed
///           fixed and packed prefix for singles; raw wire pairs and packed for doubles), plus the
///           legacy winner of every finished game.
///         - Fuzz: arbitrary limbs, including escapes (large extraData, odd move bytes, doubles target
///           nibbles that are empty or multi-slot) and forfeits.
contract CleanroomPackedEntriesTest is CleanroomDoublesBase {
    DoublesHarness dh;

    function setUp() public override {
        super.setUp();
        dh = new DoublesHarness(catalog);
        _publishKits(IKitPublisher(address(dh)));
    }

    struct Result {
        uint256 w;
        uint256 n;
        bytes32 h;
    }

    function _singles(uint256 fmt, bytes16 seed, bytes memory e) internal returns (bool ok, Result memory r) {
        try cr.previewGame(p0, cpu, 0, fmt, seed, e) returns (uint256 w, uint256 n, uint256[69] memory fr) {
            return (true, Result(w, n, keccak256(abi.encode(fr))));
        } catch {
            return (false, r);
        }
    }

    function _assertSame(Result memory a, Result memory b, string memory tag) internal pure {
        assertEq(b.w, a.w, string.concat(tag, " winner"));
        assertEq(b.n, a.n, string.concat(tag, " entries"));
        assertEq(b.h, a.h, string.concat(tag, " frame"));
    }

    /// @dev Checks all four singles formats on wire words `e` (a trailing p0 0xFF word is a forfeit).
    function _checkSingles(uint256 s, uint256[] memory e) internal returns (Result memory raw) {
        bytes memory rawB = _rawEntries(e);
        bool ok;
        (ok, raw) = _singles(0, bytes16(0), rawB);
        (bool ok1, Result memory seeded) = _singles(1, bytes16(uint128(s)), PackedEncoder.singlesSeeded(e));
        (bool ok2, Result memory fixedR) = _singles(2, bytes16(0), PackedEncoder.singlesFixed(s, e));
        (bool ok3, Result memory prefix) = _singles(3, bytes16(0), PackedEncoder.singlesPrefix(s, e));
        assertEq(ok1, ok, "seeded reverts as raw");
        assertEq(ok2, ok, "fixed reverts as raw");
        assertEq(ok3, ok, "prefix reverts as raw");
        if (ok) {
            _assertSame(raw, seeded, "seeded");
            _assertSame(raw, fixedR, "fixed");
            _assertSame(raw, prefix, "prefix");
        }
    }

    /// @dev The legacy winner (0 / 1) from the batch-complete event among the logs recorded since
    ///      vm.recordLogs(); 2 when none (the context views read freed storage once a battle is over).
    function _legacyWinner() internal returns (uint256) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 single = keccak256("BattleCompleteWithBatchTurns(bytes32,bytes)");
        bytes32 slot = keccak256("BattleCompleteWithBatchSlotTurns(bytes32,bytes)");
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter == address(legacy) && (logs[i].topics[0] == single || logs[i].topics[0] == slot)) {
                bytes memory payload = abi.decode(logs[i].data, (bytes));
                address w;
                assembly ("memory-safe") {
                    w := shr(96, mload(add(payload, 32)))
                }
                return w == p0 ? 0 : (w == p1 ? 1 : 3);
            }
        }
        return 2;
    }

    /// @dev The data of the one event `to` emits for `cd` sent by p0 (the shells' battle summary).
    function _eventOf(address to, bytes memory cd) internal returns (bytes32 topic, bytes memory data) {
        vm.recordLogs();
        vm.prank(p0);
        (bool ok,) = to.call(cd);
        assertTrue(ok, "entry point succeeds");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(logs.length, 1, "one event");
        return (logs[0].topics[1], logs[0].data);
    }

    /// @dev The production entry points (settlement included) agree on the CpuBattle summary, apart from
    ///      the seed field, which the raw path leaves 0.
    function _checkSinglesEntryPoints(uint256 s, uint256[] memory ef) internal {
        bytes memory fB = PackedEncoder.singlesFixed(s, ef);
        (, bytes memory a) = _eventOf(
            address(cr), abi.encodeCall(cr.playCpuGame, (cpu, 0, bytes16(uint128(s)), PackedEncoder.singlesSeeded(ef)))
        );
        (, bytes memory b) = _eventOf(address(cr), abi.encodeCall(cr.playCpuGamePacked, (cpu, 0, fB)));
        (, bytes memory c) = _eventOf(
            address(cr), abi.encodeCall(cr.playCpuGamePackedPrefix, (cpu, 0, PackedEncoder.singlesPrefix(s, ef)))
        );
        (, bytes memory d) =
            _eventOf(address(cr), abi.encodePacked(cr.playCpuGamePackedCompact.selector, cpu, uint32(0), fB));
        assertEq(keccak256(b), keccak256(a), "packed event");
        assertEq(keccak256(c), keccak256(a), "prefix event");
        assertEq(keccak256(d), keccak256(a), "compact event");
    }

    function test_packedSinglesCorpus() public {
        uint256 games = vm.envOr("CORPUS_GAMES", uint256(24));
        uint256 turns;
        uint256 finishedGames;
        for (uint256 g; g < games; g++) {
            uint256 seed = _rand(0xC0FFEE, g);
            _randomTeam(seed, 0, p0);
            _randomTeam(seed, 1, p1);
            vm.warp(vm.getBlockTimestamp() + 1);
            saltSeed = uint64(_rand(seed, 0x5EED));
            vm.recordLogs();
            (uint256[] memory e, bool finished) = _generateSingles(seed);
            uint256 legacyWinner = _legacyWinner();
            Result memory r = _checkSingles(saltSeed, _withForfeit(e));
            _checkSinglesEntryPoints(saltSeed, _withForfeit(e));
            if (finished) {
                // Seeded salts make the legacy game and the clean-room CPU game the same game.
                assertEq(r.w, legacyWinner + 1, "legacy winner");
                assertEq(r.n, e.length, "finished on the last entry");
                finishedGames++;
            } else {
                assertEq(r.w, 2, "forfeit");
            }
            turns += e.length;
        }
        assertGt(finishedGames, 0, "some games finish");
        emit log_named_uint("singles games / turns / finished", games * 1e8 + turns * 1e4 + finishedGames);
    }

    function test_packedDoublesCorpus() public {
        uint256 games = vm.envOr("CORPUS_GAMES", uint256(24));
        uint256 finishedGames;
        for (uint256 g; g < games; g++) {
            uint256 seed = _rand(0xD0B1E5, g);
            _randomTeam(seed, 0, p0);
            _randomTeam(seed, 1, p1);
            vm.warp(vm.getBlockTimestamp() + 1);
            saltSeed = uint64(_rand(seed, 0x5EED));
            vm.recordLogs();
            (uint256[] memory e, bool finished) = _generateDoubles(seed, 1000);
            uint256 legacyWinner = _legacyWinner();
            (uint256 w0, uint256 n0, uint256[69] memory f0) = dh.previewRaw(p0, cpu, 0, e);
            (uint256 w1, uint256 n1, uint256[69] memory f1) =
                dh.previewPacked(p0, cpu, 0, PackedEncoder.doubles(saltSeed, e));
            assertEq(w1, w0, "winner");
            assertEq(n1, n0, "turns");
            assertEq(keccak256(abi.encode(f1)), keccak256(abi.encode(f0)), "frame");
            (, bytes memory ev0) = _eventOf(address(dce), abi.encodeCall(dce.playDoublesRaw, (cpu, 0, e)));
            (, bytes memory ev1) = _eventOf(
                address(dce), abi.encodeCall(dce.playDoublesPacked, (cpu, 0, PackedEncoder.doubles(saltSeed, e)))
            );
            assertEq(keccak256(ev1), keccak256(ev0), "DoublesBattle event");
            if (finished) {
                assertEq(w0, legacyWinner + 1, "legacy winner");
                finishedGames++;
            }
        }
        assertGt(finishedGames, 0, "some games finish");
    }

    /// @dev A random singles limb biased toward the short codes, with escapes.
    function _randLimb(uint256 r) internal pure returns (uint256) {
        uint256 k = r % 16;
        uint256 x = (r >> 8) & 0xFFFF;
        if (k < 6) {
            return (k % 4) | ((x % 4) << 8); // move, small payload
        }
        if (k < 8) {
            return 125 | ((x % 5) << 8); // switch (4 is an invalid target)
        }
        if (k < 10) {
            return 126 | ((k == 9 ? x % 4 : 0) << 8); // rest
        }
        if (k < 12) {
            return (k % 4) | (x << 8); // move, any extraData
        }
        return ((r >> 32) & 0xFF) | (x << 8); // anything (p0 0xFF forfeits)
    }

    function testFuzz_packedSinglesArbitrary(uint256 seed) public {
        uint256 n = 1 + seed % 48;
        uint256[] memory e = new uint256[](n);
        for (uint256 i; i < n; i++) {
            uint256 r = _rand(seed, i);
            e[i] = _randLimb(r) | (_randLimb(r >> 128) << 128);
            // Fill the raw salt so the raw rng matches the seeded and packed ones.
            e[i] |= ((uint256(uint64(seed)) << 16) | (i + 1)) << 24;
        }
        _checkSingles(uint64(seed), e);
    }

    /// @dev A random doubles limb: moves with one-hot, empty or multi-slot target nibbles, switches,
    ///      rests and raw escapes.
    function _randSlot(uint256 r) internal pure returns (uint256) {
        uint256 k = r % 16;
        uint256 x = (r >> 8) & 0xFFFF;
        if (k < 7) {
            return (k % 4) | (((uint256(1) << ((x >> 2) % 4)) << 12 | (x % 4)) << 8);
        }
        if (k < 9) {
            return (k % 4) | ((x % 4) << 8); // no target
        }
        if (k < 11) {
            return 125 | ((x % 5) << 8);
        }
        if (k < 12) {
            return 126;
        }
        if (k < 14) {
            return (k % 4) | (x << 8); // multi-slot nibble or large payload
        }
        return ((r >> 32) & 0xFF) | (x << 8);
    }

    function testFuzz_packedDoublesArbitrary(uint256 seed) public {
        uint256 n = 1 + seed % 40;
        uint256[] memory e = new uint256[](2 * n);
        for (uint256 t; t < n; t++) {
            uint256 r = _rand(seed, t);
            e[2 * t] = _randSlot(r) | (_randSlot(r >> 64) << 24) | (((uint256(uint64(seed)) << 16) | (t + 1)) << 48);
            e[2 * t + 1] = _randSlot(r >> 128) | (_randSlot(r >> 192) << 24);
        }
        bytes memory packed = PackedEncoder.doubles(uint64(seed), e);
        bool ok0;
        bool ok1;
        bytes32 h0;
        bytes32 h1;
        uint256 w0;
        uint256 w1;
        uint256 n0;
        uint256 n1;
        try dh.previewRaw(p0, cpu, 0, e) returns (uint256 w, uint256 nn, uint256[69] memory fr) {
            (ok0, w0, n0, h0) = (true, w, nn, keccak256(abi.encode(fr)));
        } catch {}
        try dh.previewPacked(p0, cpu, 0, packed) returns (uint256 w, uint256 nn, uint256[69] memory fr) {
            (ok1, w1, n1, h1) = (true, w, nn, keccak256(abi.encode(fr)));
        } catch {}
        assertEq(ok1, ok0, "reverts as raw");
        assertEq(w1, w0, "winner");
        assertEq(n1, n0, "turns");
        assertEq(h1, h0, "frame");
    }

    /// @dev Truncated streams stop at the last whole turn: no padding bits decode as a turn.
    function testFuzz_packedTruncation(uint256 seed) public {
        uint256 n = 2 + seed % 20;
        uint256[] memory e = new uint256[](n);
        for (uint256 i; i < n; i++) {
            uint256 r = _rand(seed, i);
            e[i] = (_randLimb(r) & ~uint256(0xFF) | (r % 4)) | ((r >> 128) % 4) << 128;
        }
        uint256 cut = 1 + (seed >> 64) % (n - 1);
        uint256[] memory head = new uint256[](cut);
        for (uint256 i; i < cut; i++) {
            head[i] = e[i];
        }
        (, Result memory full) = _singles(3, bytes16(0), PackedEncoder.singlesPrefix(uint64(seed), head));
        (, Result memory f2) = _singles(2, bytes16(0), PackedEncoder.singlesFixed(uint64(seed), head));
        (, Result memory sd) = _singles(1, bytes16(uint128(uint64(seed))), PackedEncoder.singlesSeeded(head));
        _assertSame(sd, full, "prefix");
        _assertSame(sd, f2, "fixed");
    }
}
