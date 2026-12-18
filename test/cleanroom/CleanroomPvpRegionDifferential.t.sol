// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {FrameLib} from "../../src/cleanroom/FrameLib.sol";
import {DoublesHarness} from "./DoublesHarness.sol";
import {ReplaySnapshot} from "./LegacyReplayBase.sol";
import {PvpRegionBase} from "./PvpRegionBase.sol";
import {console} from "forge-std/console.sol";

/// @notice The PvP shells' lazy-load path against legacy: the production flow, one turn per call, every
///         call reloading from the region (only the words the turn touches: the actives' STATIC words,
///         their effect buckets, the global bucket, the live boost words) and committing only dirty words.
///         The other differentials run on fully loaded frames (CleanroomDoublesDifferential through
///         DoublesHarness.step) or compare the singles shell turn by turn without reuse or signed entries.
///         Here, for singles and doubles:
///         - a signed start over catalog teams, and each turn submitted by a random entry point: the
///           harness's unsigned turn, the signed submit-and-execute, or the compact calldata entry;
///         - on odd seeds the region first holds a finished random battle (turns of its own, a different
///           match), so the new battle starts over stale effect, boost and ring words, as a recycled
///           production region does;
///         - after every turn the region, rebuilt as a frame, is compared with legacy (all eight lanes,
///           actives, flag, winner, turn id) and, in doubles, bit for bit with a fully loaded clean-room
///           frame run on the same turns (CORE, P1's battle bits, STATIC words, live EFFECT and BOOST
///           words).
///         CLEANROOM_DIFF_SEED replays one seed; CLEANROOM_DIFF_LOG=true logs turns.
contract CleanroomPvpRegionDifferentialTest is PvpRegionBase {
    uint256 constant REGION = 21;

    DoublesHarness dh;

    function setUp() public override {
        super.setUp();
        dh = new DoublesHarness(catalog);
    }

    /// @dev A prior-game length from `seed` (0 = a fresh region): odd seeds recycle the region.
    function _priorTurns(uint256 seed) internal pure returns (uint256) {
        return seed & 1 == 0 ? 0 : 4 + (seed >> 8) % 40;
    }

    function testFuzz_doublesRegionDifferential(uint256 seed) public {
        seed = vm.envOr("CLEANROOM_DIFF_SEED", seed);
        Side memory a = _side(seed, 0);
        Side memory b = _side(seed, 1);
        uint256[16] memory w = _teams(a, b);
        _setCatalogTeams(a.desc, b.desc);
        vm.warp(vm.getBlockTimestamp() + 1);
        bytes32 key = _startLegacyDoubles();
        dh.startWords(p0, p1, V_CSV, w);
        if (_priorTurns(seed) != 0) {
            _priorDoubles(_rand(seed, 0x9B10), REGION, _priorTurns(seed));
        }
        uint256 handle = _doublesStart(REGION);

        ReplaySnapshot memory st = _legacySnapshot(key);
        Slots memory sl = _legacySlots(key);
        for (uint256 t; t < MAX_TURNS && st.winner == 2; t++) {
            uint256[] memory pair = _pairFor(_rand(seed, 5000 + t), st, sl);
            legacy.executeBatchedSlotTurns(key, pair);
            legacy.resetCallContext();
            dh.step(pair[0], pair[1]);
            _doublesTurn(REGION, handle, t, pair[0], pair[1], _rand(seed, 7000 + t) % 3);

            st = _legacySnapshot(key);
            sl = _legacySlots(key);
            uint256[69] memory fr = dpe.pvpFrame(handle);
            ReplaySnapshot memory cs = _frameSnapshot(fr);
            Slots memory csl = _crSlots(fr);
            string memory at = string.concat("doubles region seed ", vm.toString(seed), " turn ", vm.toString(t));
            // Slot lanes compared below; the singles-shaped fields are not meaningful in doubles.
            cs.actives = st.actives;
            cs.flag = st.flag;
            _assertSame(st, cs, t, "doubles region");
            for (uint256 i; i < 4; i++) {
                assertEq(csl.actives[i], sl.actives[i], string.concat(at, " slot ", vm.toString(i)));
            }
            assertEq(csl.flag, sl.flag, string.concat(at, " flag"));
            if (diffLog) {
                uint256[69] memory lf = dh.frame();
                console.log("turn / how", t, _rand(seed, 7000 + t) % 3);
                console.log("  global bucket words (p1 count / region w0 / loaded w0)", FrameLib.bucketWordsOf(fr[FrameLib.W_P1], 8), fr[FrameLib.W_EFFECT + 24], lf[FrameLib.W_EFFECT + 24]);
                console.log("  pair", pair[0], pair[1]);
            }
            _assertFramesEqual(fr, dh.frame(), at);
        }
    }

    function testFuzz_singlesRegionDifferential(uint256 seed) public {
        seed = vm.envOr("CLEANROOM_DIFF_SEED", seed);
        Side memory a = _side(seed, 0);
        Side memory b = _side(seed, 1);
        uint256 match_ = a.desc | (b.desc << 128);
        _teams(a, b);
        _setCatalogTeams(a.desc, b.desc);
        vm.warp(vm.getBlockTimestamp() + 1);
        bytes32 key = _legacyStart();
        if (_priorTurns(seed) != 0) {
            _priorSingles(_rand(seed, 0x9B10), REGION, _priorTurns(seed));
        }
        uint256 handle = _singlesStart(REGION);

        ReplaySnapshot memory st = _legacySnapshot(key);
        uint256 hpOutOfLane; // as in CleanroomDifferential: lanes whose KO'd HP left the clean room's 15 bits
        for (uint256 t; t < MAX_TURNS && st.winner == 2; t++) {
            uint256 r = _rand(seed, 1000 + t);
            bool turn0 = st.turnId == 0;
            uint256 m0 = _pick(r, st, 0, turn0 || st.flag == 0, S_SWITCH_PCT, S_REST_PCT, match_);
            uint256 m1 = _pick(r >> 128, st, 1, turn0 || st.flag == 1, S_SWITCH_PCT, S_REST_PCT, match_);
            uint256 entry = _entry(m0, m1, r);
            _legacyStep(key, entry);
            _singlesTurn(REGION, handle, t, entry, _rand(seed, 7000 + t) % 3);

            st = _legacySnapshot(key);
            ReplaySnapshot memory crs = _singlesSnap(handle);
            for (uint256 l; l < 8; l++) {
                if (!st.ko[l]) {
                    hpOutOfLane &= ~(uint256(1) << l);
                } else if (st.hpDelta[l] < FrameLib.HP_MIN) {
                    hpOutOfLane |= uint256(1) << l;
                }
                if ((hpOutOfLane >> l) & 1 != 0) {
                    crs.hpDelta[l] = st.hpDelta[l] < FrameLib.HP_MIN ? FrameLib.HP_MIN : st.hpDelta[l];
                }
            }
            _assertSame(st, crs, t, "singles region");
        }
    }
}
