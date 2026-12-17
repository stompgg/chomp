// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {CleanroomCatalog} from "../../src/cleanroom/CleanroomCatalog.sol";
import {CleanroomEngine} from "../../src/cleanroom/CleanroomEngine.sol";
import {FrameLib} from "../../src/cleanroom/FrameLib.sol";
import {SinglesKernel} from "../../src/cleanroom/SinglesKernel.sol";

/// @notice Test-only views over the clean-room engine: the CPU frame after n entries, the PvP
///         region words, and folded stats. Kept out of CleanroomEngine so its size is the shells'.
contract CleanroomHarness is CleanroomEngine {
    using FrameLib for uint256;

    constructor(CleanroomCatalog c) CleanroomEngine(c) {}

    /// @notice Test-only unsigned start (p0 = caller).
    function startPvp(uint256 regionIndex, address p1, uint256 teamIndices) external returns (uint256) {
        return _startRegion(regionIndex, msg.sender, p1, teamIndices, address(0));
    }

    /// @notice Test-only unsigned turn from a (p0 | p1) legacy wire word: the production flow
    ///         (submitTurnAndExecute) minus the signature check, for differential and per-turn gas tests.
    function executePvpTurn(uint256 handle, uint256 entry) external returns (uint256 winnerPlusOne) {
        uint256 region = REGION_BASE + (handle >> 16) * REGION_WORDS;
        uint256 f = _loadPvp(region, handle);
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

    /// @notice Test-only PvP start from explicit STATIC words [p0 S x4 | p0 M x4 | p1 S x4 | p1 M x4], for
    ///         randomized move selections the catalog stand-in cannot express.
    function startPvpWords(uint256 regionIndex, address p1, uint256[16] calldata w) external returns (uint256 handle) {
        uint256 region = REGION_BASE + regionIndex * REGION_WORDS;
        uint256 p0Word;
        assembly ("memory-safe") {
            p0Word := sload(region)
        }
        uint256 gen = ((p0Word >> FrameLib.GEN_SHIFT) + 1) & 0xFFFF;
        uint256 core = uint256(2) << FrameLib.FLAG_SHIFT;
        for (uint256 i; i < 4; ++i) {
            core |= FrameLib.baseStaminaOf(w[i]) << (FrameLib.laneShift(i) + FrameLib.STAMINA_SHIFT);
            core |= FrameLib.baseStaminaOf(w[8 + i]) << (FrameLib.laneShift(4 + i) + FrameLib.STAMINA_SHIFT);
        }
        uint256 newP0 = uint256(uint160(msg.sender)) | (gen << FrameLib.GEN_SHIFT)
            | (uint256(uint40(block.timestamp)) << FrameLib.START_SHIFT);
        assembly ("memory-safe") {
            sstore(region, newP0)
            sstore(add(region, 1), p1)
            sstore(add(region, 2), core)
        }
        for (uint256 i; i < 4; ++i) {
            uint256 a = w[i];
            uint256 b = w[4 + i];
            uint256 c = w[8 + i];
            uint256 d = w[12 + i];
            assembly ("memory-safe") {
                sstore(add(region, add(8, i)), a)
                sstore(add(region, add(24, i)), b)
                sstore(add(region, add(12, i)), c)
                sstore(add(region, add(28, i)), d)
            }
        }
        handle = (regionIndex << 16) | gen;
    }

    /// @notice A PvP battle's region rebuilt as a frame (all STATIC words loaded).
    function pvpFrame(uint256 handle) external view returns (uint256[69] memory out) {
        uint256 region = REGION_BASE + (handle >> 16) * REGION_WORDS;
        uint256 v;
        assembly ("memory-safe") {
            v := sload(add(region, 2))
        }
        out[FrameLib.W_CORE] = v;
        assembly ("memory-safe") {
            v := sload(region)
        }
        out[FrameLib.W_P0] = v;
        assembly ("memory-safe") {
            v := sload(add(region, 1))
        }
        out[FrameLib.W_P1] = v;
        for (uint256 i; i < 8; ++i) {
            assembly ("memory-safe") {
                v := sload(add(region, add(8, i)))
            }
            out[FrameLib.W_STATIC_S + i] = v;
            assembly ("memory-safe") {
                v := sload(add(region, add(24, i)))
            }
            out[FrameLib.W_STATIC_M + i] = v;
        }
        for (uint256 i; i < 27; ++i) {
            assembly ("memory-safe") {
                v := sload(add(region, add(40, i)))
            }
            out[FrameLib.W_EFFECT + i] = v;
        }
        for (uint256 j; j < 16; ++j) {
            assembly ("memory-safe") {
                v := sload(add(region, add(80, j)))
            }
            out[FrameLib.W_BOOST + j] = v;
        }
    }

    /// @notice Boosted minus base stat for every lane (atk, def, spAtk, spDef, speed).
    function statDeltas(uint256[69] memory frame) external pure returns (int256[5][8] memory d) {
        uint256 f;
        assembly ("memory-safe") {
            f := frame
        }
        for (uint256 l; l < 8; ++l) {
            uint256 s = f.word(FrameLib.W_STATIC_S + l);
            for (uint256 k; k < 5; ++k) {
                uint256 base = FrameLib.baseStatOf(s, k);
                d[l][k] = int256(SinglesKernel.foldStat(f, l, k, base)) - int256(base);
            }
        }
    }
}
