// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {Mon} from "../../src/Structs.sol";
import {RosterData} from "../../src/cleanroom/RosterData.sol";
import {TeamDescLib} from "../../src/cleanroom/TeamDescLib.sol";
import {CleanroomReplayBase} from "./CleanroomReplayBase.sol";
import {ReplaySnapshot} from "./LegacyReplayBase.sol";
import {console} from "forge-std/console.sol";

/// @notice Shared plumbing of the two-engine differentials: random teams over every species with random
///         facets and move selections (CleanroomReplayBase._csvMon), the clean-room team words, and the
///         per-turn log.
///         Env: CLEANROOM_DIFF_SEED replays one seed; CLEANROOM_DIFF_FOCUS = mon id + 1 puts that species
///         in slot 0 of both teams; CLEANROOM_DIFF_LOG=true (with -vv) logs every turn.
abstract contract DifferentialBase is CleanroomReplayBase {
    uint256 constant MAX_TURNS = 60;

    bool diffLog;
    uint256 diffFocus;

    struct Side {
        Mon[] legacy;
        uint256[4] s; // STATIC_S words
        uint256[4] m; // STATIC_M words (the selected move records)
        uint256 desc; // the team's descriptors (TeamDescLib), which decode to s and m
    }

    function setUp() public virtual {
        _setUpLegacy();
        _setUpCleanroom();
        diffLog = vm.envOr("CLEANROOM_DIFF_LOG", false);
        diffFocus = vm.envOr("CLEANROOM_DIFF_FOCUS", uint256(0));
    }

    /// @dev A random team: four species (any of the 16), each with a random facet (0-12) and up to four
    ///      distinct pool positions in a random order.
    function _side(uint256 seed, uint256 side) internal view returns (Side memory out) {
        out.legacy = new Mon[](4);
        for (uint256 i; i < 4; i++) {
            uint256 r = _rand(seed, 100 + side * 10 + i);
            uint256 monId = diffFocus != 0 && i == 0 ? diffFocus - 1 : r % 16;
            uint256 poolLen = RosterData.pool(monId).length;
            uint256 unpicked = (uint256(1) << poolLen) - 1;
            uint256 n;
            uint256 picks;
            for (uint256 k; k < 16 && n < 4; k++) {
                uint256 pos = (r >> (8 + 4 * k)) % poolLen;
                if ((unpicked >> pos) & 1 != 0) {
                    unpicked &= ~(uint256(1) << pos);
                    picks |= pos << (n << 2);
                    n++;
                }
            }
            for (uint256 k = n; k < 4; k++) {
                picks |= TeamDescLib.PICK_EMPTY << (k << 2);
            }
            _setMon(out, i, monId, _rand(r, 13) % 13, picks);
        }
    }

    /// @dev Puts mon `i` (_csvMon: the legacy Mon, its descriptor and the STATIC words it decodes to,
    ///      checked against each other) in `out`.
    function _setMon(Side memory out, uint256 i, uint256 monId, uint256 facet, uint256 picks) internal view {
        (Mon memory mon, uint256 desc, uint256 s, uint256 m) = _csvMon(monId, facet, picks);
        out.legacy[i] = mon;
        out.s[i] = s;
        out.m[i] = m;
        out.desc |= desc << (i << 5);
    }

    /// @dev Sets both legacy teams and returns the clean-room team words
    ///      [p0 S x4 | p0 M x4 | p1 S x4 | p1 M x4].
    function _teams(Side memory a, Side memory b) internal returns (uint256[16] memory w) {
        legacyRegistry.setTeam(p0, a.legacy);
        legacyRegistry.setTeam(p1, b.legacy);
        for (uint256 i; i < 4; i++) {
            w[i] = a.s[i];
            w[4 + i] = a.m[i];
            w[8 + i] = b.s[i];
            w[12 + i] = b.m[i];
        }
        if (diffLog) {
            for (uint256 l; l < 8; l++) {
                uint256 sw = w[(l >> 2) * 8 + (l & 3)];
                console.log("lane/monId/stamina", l, (sw >> 88) & 0xFF, (sw >> 76) & 0xF);
                console.log("   speed/moves", (sw >> 64) & 0xFFF, w[(l >> 2) * 8 + 4 + (l & 3)]);
            }
        }
    }

    /// @dev Both engines' lanes after a turn (HP + 1e5, stamina, and any status, skip, KO or stat
    ///      difference).
    function _logAfter(ReplaySnapshot memory st, ReplaySnapshot memory cs) internal pure {
        for (uint256 l; l < 8; l++) {
            console.log(
                "  after lane legacy/cr hp", l, uint256(st.hpDelta[l] + 100000), uint256(cs.hpDelta[l] + 100000)
            );
            console.log("     legacy/cr stamina", uint256(st.stamina[l]), uint256(cs.stamina[l]));
            if (st.status[l] != cs.status[l] || st.skip[l] != cs.skip[l] || st.ko[l] != cs.ko[l]) {
                console.log(
                    "     legacy/cr status*4+skip*2+ko",
                    st.status[l] * 4 + (st.skip[l] ? 2 : 0) + (st.ko[l] ? 1 : 0),
                    cs.status[l] * 4 + (cs.skip[l] ? 2 : 0) + (cs.ko[l] ? 1 : 0)
                );
            }
            for (uint256 k; k < 5; k++) {
                if (st.statDelta[l][k] != cs.statDelta[l][k]) {
                    console.log(
                        "     stat lane*10+k / legacy / cr (+1e4)",
                        l * 10 + k,
                        uint256(st.statDelta[l][k] + 10000),
                        uint256(cs.statDelta[l][k] + 10000)
                    );
                }
            }
        }
    }
}
