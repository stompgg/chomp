// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {CleanroomCatalog} from "../../src/cleanroom/CleanroomCatalog.sol";
import {CleanroomDoublesEngine} from "../../src/cleanroom/CleanroomDoublesEngine.sol";
import {FrameLib} from "../../src/cleanroom/FrameLib.sol";
import {SinglesKernel} from "../../src/cleanroom/SinglesKernel.sol";

/// @notice Test-only doubles driver for the differential: the frame lives in this contract's storage
///         between turns (gas is irrelevant here), one legacy wire-word pair per step.
contract DoublesHarness is CleanroomDoublesEngine {
    using FrameLib for uint256;

    uint256[69] internal saved;

    constructor(CleanroomCatalog c) CleanroomDoublesEngine(c) {}

    function startWords(address p0, address p1, uint256[16] calldata w) external {
        uint256 f = _statelessFrame(p0, p1, w);
        _save(f);
    }

    function step(uint256 side0, uint256 side1) external returns (uint256 winnerPlusOne) {
        uint256 f = _newFrame();
        for (uint256 i; i < FrameLib.FRAME_WORDS; ++i) {
            f.setWordRaw(i, saved[i]);
        }
        // The step index lives past the frame (memory only): rebuild it, as a PvP load does.
        for (uint256 b; b < FrameLib.BUCKETS; ++b) {
            SinglesKernel.rebuildBucket(f, b);
        }
        winnerPlusOne = _runPair(f, side0, side1);
        _save(f);
    }

    /// @notice A whole stateless doubles game over catalog teams from raw wire-word pairs: the winner,
    ///         the turns run and the final frame.
    function previewRaw(address p0, address cpu, uint256 teamIndices, uint256[] calldata entries)
        external
        returns (uint256 winnerPlusOne, uint256 n, uint256[69] memory out)
    {
        uint256 f = _statelessFrame(p0, cpu, catalog.getMatchWords(p0, teamIndices & 0xFFFF, cpu, teamIndices >> 16));
        (winnerPlusOne, n) = _run(f, entries);
        for (uint256 i; i < FrameLib.FRAME_WORDS; ++i) {
            out[i] = f.word(i);
        }
    }

    /// @notice previewRaw for a packed game (playDoublesPacked's format).
    function previewPacked(address p0, address cpu, uint256 teamIndices, bytes calldata packed)
        external
        returns (uint256 winnerPlusOne, uint256 n, uint256[69] memory out)
    {
        uint256 f = _statelessFrame(p0, cpu, catalog.getMatchWords(p0, teamIndices & 0xFFFF, cpu, teamIndices >> 16));
        (winnerPlusOne, n) = _runPacked(f, packed);
        for (uint256 i; i < FrameLib.FRAME_WORDS; ++i) {
            out[i] = f.word(i);
        }
    }

    function frame() external view returns (uint256[69] memory out) {
        out = saved;
    }

    function _save(uint256 f) private {
        for (uint256 i; i < FrameLib.FRAME_WORDS; ++i) {
            saved[i] = f.word(i);
        }
    }
}
