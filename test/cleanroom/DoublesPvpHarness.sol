// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {CleanroomCatalog} from "../../src/cleanroom/CleanroomCatalog.sol";
import {CleanroomDoublesEngine} from "../../src/cleanroom/CleanroomDoublesEngine.sol";
import {FrameLib} from "../../src/cleanroom/FrameLib.sol";
import {TeamDescLib} from "../../src/cleanroom/TeamDescLib.sol";

/// @notice Test-only views and entries over the doubles PvP shell, the doubles twin of CleanroomHarness:
///         an unsigned one-turn entry that runs the production path (_loadPvp, _runPair, _finishPvp:
///         lazy load from the region, commit of dirty words) minus the signature check, a start from an
///         explicit match descriptor, and the region rebuilt as a frame. A test-side subclass: the
///         shipped engine is unchanged.
contract DoublesPvpHarness is CleanroomDoublesEngine {
    constructor(CleanroomCatalog c) CleanroomDoublesEngine(c) {}

    /// @notice Test-only PvP start from an explicit match descriptor (TeamDescLib), bypassing the catalog
    ///         and the offer; p0 = caller. Bumps the region's generation like any start.
    function startDoublesDesc(uint256 regionIndex, address p1, uint256 version, uint256 desc)
        external
        returns (uint256)
    {
        uint256 oldHdr = FrameLib.rload(REGION_BASE + regionIndex * REGION_WORDS, FrameLib.R_HDR);
        return _writeRegion(regionIndex, oldHdr, msg.sender, p1, version, desc, address(0));
    }

    /// @notice Test-only unsigned turn from the two side wire words (submitSlotTurnAndExecute minus the
    ///         signature check and the staged-turn drain).
    function executeSlotTurn(uint256 handle, uint256 side0, uint256 side1) external returns (uint256 winnerPlusOne) {
        (uint256 f, uint256 region) = _loadPvp(handle);
        winnerPlusOne = _runPair(f, side0, side1);
        _finishPvp(f, region, handle, winnerPlusOne);
    }

    /// @notice A PvP battle's region rebuilt as a frame (all STATIC words loaded; EFFECT and BOOST words
    ///         as stored, so only those within the live counts are meaningful).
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
        for (uint256 j; j < 16; ++j) {
            out[FrameLib.W_BOOST + j] = FrameLib.rload(region, FrameLib.R_BOOST + j);
        }
    }
}
