// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {FrameLib} from "../../src/cleanroom/FrameLib.sol";
import {ReplaySnapshot} from "./LegacyReplayBase.sol";
import {PvpRegionBase} from "./PvpRegionBase.sol";

/// @notice Stage-then-drain against straight play, singles and doubles, with real signatures. A random
///         game is played one signed (or unsigned-harness) turn per call in a reference region; its turns
///         are then replayed in a second region of the same teams by a random schedule: stage 0 to 6
///         turns (now and then a full 16-turn ring, so the ring wraps), then drain them with
///         executeBuffered or by submitting the next turn (which runs the staged turns first, in one load
///         and one commit). The staged region must equal the reference after every drain, must not
///         change while turns are only staged, and must end in the same state and with the same winner.
///         Some seeds stage one or two turns past the game's end (a drain stops at game over and ignores
///         the rest), and odd seeds start both regions over a finished prior battle's stale words.
///         CLEANROOM_DIFF_SEED replays one seed.
contract CleanroomPvpStageDrainTest is PvpRegionBase {
    uint256 constant REF = 30;
    uint256 constant STG = 31;
    uint256 constant RING = 16;

    /// @dev How many turns to stage this round: mostly 0-6, one round in eight a full ring.
    function _stageCount(uint256 r) internal pure returns (uint256) {
        return r % 8 == 0 ? RING : (r >> 8) % 7;
    }

    function testFuzz_singlesStageDrain(uint256 seed) public {
        seed = vm.envOr("CLEANROOM_DIFF_SEED", seed);
        Side memory a = _side(seed, 0);
        Side memory b = _side(seed, 1);
        uint256 match_ = a.desc | (b.desc << 128);
        _setCatalogTeams(a.desc, b.desc);
        vm.warp(vm.getBlockTimestamp() + 1);
        if (seed & 1 != 0) {
            _priorSingles(_rand(seed, 0x9B10), REF, 6 + (seed >> 8) % 30);
            _priorSingles(_rand(seed, 0x9B11), STG, 6 + (seed >> 16) % 30);
        }
        uint256 ref = _singlesStart(REF);
        uint256 stg = _singlesStart(STG);

        // Straight play: one turn per call, a random entry point each; frames[t] is the state after t turns.
        uint256[] memory entries = new uint256[](MAX_TURNS + 2);
        uint256[69][] memory frames = new uint256[69][](MAX_TURNS + 3);
        frames[0] = cr.pvpFrame(ref);
        uint256 n;
        while (n < MAX_TURNS && _singlesSnap(ref).winner == 2) {
            entries[n] = _singlesEntry(seed, n, _singlesSnap(ref), match_);
            _singlesTurn(REF, ref, n, entries[n], _rand(seed, 7000 + n) % 3);
            frames[++n] = cr.pvpFrame(ref);
        }
        // Junk past the end: staged, never run.
        uint256 junk = n < MAX_TURNS && _rand(seed, 0x1A4C) % 3 == 0 ? 1 + _rand(seed, 0x1A4D) % 2 : 0;
        for (uint256 j; j < junk; j++) {
            entries[n + j] = _entry(0, 0, _rand(seed, 0x1A50 + j));
        }

        // Staged replay.
        uint256 done; // turns executed in the staged region
        uint256 next; // turns submitted (executed or staged)
        for (uint256 round; done < n; round++) {
            uint256 r = _rand(seed, 0x5700 + round);
            uint256 k = _stageCount(r);
            uint256 last = n + junk;
            for (uint256 i; i < k && next < last; i++) {
                _singlesStage(stg, next, entries[next]);
                next++;
            }
            _assertFramesEqual(cr.pvpFrame(stg), frames[done], _tag("singles staging only", seed, round));
            // Drain: executeBuffered, or (when a real turn remains unsubmitted) a submit that runs the
            // staged turns first and then itself.
            if (next < n && (r >> 16) % 2 == 0) {
                _singlesTurn(STG, stg, next, entries[next], 1 + (r >> 24) % 2);
                next++;
            } else {
                _call(address(cr), address(0xCAFE), abi.encodeCall(cr.executeBuffered, (stg, p0, p1)));
            }
            done = next > n ? n : next;
            _assertFramesEqual(cr.pvpFrame(stg), frames[done], _tag("singles drain", seed, round));
        }
        assertEq(cr.winnerOf(stg), cr.winnerOf(ref), "winner");
        // A battle that ended must report it and refuse further turns.
        if (cr.winnerOf(ref) != 0) {
            assertEq(_singlesSnap(stg).winner, _singlesSnap(ref).winner, "ended");
        }
    }

    /// @dev Regression: the global bucket held 7 tombstones (removed side markers and effects) and 5 live
    ///      instances when an append found it full. A PvP call starts without the kernel's memory-only
    ///      "tombstone since the last compaction" flag, so the dead slots from earlier calls were never
    ///      compacted; loading a long bucket with dead slots (SinglesKernel.rebuildBucket) now raises the flag.
    function test_regression_fullBucketOfTombstonesMidPass() public {
        testFuzz_doublesStageDrain(
            650508383034717778973154461570277436056101455940790960802769748200601485677
        );
    }

    function testFuzz_doublesStageDrain(uint256 seed) public {
        seed = vm.envOr("CLEANROOM_DIFF_SEED", seed);
        Side memory a = _side(seed, 0);
        Side memory b = _side(seed, 1);
        _setCatalogTeams(a.desc, b.desc);
        vm.warp(vm.getBlockTimestamp() + 1);
        if (seed & 1 != 0) {
            _priorDoubles(_rand(seed, 0x9B10), REF, 6 + (seed >> 8) % 30);
            _priorDoubles(_rand(seed, 0x9B11), STG, 6 + (seed >> 16) % 30);
        }
        uint256 ref = _doublesStart(REF);
        uint256 stg = _doublesStart(STG);

        uint256[2][] memory words = new uint256[2][](MAX_TURNS + 2);
        uint256[69][] memory frames = new uint256[69][](MAX_TURNS + 3);
        frames[0] = dpe.pvpFrame(ref);
        uint256 n;
        while (n < MAX_TURNS) {
            uint256[69] memory fr = frames[n];
            ReplaySnapshot memory st = _frameSnapshot(fr);
            if (st.winner != 2) {
                break;
            }
            uint256[] memory pair = _pairFor(_rand(seed, 5000 + n), st, _crSlots(fr));
            words[n] = [pair[0], pair[1]];
            _doublesTurn(REF, ref, n, pair[0], pair[1], _rand(seed, 7000 + n) % 3);
            frames[++n] = dpe.pvpFrame(ref);
        }
        uint256 junk = n < MAX_TURNS && _rand(seed, 0x1A4C) % 3 == 0 ? 1 + _rand(seed, 0x1A4D) % 2 : 0;
        for (uint256 j; j < junk; j++) {
            words[n + j] = [_rand(seed, 0x1A50 + j) >> 128, _rand(seed, 0x1A60 + j) >> 128];
        }

        uint256 done;
        uint256 next;
        for (uint256 round; done < n; round++) {
            uint256 r = _rand(seed, 0x5700 + round);
            uint256 k = _stageCount(r);
            uint256 last = n + junk;
            for (uint256 i; i < k && next < last; i++) {
                _doublesStage(stg, next, words[next][0], words[next][1]);
                next++;
            }
            _assertFramesEqual(dpe.pvpFrame(stg), frames[done], _tag("doubles staging only", seed, round));
            if (next < n && (r >> 16) % 2 == 0) {
                _doublesTurn(STG, stg, next, words[next][0], words[next][1], 1 + (r >> 24) % 2);
                next++;
            } else {
                _call(address(dpe), address(0xCAFE), abi.encodeCall(dpe.executeBuffered, (stg, p0, p1)));
            }
            done = next > n ? n : next;
            _assertFramesEqual(dpe.pvpFrame(stg), frames[done], _tag("doubles drain", seed, round));
        }
        assertEq(dpe.winnerOf(stg), dpe.winnerOf(ref), "winner");
    }

    function _tag(string memory what, uint256 seed, uint256 round) internal pure returns (string memory) {
        return string.concat(what, " seed ", vm.toString(seed), " round ", vm.toString(round));
    }
}
