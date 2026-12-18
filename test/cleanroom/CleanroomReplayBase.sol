// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {Type} from "../../src/Enums.sol";
import {TypeCalcLib} from "../../src/types/TypeCalcLib.sol";
import {INLINE_STAMINA_REGEN_RULESET, NO_OP_MOVE_INDEX, SWITCH_MOVE_INDEX} from "../../src/Constants.sol";
import {IRuleset} from "../../src/IRuleset.sol";
import {Battle, Mon, MonStats} from "../../src/Structs.sol";
import {CleanroomCatalog} from "../../src/cleanroom/CleanroomCatalog.sol";
import {FrameLib} from "../../src/cleanroom/FrameLib.sol";
import {RosterData} from "../../src/cleanroom/RosterData.sol";
import {RosterLib} from "../../src/cleanroom/RosterLib.sol";
import {TeamDescLib} from "../../src/cleanroom/TeamDescLib.sol";
import {ParityKitBundle} from "./ParityKitBundle.sol";
import {IMatchmaker} from "../../src/matchmaker/IMatchmaker.sol";
import {defaultBattle} from "../abstract/SlotWire.sol";
import {CleanroomHarness} from "./CleanroomHarness.sol";
import {CorpusMoveTags} from "./CorpusMoveTags.sol";
import {LegacyReplayBase, ReplaySnapshot} from "./LegacyReplayBase.sol";
import {RecordedGames} from "./RecordedGames.sol";
import {ReplayData} from "./ReplayData.sol";

/// @notice Both engines over the 27-entry mainnet replay: the legacy stack (LegacyReplayBase) and the
///         clean-room engine with the replay's mechanics ported to records and kits.
abstract contract CleanroomReplayBase is LegacyReplayBase {
    /// @dev Roster versions the tests publish: the current CSV roster (row id = mon id) and the
    ///      replay's own roster (its eight mons exactly as played on mainnet: rows 0-3 p0, 4-7 p1).
    uint256 constant V_CSV = 1;
    uint256 constant V_REPLAY = 2;
    /// @dev The roster of recorded real game g (_loadRecorded) is published as version V_RECORDED + g: its
    ///      eight mons' recorded stats.
    uint256 constant V_RECORDED = 3;
    /// @dev A move record's 3-bit stamina cost (processing/cleanroom/generateRoster.py record()).
    uint256 constant REC_STAMINA_SHIFT = 26;

    CleanroomCatalog catalog;
    CleanroomHarness cr;
    address cpu;

    function _setUpCleanroom() internal {
        catalog = new CleanroomCatalog();
        catalog.publishRoster(V_CSV, type(ParityKitBundle).runtimeCode, RosterData.roster());
        catalog.publishRoster(V_REPLAY, type(ParityKitBundle).runtimeCode, _replayRoster());
        catalog.setCurrentRoster(V_CSV);
        cr = new CleanroomHarness(catalog);
        cpu = p1;
        uint256 d = TeamDescLib.DEFAULT_PICKS; // the first four pool moves, as the legacy team stores them
        catalog.setTeam(p0, 0, V_REPLAY, _team(0, 1, 2, 3, d));
        catalog.setTeam(p1, 0, V_REPLAY, _team(4, 5, 6, 7, d));
    }

    /// @dev The replay's roster: one row per replay mon with its exact (facet-adjusted mainnet) stats,
    ///      its species' ability and full pool. Rows 0-3 are p0's team, 4-7 p1's.
    function _replayRoster() internal pure returns (bytes memory) {
        uint256[] memory baseS = new uint256[](8);
        uint256[][] memory pools = new uint256[][](8);
        uint256[4][2] memory ids = [ReplayData.p0Ids(), ReplayData.p1Ids()];
        MonStats[4][2] memory st = [ReplayData.p0Stats(), ReplayData.p1Stats()];
        for (uint256 r; r < 8; r++) {
            baseS[r] = _staticS(ids[r >> 2][r & 3], st[r >> 2][r & 3]);
            pools[r] = RosterData.pool(ids[r >> 2][r & 3]);
        }
        return RosterLib.encode(baseS, pools);
    }

    /// @dev Loads recorded real game `g` (RecordedGames) on both engines: the legacy registry's teams get the
    ///      recorded stats and the species' moves, a roster of those eight mons exactly as recorded is
    ///      published as V_RECORDED + g (rows 0-3 p0, 4-7 p1, as the replay roster), and both catalog team 0s
    ///      name it. Returns the game's wire entries.
    function _loadRecorded(uint256 g) internal returns (uint256[] memory) {
        RecordedGames.Game memory game = RecordedGames.game(g);
        legacyRegistry.setTeam(p0, _legacyTeam(game.p0Ids, game.p0Stats));
        legacyRegistry.setTeam(p1, _legacyTeam(game.p1Ids, game.p1Stats));
        uint256[] memory baseS = new uint256[](8);
        uint256[][] memory pools = new uint256[][](8);
        for (uint256 r; r < 8; r++) {
            uint256 id = r < 4 ? game.p0Ids[r] : game.p1Ids[r - 4];
            baseS[r] = _staticS(id, r < 4 ? game.p0Stats[r] : game.p1Stats[r - 4]);
            pools[r] = RosterData.pool(id);
        }
        catalog.publishRoster(V_RECORDED + g, type(ParityKitBundle).runtimeCode, RosterLib.encode(baseS, pools));
        uint256 d = TeamDescLib.DEFAULT_PICKS;
        catalog.setTeam(p0, 0, V_RECORDED + g, _team(0, 1, 2, 3, d));
        catalog.setTeam(p1, 0, V_RECORDED + g, _team(4, 5, 6, 7, d));
        return game.entries;
    }

    /// @dev A team of rows a-d (facet 0), every mon with picks `picks`.
    function _team(uint256 a, uint256 b, uint256 c, uint256 d, uint256 picks) internal pure returns (uint256) {
        return TeamDescLib.packMon(a, 0, picks) | (TeamDescLib.packMon(b, 0, picks) << 32)
            | (TeamDescLib.packMon(c, 0, picks) << 64) | (TeamDescLib.packMon(d, 0, picks) << 96);
    }

    /// @dev A mon's STATIC_S word: base stats, stamina, types, mon id and ability record.
    function _staticS(uint256 monId, MonStats memory s) internal pure returns (uint256) {
        return uint256(s.hp) | (uint256(s.attack) << 14) | (uint256(s.defense) << 26) | (uint256(s.specialAttack) << 38)
            | (uint256(s.specialDefense) << 50) | (uint256(s.speed) << 64) | (uint256(s.stamina) << 76)
            | (uint256(uint8(s.type1)) << 80) | (uint256(uint8(s.type2)) << 84) | (monId << 88)
            | (RosterData.ability(monId) << 128);
    }

    /// @dev `b` with facet `facet` (0-12) folded in, as the registry folds it (RosterLib.applyFacet, which
    ///      TeamDescLib.t.sol checks against the registry's fold): the stats a legacy team gets.
    function _foldStats(uint256 monId, MonStats memory b, uint256 facet) internal pure returns (MonStats memory s) {
        uint256 w = RosterLib.applyFacet(_staticS(monId, b), facet);
        s = MonStats({
            hp: uint32(w & 0x3FFF),
            stamina: b.stamina,
            speed: uint32((w >> 64) & 0xFFF),
            attack: uint32((w >> 14) & 0xFFF),
            defense: uint32((w >> 26) & 0xFFF),
            specialAttack: uint32((w >> 38) & 0xFFF),
            specialDefense: uint32((w >> 50) & 0xFFF),
            type1: b.type1,
            type2: b.type2
        });
    }

    /// @dev One CSV-roster mon on both engines: the legacy Mon (facet-folded stats, the registry move at
    ///      each picked pool position, in pick order, empty picks dropped) and its clean-room descriptor
    ///      (TeamDescLib.packMon), with the STATIC words the descriptor decodes to, checked against the
    ///      words the legacy Mon gives (`s`: stats; `m`: the picked pool records, KIND_EMPTY past them).
    /// @param picks Four 4-bit pool positions (slot k at bits 4k); PICK_EMPTY ends the list.
    function _csvMon(uint256 monId, uint256 facet, uint256 picks)
        internal
        view
        returns (Mon memory mon, uint256 desc, uint256 s, uint256 m)
    {
        (MonStats memory stats, uint256[] memory words, uint256[] memory abilities) = gachaReg.getMonData(monId);
        uint256[] memory pool = RosterData.pool(monId);
        uint256 n;
        while (n < 4 && (picks >> (n << 2)) & 0xF != TeamDescLib.PICK_EMPTY) {
            n++;
        }
        uint256[] memory moves = new uint256[](n);
        for (uint256 k; k < 4; k++) {
            if (k < n) {
                uint256 pos = (picks >> (k << 2)) & 0xF;
                moves[k] = words[pos];
                m |= pool[pos] << (k << 6);
            } else {
                m |= uint256(FrameLib.KIND_EMPTY) << (k << 6);
            }
        }
        stats = _foldStats(monId, stats, facet);
        mon = Mon({stats: stats, ability: _replayAbility(monId, abilities), moves: moves});
        desc = TeamDescLib.packMon(monId, facet, picks);
        (uint256 ds, uint256 dm) = TeamDescLib.decode(TeamDescLib.open(catalog.rosterAddress(V_CSV)), desc);
        require(ds == _staticS(monId, stats), "descriptor STATIC_S differs from the legacy stats");
        require(dm == m, "descriptor STATIC_M differs from the legacy moves");
        s = ds;
    }

    function _rand(uint256 seed, uint256 salt) internal pure returns (uint256) {
        return uint256(keccak256(abi.encode(seed, salt)));
    }

    /// @dev A (p0 | p1) singles wire entry: each half is move 8 | extra 16 | salt 104, salts from `r`.
    function _entry(uint256 m0, uint256 m1, uint256 r) internal pure returns (uint256) {
        return m0 | (uint256(uint104(r >> 40)) << 24) | (m1 << 128) | (uint256(uint104(r >> 144)) << 152);
    }

    /// @dev One singles side's random move (move 8 | extra 8) for the coming turn, from the current
    ///      legacy state: a switch below `switchPct`% (or when forced), a rest below `restPct`%, else a
    ///      move slot with a small payload (party index or mode), weighted by _weightedSlot against the
    ///      opposing active. `st` needs the actives' stamina and status.
    /// @param match_ The battle's match descriptor (TeamDescLib: lane l's mon at 32l).
    function _pick(
        uint256 r,
        ReplaySnapshot memory st,
        uint256 side,
        bool mustSwitch,
        uint256 switchPct,
        uint256 restPct,
        uint256 match_
    ) internal pure returns (uint256) {
        uint256 roll = r % 100;
        if (mustSwitch || roll < switchPct) {
            // A random live, non-active mon (an invalid target is a no-op on both engines).
            uint256 target = (r >> 8) % 4;
            for (uint256 k; k < 4; k++) {
                uint256 t = (target + k) % 4;
                if (!st.ko[side * 4 + t] && (t != st.actives[side] || st.turnId == 0)) {
                    target = t;
                    break;
                }
            }
            return SWITCH_MOVE_INDEX | (target << 8);
        }
        if (roll < restPct) {
            return NO_OP_MOVE_INDEX;
        }
        uint256 lane = side * 4 + st.actives[side];
        uint256 opp = (side ^ 1) * 4 + st.actives[side ^ 1];
        return _weightedSlot(r >> 16, match_, lane, st.stamina[lane], st.status[opp]) | (((r >> 24) % 4) << 8);
    }

    /// @dev The corpus move-slot choice for the mon in `lane`: the slots it can afford (`stamina` against
    ///      the pool record's cost; a dynamic cost counts as affordable), each with weight 1, or 2 for a
    ///      status move (CorpusMoveTags, generated from moves.csv) when its target has no status
    ///      (`targetStatus` 0). Draws from `r`. If no slot is affordable, falls back to the unweighted
    ///      `r % 4` (the move then fails on both engines, as before the weighting).
    function _weightedSlot(uint256 r, uint256 match_, uint256 lane, int256 stamina, uint256 targetStatus)
        internal
        pure
        returns (uint256)
    {
        uint256 mon = TeamDescLib.monAt(match_, lane);
        uint256 row = mon & TeamDescLib.ROW_MASK;
        uint256[] memory pool = RosterData.pool(row);
        uint256 tags = targetStatus == 0 ? CorpusMoveTags.statusMoves(row) : 0;
        uint256 weights; // 2 bits per slot
        uint256 total;
        for (uint256 k; k < 4; k++) {
            uint256 pos = (mon >> (TeamDescLib.PICKS_SHIFT + (k << 2))) & 0xF;
            if (pos == TeamDescLib.PICK_EMPTY) {
                continue;
            }
            uint256 cost = (pool[pos] >> REC_STAMINA_SHIFT) & 7;
            if (cost != FrameLib.DYNAMIC_STAMINA && int256(cost) > stamina) {
                continue;
            }
            uint256 w = (tags >> pos) & 1 != 0 ? 2 : 1;
            weights |= w << (k << 1);
            total += w;
        }
        if (total == 0) {
            return r % 4;
        }
        uint256 x = r % total;
        for (uint256 k; k < 4; k++) {
            uint256 w = (weights >> (k << 1)) & 3;
            if (x < w) {
                return k;
            }
            x -= w;
        }
        return 0; // unreachable
    }

    /// @dev The corpus policy's pick for the mon in `lane` against the mon in `oppLane`: the affordable
    ///      damaging slot (a physical or special pool move with nonzero base power; a dynamic stamina cost
    ///      counts as affordable) with the highest expected damage, power x accuracy x STAB (3/2 when the
    ///      move's type is one of the user's) x the type chart against each of the target's types (x0, x1/2,
    ///      x1, x2). Stats, status and effects are not modelled. Ties go to the earliest slot. `found` is
    ///      false when no slot qualifies.
    function _bestSlot(uint256 match_, uint256 lane, int256 stamina, uint256 oppLane)
        internal
        pure
        returns (uint256 slot, bool found)
    {
        uint256 mon = TeamDescLib.monAt(match_, lane);
        uint256 row = mon & TeamDescLib.ROW_MASK;
        uint256[] memory pool = RosterData.pool(row);
        uint256 own = RosterData.baseStatic(row);
        uint256 opp = RosterData.baseStatic(TeamDescLib.monAt(match_, oppLane) & TeamDescLib.ROW_MASK);
        uint256 best;
        for (uint256 k; k < 4; k++) {
            uint256 pos = (mon >> (TeamDescLib.PICKS_SHIFT + (k << 2))) & 0xF;
            if (pos == TeamDescLib.PICK_EMPTY) {
                continue;
            }
            uint256 rec = pool[pos];
            uint256 cost = (rec >> REC_STAMINA_SHIFT) & 7;
            uint256 class = (rec >> 33) & 3;
            uint256 power = (rec >> 18) & 0xFF;
            if ((cost != FrameLib.DYNAMIC_STAMINA && int256(cost) > stamina) || class > 1 || power == 0) {
                continue;
            }
            uint256 mtype = (rec >> 29) & 0xF;
            uint256 dmg = power * ((rec >> 38) & 0x7F); // accuracy in percent
            if (mtype < 14) {
                if (mtype == ((own >> FrameLib.S_TYPE1_SHIFT) & 0xF) || mtype == ((own >> FrameLib.S_TYPE2_SHIFT) & 0xF)) {
                    dmg = dmg * 3 / 2;
                }
                for (uint256 t; t < 2; t++) {
                    uint256 dt = (opp >> (FrameLib.S_TYPE1_SHIFT + (t << 2))) & 0xF;
                    if (dt < 14) {
                        dmg = dmg * TypeCalcLib.getTypeEffectiveness(Type(mtype), Type(dt), 100) / 100;
                    }
                }
            }
            if (dmg > best) {
                (best, slot, found) = (dmg, k, true);
            }
        }
    }

    /// @dev A doubles Battle on the legacy Engine with this contract as matchmaker and move manager.
    function _doublesBattle() internal view returns (Battle memory b) {
        b = defaultBattle(p0, p1, legacyRegistry, address(this), IMatchmaker(address(this)));
        b.ruleset = IRuleset(INLINE_STAMINA_REGEN_RULESET);
    }

    /// @dev Legacy wire words -> 19-byte raw CPU entries.
    function _rawEntries(uint256[] memory e) internal pure returns (bytes memory out) {
        for (uint256 i; i < e.length; i++) {
            uint256 w = e[i];
            out = abi.encodePacked(out, uint8(w), uint16(w >> 8), uint104(w >> 24), uint8(w >> 128), uint16(w >> 136));
        }
    }

    function _frameSnapshot(uint256[69] memory fr) internal view returns (ReplaySnapshot memory s) {
        uint256 c = fr[FrameLib.W_CORE];
        int256[5][8] memory d = cr.statDeltas(fr);
        for (uint256 l; l < 8; l++) {
            uint256 ln = FrameLib.laneOf(c, l);
            s.hpDelta[l] = FrameLib.hpDeltaOf(ln);
            s.stamina[l] = int256(FrameLib.staminaOf(ln));
            s.ko[l] = FrameLib.isKo(ln);
            s.status[l] = FrameLib.statusOf(ln);
            s.skip[l] = ln & FrameLib.SKIP_BIT != 0;
            s.statDelta[l] = d[l];
        }
        s.actives[0] = FrameLib.activeOf(fr[FrameLib.W_P1], 0);
        s.actives[1] = FrameLib.activeOf(fr[FrameLib.W_P1], 1);
        uint256 w = FrameLib.winnerOf(c);
        s.winner = w == 0 ? 2 : w - 1;
        s.flag = FrameLib.flagOf(c);
        s.turnId = FrameLib.turnIdOf(c);
    }

    function _assertSame(ReplaySnapshot memory a, ReplaySnapshot memory b, uint256 entry, string memory tag)
        internal
        pure
    {
        string memory at = string.concat(tag, " entry ", vm.toString(entry));
        for (uint256 l; l < 8; l++) {
            string memory ln = string.concat(at, " lane ", vm.toString(l));
            // The clean-room lane saturates at 15 signed bits (only overkill on a KO'd mon reaches it).
            int256 hp = a.hpDelta[l] < FrameLib.HP_MIN
                ? FrameLib.HP_MIN
                : (a.hpDelta[l] > FrameLib.HP_MAX ? FrameLib.HP_MAX : a.hpDelta[l]);
            assertEq(b.hpDelta[l], hp, string.concat(ln, " hp"));
            assertEq(b.stamina[l], a.stamina[l], string.concat(ln, " stamina"));
            assertEq(b.ko[l], a.ko[l], string.concat(ln, " ko"));
            assertEq(b.status[l], a.status[l], string.concat(ln, " status"));
            assertEq(b.skip[l], a.skip[l], string.concat(ln, " skip"));
            for (uint256 k; k < 5; k++) {
                assertEq(b.statDelta[l][k], a.statDelta[l][k], string.concat(ln, " stat ", vm.toString(k)));
            }
        }
        assertEq(b.actives[0], a.actives[0], string.concat(at, " active0"));
        assertEq(b.actives[1], a.actives[1], string.concat(at, " active1"));
        assertEq(b.winner, a.winner, string.concat(at, " winner"));
        assertEq(b.flag, a.flag, string.concat(at, " flag"));
        assertEq(b.turnId, a.turnId, string.concat(at, " turnId"));
    }
}
