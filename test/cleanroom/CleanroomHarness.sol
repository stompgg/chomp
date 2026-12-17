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

    /// @notice The CPU shell's frame after the first `n` raw entries (no settlement, no event).
    function previewRaw(address p0, address cpu, uint256 teamIndices, bytes calldata entries, uint256 n)
        external
        returns (uint256[50] memory out)
    {
        uint256 f = _cpuFrame(p0, cpu, teamIndices);
        _runRaw(f, entries, n);
        for (uint256 i; i < 50; ++i) {
            out[i] = f.word(i);
        }
    }

    /// @notice A PvP battle's region rebuilt as a frame (all STATIC words loaded).
    function pvpFrame(uint256 handle) external view returns (uint256[50] memory out) {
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
        for (uint256 i; i < 16; ++i) {
            assembly ("memory-safe") {
                v := sload(add(region, add(40, i)))
            }
            out[FrameLib.W_EFFECT + i] = v;
        }
        for (uint256 j; j < 8; ++j) {
            assembly ("memory-safe") {
                v := sload(add(region, add(56, j)))
            }
            out[FrameLib.W_BOOST + j] = v;
        }
    }

    /// @notice Boosted minus base stat for every lane (atk, def, spAtk, spDef, speed).
    function statDeltas(uint256[50] memory frame) external pure returns (int256[5][8] memory d) {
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
