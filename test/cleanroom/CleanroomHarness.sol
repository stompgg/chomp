// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {CleanroomCatalog} from "../../src/cleanroom/CleanroomCatalog.sol";
import {CleanroomEngine} from "../../src/cleanroom/CleanroomEngine.sol";
import {FrameLib} from "../../src/cleanroom/FrameLib.sol";
import {SinglesKernel} from "../../src/cleanroom/SinglesKernel.sol";
import {TeamDescLib} from "../../src/cleanroom/TeamDescLib.sol";

/// @notice Test-only views over the clean-room engine: the CPU frame after n entries, the PvP
///         region words, and folded stats. Kept out of CleanroomEngine so its size is the shells'.
contract CleanroomHarness is CleanroomEngine {
    using FrameLib for uint256;

    constructor(CleanroomCatalog c) CleanroomEngine(c) {}

    /// @notice Test-only unsigned start (p0 = caller).
    function startPvp(uint256 regionIndex, address p1, uint256 teamIndices) external returns (uint256 handle) {
        handle = _startRegion(regionIndex, msg.sender, p1, teamIndices, address(0));
        emit PvpStart(handle, msg.sender, p1);
    }

    /// @notice Test-only unsigned turn from a (p0 | p1) legacy wire word: the production flow
    ///         (submitTurnAndExecute) minus the signature check, for differential and per-turn gas tests.
    function executePvpTurn(uint256 handle, uint256 entry) external returns (uint256 winnerPlusOne) {
        (uint256 f, uint256 region) = _loadPvp(handle);
        winnerPlusOne = _runPacked(f, entry);
        _finishPvp(f, region, handle, winnerPlusOne);
    }

    /// @notice The CPU shell's frame after the first `n` raw entries (no settlement, no event).
    function previewRaw(address p0, address cpu, uint256 teamIndices, bytes calldata entries, uint256 n)
        external
        returns (uint256[69] memory out)
    {
        uint256 f = _cpuFrame(p0, cpu, teamIndices);
        _runRaw(f, entries, n);
        for (uint256 i; i < FrameLib.FRAME_WORDS; ++i) {
            out[i] = f.word(i);
        }
    }

    /// @notice A whole CPU game (no settlement) in one of the stateless entry formats: 0 raw 19-byte,
    ///         1 seeded 8-byte (`seed` is the bytes16 seed), 2 packed fixed, 3 packed prefix. Returns the
    ///         winner, the entries run and the final frame.
    function previewGame(address p0, address cpu, uint256 teamIndices, uint256 format, bytes16 seed, bytes calldata e)
        external
        returns (uint256 winnerPlusOne, uint256 n, uint256[69] memory out)
    {
        uint256 f = _cpuFrame(p0, cpu, teamIndices);
        if (format == 0) {
            (winnerPlusOne, n) = _runRaw(f, e, e.length / RAW_ENTRY_BYTES);
        } else if (format == 1) {
            (winnerPlusOne, n) = _runSeeded(f, seed, e);
        } else {
            (winnerPlusOne, n) = format == 2 ? _runPackedFixed(f, e) : _runPackedPrefix(f, e);
        }
        for (uint256 i; i < FrameLib.FRAME_WORDS; ++i) {
            out[i] = f.word(i);
        }
    }

    /// @notice Test-only PvP start from an explicit match descriptor (TeamDescLib), bypassing the catalog.
    function startPvpDesc(uint256 regionIndex, address p1, uint256 version, uint256 desc) external returns (uint256) {
        uint256 oldHdr = FrameLib.rload(REGION_BASE + regionIndex * REGION_WORDS, FrameLib.R_HDR);
        return _writeRegion(regionIndex, oldHdr, msg.sender, p1, version, desc, address(0));
    }

    /// @notice A PvP battle's region rebuilt as a frame (all STATIC words loaded).
    function pvpFrame(uint256 handle) external view returns (uint256[69] memory out) {
        uint256 region = REGION_BASE + (handle >> HANDLE_INDEX_SHIFT) * REGION_WORDS;
        (uint256 core, uint256 p1Vol) = FrameLib.unpackState(FrameLib.rload(region, FrameLib.R_STATE));
        (uint256 p0Word, uint256 p1Stable) = FrameLib.hdrFrameWords(FrameLib.rload(region, FrameLib.R_HDR));
        out[FrameLib.W_CORE] = core;
        out[FrameLib.W_P0] = p0Word;
        out[FrameLib.W_P1] = p1Stable | p1Vol;
        uint256 desc = FrameLib.rload(region, FrameLib.R_DESC);
        uint256 roster = _rosterOf((out[FrameLib.W_P0] >> FrameLib.ROSTER_SHIFT) & TeamDescLib.MAX_VERSION);
        for (uint256 i; i < 8; ++i) {
            (out[FrameLib.W_STATIC_S + i], out[FrameLib.W_STATIC_M + i]) =
                TeamDescLib.decode(roster, TeamDescLib.monAt(desc, i));
        }
        for (uint256 i; i < 3 * FrameLib.BUCKETS; ++i) {
            out[FrameLib.W_EFFECT + i] = FrameLib.rload(region, FrameLib.R_EFFECT + i);
        }
    }

    /// @notice Boosted minus base stat for every lane (atk, def, spAtk, spDef, speed).
    function statDeltas(uint256[69] memory frame) external pure returns (int256[5][8] memory d) {
        uint256 f;
        assembly ("memory-safe") {
            f := frame
        }
        // A rebuilt region frame has no TMP: have every lane's fold scan its bucket for boosts.
        f.setWordRaw(FrameLib.W_TMP, uint256(0xFF) << FrameLib.TMP_SRC_LANES_SHIFT);
        for (uint256 l; l < 8; ++l) {
            uint256 s = f.word(FrameLib.W_STATIC_S + l);
            for (uint256 k; k < 5; ++k) {
                uint256 base = FrameLib.baseStatOf(s, k);
                d[l][k] = int256(SinglesKernel.foldStat(f, l, k, base)) - int256(base);
            }
        }
    }
}
