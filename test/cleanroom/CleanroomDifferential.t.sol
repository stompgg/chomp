// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import "../../src/Structs.sol";
import {FrameLib} from "../../src/cleanroom/FrameLib.sol";
import {RosterData} from "../../src/cleanroom/RosterData.sol";
import {CleanroomReplayBase} from "./CleanroomReplayBase.sol";
import {ReplaySnapshot} from "./LegacyReplayBase.sol";
import {ReplayData} from "./ReplayData.sol";
import {console} from "forge-std/console.sol";

/// @notice Two-engine differential: random teams (from the species whose ported pool positions are
///         listed in `_allowed`), random move selections, and random legal-ish turns, played on the
///         legacy Engine (one batched entry per turn) and the clean-room PvP shell, with the full
///         snapshot compared after every turn. A failing seed reproduces with
///         `forge test --match-test testFuzz_differential --fuzz-seed`; set CLEANROOM_DIFF_SEED to replay one.
contract CleanroomDifferentialTest is CleanroomReplayBase {
    uint256 constant MAX_TURNS = 60;
    uint256[] species;

    function setUp() public virtual {
        _setUpLegacy();
        _setUpCleanroom();
        for (uint256 id; id < 16; id++) {
            if (_allowed(id) != 0) {
                species.push(id);
            }
        }
    }

    /// @dev Pool positions with a ported implementation, per species. Grows as kits land.
    function _allowed(uint256 monId) internal pure returns (uint256) {
        if (monId == 0) {
            return 0x1F; // Ghouliath: all five
        }
        if (monId == 1) {
            return 0x1F; // Inutia: all five
        }
        if (monId == 2) {
            return 0x1F; // Malalien: all five
        }
        if (monId == 3) {
            return 0x0F; // Iblivion: all four
        }
        if (monId == 4) {
            return 0x0F; // Gorillax: Rock Pull, Pound Ground, Blow, Throw Pebble
        }
        if (monId == 5) {
            return 0x1F; // Sofabbi: Gachachacha, Guest Feature, Unexpected Carrot, Snack Break, All In
        }
        if (monId == 6) {
            return 0x0F; // Pengym: Chill Out, Deadlift, Deep Freeze, Pistol Squat
        }
        if (monId == 7) {
            return 0x0F; // Embursa: Honey Bribe, Set Ablaze, Heat Beacon, Q5
        }
        if (monId == 10) {
            return 0x1F; // Xmon: Contagious Slumber, Vital Siphon, Somniphobia, Old Vengeance, Invoke Taboo
        }
        if (monId == 13) {
            return 0x0F; // Glob: Holy Molt, Water Claw, Holy Water Claw, Get Slippery
        }
        if (monId == 14) {
            return 0x0F; // Mulong: Summon Storm, Grand Respite, Thunderclap, Cloud Strike
        }
        if (monId == 15) {
            return 0x0F; // Rubikid: Brain Scramble, Color Launch, Time Flip, Preordain
        }
        if (monId == 8) {
            return 0x1F; // Volthare: Electrocute, Round Trip, Mega Star Blast, Dual Shock, Quickstorm
        }
        if (monId == 9) {
            return 0x1F; // Aurox: Volatile Punch, Gilded Recovery, Iron Wall, Bull Rush, Big Bellow
        }
        if (monId == 11) {
            return 0x0F; // Ekineki: Bubble Bop, Sneak Attack, Nine Nine Nine, Overflow
        }
        if (monId == 12) {
            return 0x1F; // Nirvamma: Hard Reset, Scary Numbers, Chronoffense, Modal Bolt, Equilibrium
        }
        return 0;
    }

    function _rand(uint256 seed, uint256 salt) internal pure returns (uint256) {
        return uint256(keccak256(abi.encode(seed, salt)));
    }

    struct Side {
        Mon[] legacy;
        uint256[4] s;
        uint256[4] m;
    }

    function _side(uint256 seed, uint256 side) internal view returns (Side memory out) {
        out.legacy = new Mon[](4);
        for (uint256 i; i < 4; i++) {
            uint256 r = _rand(seed, 100 + side * 10 + i);
            uint256 monId = species[r % species.length];
            // CLEANROOM_DIFF_FOCUS = mon id + 1 puts that species in slot 0 of both teams.
            uint256 focus = vm.envOr("CLEANROOM_DIFF_FOCUS", uint256(0));
            if (focus != 0 && i == 0) {
                monId = focus - 1;
            }
            (MonStats memory stats, uint256[] memory words, uint256[] memory abilities) = gachaReg.getMonData(monId);
            uint256[] memory pool = RosterData.pool(monId);
            // Up to four distinct allowed positions, in a random order.
            uint256 allowed = _allowed(monId);
            uint256[] memory sel = new uint256[](4);
            uint256 n;
            uint256 m;
            for (uint256 k; k < 16 && n < 4; k++) {
                uint256 pos = (r >> (8 + 4 * k)) % pool.length;
                if ((allowed >> pos) & 1 != 0) {
                    allowed &= ~(uint256(1) << pos);
                    sel[n] = words[pos];
                    m |= pool[pos] << (n << 6);
                    n++;
                }
            }
            for (uint256 k = n; k < 4; k++) {
                m |= uint256(FrameLib.KIND_EMPTY) << (k << 6);
            }
            uint256[] memory moves = new uint256[](n);
            for (uint256 k; k < n; k++) {
                moves[k] = sel[k];
            }
            uint256 ability = abilities.length > 0 ? abilities[0] : 0;
            if (monId == ReplayData.EMBURSA_ID) {
                // The Embursa kit's rng domain is the replay's Tinderclaws address (etched in setup).
                ability = ((ability >> 160) << 160) | uint256(uint160(ReplayData.MAINNET_TINDERCLAWS));
            }
            out.legacy[i] = Mon({stats: stats, ability: ability, moves: moves});
            out.s[i] = _staticS(monId, stats);
            out.m[i] = m;
        }
    }

    /// @dev One side's move for the coming turn, from the current legacy state.
    function _pick(uint256 r, ReplaySnapshot memory st, uint256 side, bool mustSwitch) internal pure returns (uint256) {
        uint256 roll = r % 100;
        if (mustSwitch || roll < 12) {
            // Switch to a random live, non-active mon (an invalid target is a no-op on both engines).
            uint256 target = (r >> 8) % 4;
            for (uint256 k; k < 4; k++) {
                uint256 t = (target + k) % 4;
                if (!st.ko[side * 4 + t] && (t != st.actives[side] || st.turnId == 0)) {
                    target = t;
                    break;
                }
            }
            return 125 | (target << 8);
        }
        if (roll < 22) {
            return 126;
        }
        // A move slot with a small payload (party index or mode).
        return ((r >> 16) % 4) | (((r >> 24) % 4) << 8);
    }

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
            out.legacy[i] = Mon({stats: stats, ability: abilities.length > 0 ? abilities[0] : 0, moves: moves});
            out.s[i] = _staticS(monId, stats);
            out.m[i] = m;
        }
    }

    /// @notice Effective stats past 16 bits: two Pengyms Deadlift (+50% attack and defense, stacking
    ///         multiplicatively) whenever they can afford it, 27 times each. Attack 212 passes 65,535
    ///         at the 15th stack; the 24-bit EFFSTAT lane holds it to the 27th (the 28th saturates).
    function test_deadliftStacking() public {
        Side memory a = _monoSide(6, 1);
        Side memory b = _monoSide(6, 1);
        legacyRegistry.setTeam(p0, a.legacy);
        legacyRegistry.setTeam(p1, b.legacy);
        vm.warp(vm.getBlockTimestamp() + 1);
        bytes32 key = _legacyStart();
        uint256[16] memory w;
        for (uint256 i; i < 4; i++) {
            w[i] = a.s[i];
            w[4 + i] = a.m[i];
            w[8 + i] = b.s[i];
            w[12 + i] = b.m[i];
        }
        vm.prank(p0);
        uint256 handle = cr.startPvpWords(9, p1, w);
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
            uint256 r = _rand(t, 77);
            uint256 entry = m0 | ((uint256(uint104(r >> 40))) << 24) | (m1 << 128) | (uint256(uint104(r >> 144)) << 152);
            _legacyStep(key, entry);
            vm.prank(p0);
            cr.executePvpTurn(handle, entry);
            st = _legacySnapshot(key);
            _assertSame(st, _frameSnapshot(cr.pvpFrame(handle)), t, "deadlift");
        }
        assertGt(st.statDelta[0][0], int256(65535), "attack past 16 bits");
    }

    function testFuzz_differential(uint256 seed) public virtual {
        seed = vm.envOr("CLEANROOM_DIFF_SEED", seed);
        Side memory a = _side(seed, 0);
        Side memory b = _side(seed, 1);
        legacyRegistry.setTeam(p0, a.legacy);
        legacyRegistry.setTeam(p1, b.legacy);
        vm.warp(vm.getBlockTimestamp() + 1);
        bytes32 key = _legacyStart();
        uint256[16] memory w;
        for (uint256 i; i < 4; i++) {
            w[i] = a.s[i];
            w[4 + i] = a.m[i];
            w[8 + i] = b.s[i];
            w[12 + i] = b.m[i];
        }
        vm.prank(p0);
        uint256 handle = cr.startPvpWords(9, p1, w);
        if (vm.envOr("CLEANROOM_DIFF_LOG", false)) {
            for (uint256 i; i < 8; i++) {
                uint256 sw = w[(i >> 2) * 8 + (i & 3)];
                console.log("lane/monId/stamina", i, (sw >> 88) & 0xFF, (sw >> 76) & 0xF);
                console.log("   moves", w[(i >> 2) * 8 + 4 + (i & 3)]);
            }
        }

        ReplaySnapshot memory st = _legacySnapshot(key);
        uint256 hpOutOfLane; // lanes whose legacy HP delta left the clean room's 15-bit range while KO'd
        for (uint256 t; t < MAX_TURNS && st.winner == 2; t++) {
            uint256 r = _rand(seed, 1000 + t);
            bool turn0 = st.turnId == 0;
            uint256 m0 = _pick(r, st, 0, turn0 || st.flag == 0);
            uint256 m1 = _pick(r >> 128, st, 1, turn0 || st.flag == 1);
            uint256 entry = m0 | ((uint256(uint104(r >> 40))) << 24) | (m1 << 128) | (uint256(uint104(r >> 144)) << 152);
            if (vm.envOr("CLEANROOM_DIFF_LOG", false)) {
                console.log("turn", t, m0, m1);
                console.log("  actives/flag", st.actives[0], st.actives[1], st.flag);
                for (uint256 l; l < 8; l++) {
                    console.log("  lane hp+1e5/stamina/status", l, uint256(st.hpDelta[l] + 100000), uint256(st.stamina[l]) * 10 + st.status[l]);
                }
            }
            _legacyStep(key, entry);
            vm.prank(p0);
            cr.executePvpTurn(handle, entry);
            st = _legacySnapshot(key);
            ReplaySnapshot memory crs = _frameSnapshot(cr.pvpFrame(handle));
            if (vm.envOr("CLEANROOM_DIFF_LOG", false)) {
                console.log("  after: legacy actives / clean room actives", st.actives[0] * 10 + st.actives[1], crs.actives[0] * 10 + crs.actives[1]);
                for (uint256 l; l < 8; l++) {
                    console.log("  after lane hp+1e5/stamina/status legacy | clean room", l, uint256(st.hpDelta[l] + 100000) * 1000 + uint256(st.stamina[l]) * 10 + st.status[l], uint256(crs.hpDelta[l] + 100000) * 1000 + uint256(crs.stamina[l]) * 10 + crs.status[l]);
                }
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
