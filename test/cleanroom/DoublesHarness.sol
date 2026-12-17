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

    function frame() external view returns (uint256[69] memory out) {
        out = saved;
    }

    function _save(uint256 f) private {
        for (uint256 i; i < FrameLib.FRAME_WORDS; ++i) {
            saved[i] = f.word(i);
        }
    }
}
