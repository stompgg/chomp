// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {NO_OP_MOVE_INDEX, SWITCH_MOVE_INDEX} from "../../src/Constants.sol";
import {MonStateIndexName} from "../../src/Enums.sol";
import {Mon} from "../../src/Structs.sol";
import {CleanroomDoublesEngine} from "../../src/cleanroom/CleanroomDoublesEngine.sol";
import {CleanroomEngine} from "../../src/cleanroom/CleanroomEngine.sol";
import {FrameLib} from "../../src/cleanroom/FrameLib.sol";
import {RosterData} from "../../src/cleanroom/RosterData.sol";
import {TeamDescLib} from "../../src/cleanroom/TeamDescLib.sol";
import {BatchHelper} from "../abstract/BatchHelper.sol";
import {GasMeasure} from "../abstract/GasMeasure.sol";
import {CleanroomReplayBase} from "./CleanroomReplayBase.sol";
import {ReplaySnapshot} from "./LegacyReplayBase.sol";
import {ReplayData} from "./ReplayData.sol";
import {console} from "forge-std/console.sol";

/// @notice Shared plumbing of the clean-room gas suites: the measured transaction, the random corpus
///         team, the singles corpus generator and the corpus coverage report. Run gas suites on the
///         default (optimized) profile; none of them writes snapshots.
///         Env: CORPUS_COVERAGE=true makes the generators mirror every corpus game on the clean room and
///         the corpus suites print what the games covered (_logCoverage). It adds test gas (raise
///         --gas-limit for the PvP suites on the fast profile); measure with it off.
abstract contract CleanroomGasBase is CleanroomReplayBase, BatchHelper, GasMeasure {
    uint256 constant SINGLES_MAX_TURNS = 60; // then a forfeit
    // Singles corpus move mix: switch below 10%, rest below 20%, else a move slot.
    uint256 constant CORPUS_SWITCH_PCT = 10;
    uint256 constant CORPUS_REST_PCT = 20;

    /// @dev The MegaETH-priced gas of the last `_tx`.
    uint256 lastMega;

    /// @dev Nonzero: the generators use seeded salts instead of random ones. Turn t's p0 / side-0 salt
    ///      is saltSeed << 16 | (t + 1) and the p1 / side-1 salt is 0, so the raw, seeded and packed CPU
    ///      formats (and legacy) all play the same game.
    uint256 saltSeed;

    /// @dev The return word of the last `_tx` (0 if it returned less than 32 bytes).
    uint256 lastRet;

    /// @dev The policy corpus: the share (percent) of a side's acting turns on which it plays its strongest
    ///      affordable damaging move against the opponent's active (_bestSlot) instead of the random mix
    ///      (_pick / _limb); forced switches and the opening send-in are untouched. 0 is the random corpus
    ///      every suite measures by default. Env CORPUS_POLICY sets it for any suite; each corpus suite
    ///      also has a `_policy` twin test that runs it at POLICY_PCT.
    uint256 policyPct;
    uint256 constant POLICY_PCT = 80;

    /// @dev Turn kinds, for the per-turn-type breakdown: the opening send-in turn, a forced replacement
    ///      after a KO, a turn where every acting side plays a move, a turn with at least one voluntary
    ///      switch, and a turn with at least one rest and no switch.
    uint256 constant KIND_OPEN = 0;
    uint256 constant KIND_FORCED = 1;
    uint256 constant KIND_MOVES = 2;
    uint256 constant KIND_SWITCH = 3;
    uint256 constant KIND_REST = 4;
    uint256 constant KINDS = 5;
    /// @dev One byte per turn of the latest generated game: its kind (KIND_*).
    bytes genKinds;

    function setUp() public virtual {
        _setUpLegacy();
        _setUpCleanroom();
        vm.warp(vm.getBlockTimestamp() + 1);
        covOn = vm.envOr("CORPUS_COVERAGE", false);
        policyPct = vm.envOr("CORPUS_POLICY", uint256(0));
    }

    /// @dev The policy's move for a side's turn: with probability policyPct (drawn from `r`), and when an
    ///      affordable damaging move against `oppLane` exists, `hit` and that slot. The caller swaps it into
    ///      the side's random limb (keeping the payload) in place of whatever it rolled, a switch or rest
    ///      included. `lane` is the acting mon's lane.
    function _policySlot(uint256 r, uint256 match_, uint256 lane, int256 stamina, uint256 oppLane)
        internal
        view
        returns (bool hit, uint256 slot)
    {
        if (policyPct == 0 || _rand(r, 0xB01) % 100 >= policyPct) {
            return (false, 0);
        }
        (slot, hit) = _bestSlot(match_, lane, stamina, oppLane);
    }

    /// @dev The kind of a turn from the wire move indices of the sides that act (`moves`: one byte each,
    ///      `n` of them), given whether it is the opening turn and whether a forced switch is pending.
    function _turnKind(bool turn0, bool forced, uint256[4] memory moves, uint256 n) internal pure returns (uint256) {
        if (turn0) {
            return KIND_OPEN;
        }
        if (forced) {
            return KIND_FORCED;
        }
        bool rest;
        for (uint256 i; i < n; i++) {
            if (moves[i] == SWITCH_MOVE_INDEX) {
                return KIND_SWITCH;
            }
            rest = rest || moves[i] == NO_OP_MOVE_INDEX;
        }
        return rest ? KIND_REST : KIND_MOVES;
    }

    /// @dev Addresses cooled before every measured transaction besides its target: each suite's
    ///      working set. The measured values depend on it, so a suite keeps its own.
    function _cooled() internal view virtual returns (address[] memory);

    function _cool(address to) private {
        vm.cool(to);
        address[] memory cooled = _cooled();
        for (uint256 i; i < cooled.length; i++) {
            vm.cool(cooled[i]);
        }
    }

    /// @dev The last call's return data, allocated as solar allocates a `(bool, bytes memory)` call's
    ///      (a length word even when empty), so the test's memory grows as it did before the copy moved
    ///      out of the measured window.
    function _returnData() private pure returns (bytes memory ret) {
        assembly ("memory-safe") {
            let n := returndatasize()
            ret := mload(0x40)
            mstore(ret, n)
            returndatacopy(add(ret, 0x20), 0, n)
            mstore(0x40, add(ret, add(0x20, and(add(n, 31), not(31)))))
        }
    }

    /// @dev One measured transaction (`isolate` makes it its own tx: the 21k base and calldata are
    ///      included). Re-raises the callee's revert data; the copy happens after the measurement.
    function _tx(address from, address to, bytes memory cd) internal returns (uint256 g) {
        _cool(to);
        vm.recordLogs();
        vm.prank(from);
        uint256 g0 = gasleft();
        (bool ok,) = to.call(cd);
        g = g0 - gasleft();
        bytes memory ret = _returnData();
        if (!ok) {
            assembly ("memory-safe") {
                revert(add(ret, 0x20), mload(ret))
            }
        }
        lastRet = ret.length >= 32 ? abi.decode(ret, (uint256)) : 0;
        lastMega = g + _megaEthExtra(cd, vm.getRecordedLogs());
        legacy.resetCallContext();
    }

    /// @dev The battle key a turn signature binds for `handle` on `engine`: the handle with the battle's
    ///      start timestamp (read from its region's HDR word) at bit 40 (CleanroomShellBase._battleKey).
    function _signKey(address engine, uint256 handle) internal view returns (bytes32) {
        uint256 slot = uint256(keccak256("chomp.cleanroom.region")) + (handle >> 16) * 128 + FrameLib.R_HDR;
        uint256 hdr = uint256(vm.load(engine, bytes32(slot)));
        return bytes32(handle | (((hdr >> FrameLib.START_SHIFT) & 0xFFFFFFFFFF) << 40));
    }

    /// @dev Calldata of a p0-signed CleanroomEngine.startPvpSigned for p0 vs p1 (team 0 each) in `region`,
    ///      submitted by p1.
    function _crPvpStartCd(uint256 region, address endHook) internal view returns (bytes memory) {
        return _crPvpStartCd(region, endHook, type(uint64).max);
    }

    /// @dev _crPvpStartCd with an explicit offer deadline.
    function _crPvpStartCd(uint256 region, address endHook, uint64 deadline) internal view returns (bytes memory) {
        CleanroomEngine.PvpOffer memory o = CleanroomEngine.PvpOffer({
            p0: p0,
            p1: p1,
            p0Team: 0,
            p1Team: 0,
            endHook: endHook,
            nonce: uint64(cr.offerNonces(p0)),
            deadline: deadline
        });
        bytes32 structHash = keccak256(
            abi.encode(
                keccak256(
                    "PvpOffer(address p0,address p1,uint16 p0Team,uint16 p1Team,address endHook,uint64 nonce,uint64 deadline)"
                ),
                o.p0,
                o.p1,
                o.p0Team,
                o.p1Team,
                o.endHook,
                o.nonce,
                o.deadline
            )
        );
        (bytes32 r, bytes32 vs) =
            _signTypedCompact(P0_PK, _domainSeparatorFor("CleanroomEngine", address(cr)), structHash);
        return abi.encodeCall(cr.startPvpSigned, (region, o, r, vs));
    }

    /// @dev Calldata of the compact singles turn entry (CleanroomEngine.turnStUVA1) for a committer-first packed turn (as
    ///      submitTurnAndExecute takes it) in region `index`.
    function _compactTurnCd(uint256 index, uint256 packed, bytes32 r, bytes32 vs) internal pure returns (bytes memory) {
        return abi.encodePacked(
            CleanroomEngine.turnStUVA1.selector, uint24(index), uint128(packed), uint128(packed >> 128), r, vs
        );
    }

    /// @dev Calldata of the compact doubles turn entry (CleanroomDoublesEngine.slotTviqK1) in region `index`.
    function _compactSlotTurnCd(uint256 index, uint256 committer, uint256 revealer, bytes32 r, bytes32 vs)
        internal
        pure
        returns (bytes memory)
    {
        return abi.encodePacked(
            CleanroomDoublesEngine.slotTviqK1.selector, uint24(index), uint128(committer), uint128(revealer), r, vs
        );
    }

    /// @dev Games per species deck: a deck holds DECK_GAMES * 8 team slots, DECK_GAMES / 2 copies of each
    ///      of the 16 species, so every block of DECK_GAMES games gives each species the same share of team
    ///      slots (a 24-game corpus: 12 each). Copies are shuffled together, so a team can hold a species
    ///      twice, as with independent draws (about 29% of teams against 33%).
    uint256 constant DECK_GAMES = 12;

    /// @dev Sets up corpus game `g` of the corpus seeded `corpusSeed` on both engines (both team 0s) and
    ///      returns its game seed (`_rand(corpusSeed, g)`, which drives the rest of the game). The species
    ///      come from block g / DECK_GAMES's deck, shuffled from (corpusSeed, block) alone, so any game
    ///      can be reproduced on its own.
    function _corpusGame(uint256 corpusSeed, uint256 g) internal returns (uint256 seed) {
        seed = _rand(corpusSeed, g);
        uint256 n = DECK_GAMES * 8;
        uint256[] memory deck = new uint256[](n);
        for (uint256 k; k < n; k++) {
            deck[k] = k % 16;
        }
        uint256 deckSeed = _rand(_rand(corpusSeed, 0xDEC4), g / DECK_GAMES);
        for (uint256 k = n - 1; k > 0; k--) {
            uint256 j = _rand(deckSeed, k) % (k + 1);
            (deck[k], deck[j]) = (deck[j], deck[k]);
        }
        uint256 at = (g % DECK_GAMES) * 8;
        uint256 a;
        uint256 b;
        for (uint256 i; i < 4; i++) {
            a |= deck[at + i] << (i << 3);
            b |= deck[at + 4 + i] << (i << 3);
        }
        _randomTeam(seed, 0, p0, a);
        _randomTeam(seed, 1, p1, b);
    }

    /// @dev A team on both engines as `player`'s team 0: the species in `species` (8 bits per mon), each
    ///      with a random facet (0-12) and four distinct pool positions drawn from its whole pool in a
    ///      random order (_csvMon: the legacy Mon gets the facet-folded stats and those moves in that
    ///      order, the catalog the matching descriptor).
    function _randomTeam(uint256 seed, uint256 side, address player, uint256 species) internal {
        Mon[] memory legacyTeam = new Mon[](4);
        uint256 team;
        for (uint256 i; i < 4; i++) {
            uint256 r = _rand(seed, 100 + side * 10 + i);
            uint256 monId = (species >> (i << 3)) & 0xFF;
            uint256 picks = _randomPicks(_rand(r, 1), RosterData.pool(monId).length);
            (Mon memory mon, uint256 desc,,) = _csvMon(monId, _rand(r, 2) % (TeamDescLib.MAX_FACET + 1), picks);
            legacyTeam[i] = mon;
            team |= desc << (i << 5);
        }
        legacyRegistry.setTeam(player, legacyTeam);
        catalog.setTeam(player, 0, V_CSV, team);
    }

    /// @dev Both team 0s' match descriptor with each mon's row replaced by its species id (its row in the
    ///      CSV roster), which the move picker's pool and tag lookups take. Teams on the replay roster
    ///      (V_REPLAY: rows 0-7 are the replay's mons) map through ReplayData.
    function _speciesMatch() internal view returns (uint256 m) {
        (uint256 version, uint256 desc) = catalog.getMatchDesc(p0, 0, p1, 0);
        if (version != V_REPLAY) {
            return desc;
        }
        uint256[4][2] memory ids = [ReplayData.p0Ids(), ReplayData.p1Ids()];
        for (uint256 l; l < 8; l++) {
            uint256 mon = TeamDescLib.monAt(desc, l);
            uint256 row = mon & TeamDescLib.ROW_MASK;
            m |= ((mon & ~TeamDescLib.ROW_MASK) | ids[row >> 2][row & 3]) << (l << 5);
        }
    }

    /// @dev Fills `st` with the stamina and status of the mons in `lanes` (a lane bitmask), which the
    ///      move picker reads (`_legacyPickState` leaves them out).
    function _withLanes(bytes32 key, ReplaySnapshot memory st, uint256 lanes) internal view {
        for (uint256 l; l < 8; l++) {
            if ((lanes >> l) & 1 != 0) {
                st.stamina[l] = legacy.getMonCurrentValue(key, l >> 2, l & 3, MonStateIndexName.Stamina);
                st.status[l] = legacy.getMonStatusClass(key, l >> 2, l & 3);
            }
        }
    }

    /// @dev min(4, len) distinct positions of a `len`-move pool in a random order (a partial
    ///      Fisher-Yates shuffle), as descriptor picks; PICK_EMPTY past them.
    function _randomPicks(uint256 r, uint256 len) internal pure returns (uint256 picks) {
        uint256 order = 0xFEDCBA9876543210; // nibble k: position k
        for (uint256 k; k < 4; k++) {
            if (k >= len) {
                picks |= TeamDescLib.PICK_EMPTY << (k << 2);
                continue;
            }
            uint256 j = k + ((r >> (k << 4)) & 0xFFFF) % (len - k);
            uint256 a = (order >> (k << 2)) & 0xF;
            uint256 b = (order >> (j << 2)) & 0xF;
            order = order & ~((uint256(0xF) << (k << 2)) | (uint256(0xF) << (j << 2))) | (b << (k << 2))
                | (a << (j << 2));
            picks |= b << (k << 2);
        }
    }

    /// @dev Plays one random singles game on legacy (one entry per call, legal random moves until game
    ///      over or SINGLES_MAX_TURNS, then a forfeit) and returns its wire entries.
    function _generateSingles(uint256 seed) internal returns (uint256[] memory entries, bool finished) {
        bytes32 key = _corpusStart();
        delete genKinds;
        uint256[] memory buf = new uint256[](SINGLES_MAX_TURNS);
        uint256 n;
        ReplaySnapshot memory st = _legacyPickState(key);
        uint256 match_ = _speciesMatch();
        uint256 h = covOn ? _covStartSingles() : 0;
        for (uint256 t; t < SINGLES_MAX_TURNS && st.winner == 2; t++) {
            uint256 r = _rand(seed, 1000 + t);
            bool turn0 = st.turnId == 0;
            if (!turn0 && st.flag == 2) {
                _withLanes(key, st, (uint256(1) << st.actives[0]) | (uint256(1) << (4 + st.actives[1])));
            }
            uint256 m0 = _pick(r, st, 0, turn0 || st.flag == 0, CORPUS_SWITCH_PCT, CORPUS_REST_PCT, match_);
            uint256 m1 = _pick(r >> 128, st, 1, turn0 || st.flag == 1, CORPUS_SWITCH_PCT, CORPUS_REST_PCT, match_);
            if (policyPct != 0 && !turn0 && st.flag == 2) {
                uint256 l0 = st.actives[0];
                uint256 l1 = 4 + st.actives[1];
                (bool h0, uint256 s0) = _policySlot(r, match_, l0, st.stamina[l0], l1);
                (bool h1, uint256 s1) = _policySlot(r >> 128, match_, l1, st.stamina[l1], l0);
                m0 = h0 ? (m0 & ~uint256(0xFF)) | s0 : m0;
                m1 = h1 ? (m1 & ~uint256(0xFF)) | s1 : m1;
            }
            genKinds.push(bytes1(uint8(_turnKind(turn0, st.flag != 2, [m0 & 0xFF, m1 & 0xFF, 0, 0], 2))));
            uint256 entry = saltSeed == 0 ? _entry(m0, m1, r) : _seededSaltEntry(m0, m1, t);
            _corpusStep(key, entry);
            if (covOn) {
                // Only the sides that act: both on turn 0 and full turns, the switching side otherwise.
                if (turn0 || st.flag != 1) {
                    _covChoice(st.actives[0], m0);
                }
                if (turn0 || st.flag != 0) {
                    _covChoice(4 + st.actives[1], m1);
                }
                cr.executePvpTurn(h, entry);
                _covFrame(cr.pvpFrame(h));
            }
            buf[n++] = entry;
            if (legacy.getBattleContext(key).winnerIndex != 2) {
                finished = true; // snapshot views read freed storage once the battle is over
                break;
            }
            st = _legacyPickState(key);
        }
        if (!finished) {
            vm.prank(p0);
            legacy.forfeit(key);
        }
        entries = _prefix(buf, n);
    }

    /// @dev The free memory pointer, to pass to `_memRelease` at the end of a corpus game. Memory is never
    ///      freed otherwise, so a corpus loop's expansion cost grows quadratically with its games; the
    ///      release lets each game reuse the last one's memory. Use it only where nothing allocated after
    ///      the mark is read after the release. Measured transactions are unaffected: the measured window
    ///      (_tx) expands no memory.
    function _memMark() internal pure returns (uint256 m) {
        assembly ("memory-safe") {
            m := mload(0x40)
        }
    }

    function _memRelease(uint256 m) internal pure {
        assembly ("memory-safe") {
            mstore(0x40, m)
        }
    }

    /// @dev A (p0 | p1) wire entry with entry t's seeded salts (see saltSeed).
    function _seededSaltEntry(uint256 m0, uint256 m1, uint256 t) internal view returns (uint256) {
        return m0 | (((saltSeed << 16) | (t + 1)) << 24) | (m1 << 128);
    }

    /// @dev The generator's legacy start and per-turn step; a suite may measure them.
    function _corpusStart() internal virtual returns (bytes32) {
        return _legacyStart();
    }

    function _corpusStep(bytes32 key, uint256 entry) internal virtual {
        _legacyStep(key, entry);
    }

    /// @dev The first `n` words of `buf`.
    function _prefix(uint256[] memory buf, uint256 n) internal pure returns (uint256[] memory out) {
        out = new uint256[](n);
        for (uint256 i; i < n; i++) {
            out[i] = buf[i];
        }
    }

    /// @dev `e` with a trailing p0 forfeit wire word (move 0xFF).
    function _withForfeit(uint256[] memory e) internal pure returns (uint256[] memory out) {
        out = new uint256[](e.length + 1);
        for (uint256 i; i < e.length; i++) {
            out[i] = e[i];
        }
        out[e.length] = 0xFF;
    }

    /// @dev Calldata gas of `cd` alone: std (16 / 4 per nonzero / zero byte) and MegaETH (176 / 44).
    function _cdCost(bytes memory cd) internal pure returns (uint256 std, uint256 mega) {
        for (uint256 i; i < cd.length; i++) {
            bool z = cd[i] == bytes1(0);
            std += z ? 4 : 16;
            mega += z ? 44 : 176;
        }
    }

    /// @dev Three addresses as a `_cooled()` set.
    function _set(address a, address b, address c) internal pure returns (address[] memory s) {
        s = new address[](3);
        (s[0], s[1], s[2]) = (a, b, c);
    }

    /// @dev Two addresses as a `_cooled()` set.
    function _set(address a, address b) internal pure returns (address[] memory s) {
        s = new address[](2);
        (s[0], s[1]) = (a, b);
    }

    // =========================================================================================
    // Corpus coverage (CORPUS_COVERAGE=true)
    // =========================================================================================

    /// @dev The clean-room region the coverage mirror of a singles corpus game runs in.
    uint256 constant COV_REGION = 250;
    /// @dev Status classes 1-6, as both engines number them.
    string[7] covStatusNames = ["", "burn", "frostbite", "sleep", "panic", "zap", "blessed"];

    bool covOn;
    /// @dev The current game's match descriptor (lane l's mon at 32l).
    uint256 covMatch;
    uint256 covGames;
    uint256 covTurns;
    uint256[16] covSpecies; // team slots per species
    uint256[13] covFacet; // team slots per facet
    uint256[16][16] covMoveTeam; // [species][pool position]: team slots holding the move
    uint256[16][16] covMoveUsed; // [species][pool position]: times an acting mon chose it
    uint256[3] covChoices; // acting choices: move, switch, rest
    uint256[7] covStatusAny; // turns ending with the status on a live mon
    uint256[7] covStatusActive; // turns ending with the status on an active
    uint256[7] covStatusOnsets; // lanes that end a turn with the status and did not start it with it
    uint256 covPrevStatus; // the last frame's status nibble per lane (4 bits per lane)
    uint256 covBoostTurns; // turns ending with a live boost source
    uint256 covBoostSum;
    uint256 covBoostMax;
    uint256 covLocalTurns; // turns ending with a live mon-local effect instance
    uint256 covLocalSum;
    uint256 covLocalMax;
    uint256 covGlobalSum; // global and side-marker instances (bucket 8)
    uint256 covGlobalMax;
    uint256 covEffWordSum; // stored EFFECT words in use (bucket word counts)

    /// @dev Records the current catalog match (both team 0s) as a new coverage game; returns its roster
    ///      version and descriptor. Counts go by species (_speciesMatch).
    function _covTeams() internal returns (uint256 version, uint256 rawDesc) {
        (version, rawDesc) = catalog.getMatchDesc(p0, 0, p1, 0);
        uint256 desc = _speciesMatch();
        covMatch = desc;
        covPrevStatus = 0;
        covGames++;
        for (uint256 l; l < 8; l++) {
            uint256 mon = TeamDescLib.monAt(desc, l);
            uint256 row = mon & TeamDescLib.ROW_MASK;
            covSpecies[row]++;
            covFacet[(mon >> TeamDescLib.FACET_SHIFT) & 0xF]++;
            for (uint256 k; k < 4; k++) {
                uint256 pos = (mon >> (TeamDescLib.PICKS_SHIFT + (k << 2))) & 0xF;
                if (pos != TeamDescLib.PICK_EMPTY) {
                    covMoveTeam[row][pos]++;
                }
            }
        }
    }

    /// @dev Starts the clean-room mirror of a singles corpus game; returns its handle.
    function _covStartSingles() internal returns (uint256) {
        (uint256 version, uint256 desc) = _covTeams();
        vm.prank(p0);
        return cr.startPvpDesc(COV_REGION, p1, version, desc);
    }

    /// @dev One acting mon's choice (`limb`: move 8 | extra 16) by lane (side * 4 + mon).
    function _covChoice(uint256 lane, uint256 limb) internal {
        uint256 idx = limb & 0xFF;
        if (idx < 4) {
            uint256 mon = TeamDescLib.monAt(covMatch, lane);
            covMoveUsed[mon & TeamDescLib.ROW_MASK][(mon >> (TeamDescLib.PICKS_SHIFT + (idx << 2))) & 0xF]++;
            covChoices[0]++;
        } else {
            covChoices[idx == SWITCH_MOVE_INDEX ? 1 : 2]++;
        }
    }

    /// @dev The state a turn ended in (the mirror's frame): statuses, boost sources, effect instances.
    function _covFrame(uint256[69] memory fr) internal {
        covTurns++;
        uint256 c = fr[FrameLib.W_CORE];
        uint256 p1w = fr[FrameLib.W_P1];
        uint256 activeLanes;
        for (uint256 i; i < 4; i++) {
            uint256 a = (p1w >> (FrameLib.ACTIVES_SHIFT + (i << 2))) & 0xF;
            if (a != 0xF) {
                activeLanes |= 1 << ((i >> 1) * 4 + a);
            }
        }
        uint256 seenAny;
        uint256 seenActive;
        uint256 prev = covPrevStatus;
        uint256 next;
        for (uint256 l; l < 8; l++) {
            uint256 ln = FrameLib.laneOf(c, l);
            uint256 st = FrameLib.statusOf(ln);
            next |= st << (l << 2);
            if (st != 0 && st != (prev >> (l << 2)) & 0xF) {
                covStatusOnsets[st]++;
            }
            if (st != 0 && !FrameLib.isKo(ln)) {
                seenAny |= 1 << st;
                if ((activeLanes >> l) & 1 != 0) {
                    seenActive |= 1 << st;
                }
            }
        }
        covPrevStatus = next;
        for (uint256 s = 1; s < 7; s++) {
            covStatusAny[s] += (seenAny >> s) & 1;
            covStatusActive[s] += (seenActive >> s) & 1;
        }
        uint256 boosts; // boost instances (a source is up to three, one per stat group)
        uint256 local;
        uint256 global;
        for (uint256 b; b < FrameLib.BUCKETS; b++) {
            uint256 words = FrameLib.bucketWordsOf(p1w, b);
            covEffWordSum += words;
            for (uint256 j; j < words * 4; j++) {
                uint256 slot = b * FrameLib.BUCKET_SLOTS + j;
                uint256 id = (fr[FrameLib.W_EFFECT + (slot >> 2)] >> ((slot & 3) << 6)) & 0xFFFF;
                if (id & FrameLib.BOOST_TAG != 0) {
                    boosts++;
                } else if (id != 0) {
                    if (b == FrameLib.GLOBAL_BUCKET) {
                        global++;
                    } else {
                        local++;
                    }
                }
            }
        }
        covBoostTurns += boosts != 0 ? 1 : 0;
        covBoostSum += boosts;
        covBoostMax = boosts > covBoostMax ? boosts : covBoostMax;
        covLocalTurns += local != 0 ? 1 : 0;
        covLocalSum += local;
        covLocalMax = local > covLocalMax ? local : covLocalMax;
        covGlobalSum += global;
        covGlobalMax = global > covGlobalMax ? global : covGlobalMax;
    }

    /// @dev `part` of `whole` in basis points.
    function _bps(uint256 part, uint256 whole) internal pure returns (string memory) {
        return vm.toString(whole == 0 ? 0 : part * 10000 / whole);
    }

    /// @dev `x / n` with two decimals.
    function _dec2(uint256 x, uint256 n) internal pure returns (string memory) {
        uint256 v = n == 0 ? 0 : x * 100 / n;
        uint256 f = v % 100;
        return string.concat(vm.toString(v / 100), ".", f < 10 ? "0" : "", vm.toString(f));
    }

    /// @dev Prints the coverage of the games generated so far (CORPUS_COVERAGE=true only).
    function _logCoverage(string memory name) internal view {
        if (!covOn) {
            return;
        }
        uint256 choices = covChoices[0] + covChoices[1] + covChoices[2];
        console.log(string.concat("=== Coverage: ", name, " ==="));
        console.log(
            string.concat(
                "  games ",
                vm.toString(covGames),
                ", turns ",
                vm.toString(covTurns),
                ", acting choices ",
                vm.toString(choices),
                " (move / switch / rest bps: ",
                _bps(covChoices[0], choices),
                " / ",
                _bps(covChoices[1], choices),
                " / ",
                _bps(covChoices[2], choices),
                ")"
            )
        );
        string memory line = "  facets (team slots, facet:count):";
        for (uint256 f; f < 13; f++) {
            line = string.concat(line, " ", vm.toString(f), ":", vm.toString(covFacet[f]));
        }
        console.log(line);
        console.log("  species: team slots | per pool position, team slots / times chosen");
        for (uint256 id; id < 16; id++) {
            line = string.concat("    ", vm.toString(id), ": ", vm.toString(covSpecies[id]), " |");
            uint256 len = RosterData.pool(id).length;
            for (uint256 pos; pos < len; pos++) {
                line = string.concat(
                    line,
                    " p",
                    vm.toString(pos),
                    " ",
                    vm.toString(covMoveTeam[id][pos]),
                    "/",
                    vm.toString(covMoveUsed[id][pos])
                );
            }
            console.log(line);
        }
        {
            uint256 sMin = type(uint256).max;
            uint256 sMax;
            uint256 mMin = type(uint256).max;
            uint256 mMax;
            uint256 moves;
            for (uint256 id; id < 16; id++) {
                sMin = covSpecies[id] < sMin ? covSpecies[id] : sMin;
                sMax = covSpecies[id] > sMax ? covSpecies[id] : sMax;
                uint256 len = RosterData.pool(id).length;
                for (uint256 pos; pos < len; pos++) {
                    uint256 u = covMoveUsed[id][pos];
                    mMin = u < mMin ? u : mMin;
                    mMax = u > mMax ? u : mMax;
                    moves++;
                }
            }
            console.log(
                string.concat(
                    "  spread: species team slots min / max ",
                    vm.toString(sMin),
                    " / ",
                    vm.toString(sMax),
                    "; times chosen over all ",
                    vm.toString(moves),
                    " pool moves min / max ",
                    vm.toString(mMin),
                    " / ",
                    vm.toString(mMax)
                )
            );
        }
        line = "  status share of turns, bps (live mon / an active):";
        for (uint256 st = 1; st < 7; st++) {
            line = string.concat(
                line,
                " ",
                covStatusNames[st],
                " ",
                _bps(covStatusAny[st], covTurns),
                "/",
                _bps(covStatusActive[st], covTurns)
            );
        }
        console.log(line);
        line = "  status onsets (a lane gaining it), per 100 turns:";
        for (uint256 st = 1; st < 7; st++) {
            line = string.concat(line, " ", covStatusNames[st], " ", _dec2(covStatusOnsets[st] * 100, covTurns));
        }
        console.log(line);
        console.log(
            string.concat(
                "  boost instances: turns with one ",
                _bps(covBoostTurns, covTurns),
                " bps, mean ",
                _dec2(covBoostSum, covTurns),
                ", max ",
                vm.toString(covBoostMax)
            )
        );
        console.log(
            string.concat(
                "  effect instances: turns with a mon-local one ",
                _bps(covLocalTurns, covTurns),
                " bps; mean mon-local ",
                _dec2(covLocalSum, covTurns),
                " (max ",
                vm.toString(covLocalMax),
                "), global ",
                _dec2(covGlobalSum, covTurns),
                " (max ",
                vm.toString(covGlobalMax),
                "); EFFECT words in use, mean ",
                _dec2(covEffWordSum, covTurns)
            )
        );
    }
}
