// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import "../../src/Structs.sol";
import {FrameLib} from "../../src/cleanroom/FrameLib.sol";
import {RosterData} from "../../src/cleanroom/RosterData.sol";
import {TeamDescLib} from "../../src/cleanroom/TeamDescLib.sol";
import {DifferentialBase} from "./DifferentialBase.sol";
import {ReplaySnapshot} from "./LegacyReplayBase.sol";
import {console} from "forge-std/console.sol";

/// @notice Two-engine differential: random teams over every species, random move selections and random
///         legal-ish turns, played on the legacy Engine (one batched entry per turn) and the clean-room
///         PvP shell, with the full snapshot compared after every turn. A failing seed reproduces with
///         `forge test --match-test testFuzz_differential --fuzz-seed`; set CLEANROOM_DIFF_SEED to replay one.
contract CleanroomDifferentialTest is DifferentialBase {
    uint256 constant PVP_REGION = 9;
    // Move mix per side: switch below 12%, rest below 22%, else a move slot.
    uint256 constant SWITCH_PCT = 12;
    uint256 constant REST_PCT = 22;

    /// @dev A team of four copies of one species, each holding only the move at pool position `pos`.
    function _monoSide(uint256 monId, uint256 pos) internal view returns (Side memory out) {
        out.legacy = new Mon[](4);
        (MonStats memory stats, uint256[] memory words, uint256[] memory abilities) = gachaReg.getMonData(monId);
        uint256 m = RosterData.pool(monId)[pos];
        for (uint256 k = 1; k < 4; k++) {
            m |= uint256(FrameLib.KIND_EMPTY) << (k << 6);
        }
        for (uint256 i; i < 4; i++) {
            uint256[] memory moves = new uint256[](1);
            moves[0] = words[pos];
            out.legacy[i] = Mon({stats: stats, ability: _replayAbility(monId, abilities), moves: moves});
            _setMon(out, i, TeamDescLib.packMon(monId, 0, pos | 0xFFF0), _staticS(monId, stats), m);
        }
    }

    /// @dev Both engines' battle between `a` and `b` (legacy key, clean-room PvP handle).
    function _start(Side memory a, Side memory b) internal returns (bytes32 key, uint256 handle) {
        _teams(a, b);
        vm.warp(vm.getBlockTimestamp() + 1);
        key = _legacyStart();
        vm.prank(p0);
        handle = cr.startPvpDesc(PVP_REGION, p1, V_CSV, a.desc | (b.desc << 128));
    }

    /// @notice Effective stats past 16 bits: two Pengyms Deadlift (+50% attack and defense, stacking
    ///         multiplicatively) whenever they can afford it, 27 times each. Attack 212 passes 65,535
    ///         at the 15th stack; the 24-bit EFFSTAT lane holds it to the 27th (the 28th saturates).
    function test_deadliftStacking() public {
        (bytes32 key, uint256 handle) = _start(_monoSide(6, 1), _monoSide(6, 1));
        ReplaySnapshot memory st = _legacySnapshot(key);
        uint256 lifts;
        for (uint256 t; lifts < 27; t++) {
            uint256 m0 = 125;
            uint256 m1 = 125;
            if (t > 0) {
                m0 = st.stamina[st.actives[0]] >= 2 ? 0 : 126;
                m1 = st.stamina[4 + st.actives[1]] >= 2 ? 0 : 126;
                assertEq(m0, m1, "both sides lift together");
                if (m0 == 0) {
                    lifts++;
                }
            }
            uint256 entry = _entry(m0, m1, _rand(t, 77));
            _legacyStep(key, entry);
            vm.prank(p0);
            cr.executePvpTurn(handle, entry);
            st = _legacySnapshot(key);
            _assertSame(st, _frameSnapshot(cr.pvpFrame(handle)), t, "deadlift");
        }
        assertGt(st.statDelta[0][0], int256(65535), "attack past 16 bits");
    }

    function testFuzz_differential(uint256 seed) public {
        seed = vm.envOr("CLEANROOM_DIFF_SEED", seed);
        (bytes32 key, uint256 handle) = _start(_side(seed, 0), _side(seed, 1));
        ReplaySnapshot memory st = _legacySnapshot(key);
        uint256 hpOutOfLane; // lanes whose legacy HP delta left the clean room's 15-bit range while KO'd
        for (uint256 t; t < MAX_TURNS && st.winner == 2; t++) {
            uint256 r = _rand(seed, 1000 + t);
            bool turn0 = st.turnId == 0;
            uint256 m0 = _pick(r, st, 0, turn0 || st.flag == 0, SWITCH_PCT, REST_PCT);
            uint256 m1 = _pick(r >> 128, st, 1, turn0 || st.flag == 1, SWITCH_PCT, REST_PCT);
            uint256 entry = _entry(m0, m1, r);
            if (diffLog) {
                console.log("turn", t, m0, m1);
            }
            _legacyStep(key, entry);
            vm.prank(p0);
            cr.executePvpTurn(handle, entry);
            st = _legacySnapshot(key);
            ReplaySnapshot memory crs = _frameSnapshot(cr.pvpFrame(handle));
            if (diffLog) {
                console.log("  after actives/flag legacy", st.actives[0] * 10 + st.actives[1], st.flag);
                console.log("  after actives/flag cr    ", crs.actives[0] * 10 + crs.actives[1], crs.flag);
                _logAfter(st, crs);
            }
            // A KO'd mon's overkill can leave the 15-bit HP lane (PORTING.md, "Representational
            // limits"): from then until a revive the clean room holds HP_MIN plus later changes,
            // legacy the true value. Revives and heal caps are relative, so nothing downstream
            // differs; skip that lane's HP while it is out of range.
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
            _assertSame(st, crs, t, "diff");
        }
    }
}
