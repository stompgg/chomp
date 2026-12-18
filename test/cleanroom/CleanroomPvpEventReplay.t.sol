// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {CleanroomDoublesEngine} from "../../src/cleanroom/CleanroomDoublesEngine.sol";
import {CleanroomShellBase} from "../../src/cleanroom/CleanroomShellBase.sol";
import {FrameLib} from "../../src/cleanroom/FrameLib.sol";
import {TeamDescLib} from "../../src/cleanroom/TeamDescLib.sol";
import {CleanroomDoublesBase} from "./CleanroomDoublesBase.sol";
import {DoublesHarness} from "./DoublesHarness.sol";
import {Vm} from "forge-std/Vm.sol";

/// @notice The logs alone replay a battle: the start record (PvpStart: players, roster version and match
///         descriptor) and the turn records (CleanroomShellBase._emitTurn: one anonymous log, topic =
///         handle, data turn id 2 | turn word 32). The replay rebuilds the teams only from the start
///         record, never from the catalog, and the players edit their teams between the live game and
///         the replay to prove it. Corpus games are played as production PvP battles
///         (signed start, one signed submit-and-execute per turn) while the logs are recorded; the
///         records alone are then decoded and replayed (odd games submit through the compact entries), and the replay must reach the same state and
///         winner. Singles replays through the PvP shell in a second region (the harness's unsigned
///         turn); doubles through the stateless doubles shell, compared with the PvP region's state.
///         Each game's end record (CleanroomShellBase.PvpEnd: anonymous, topics handle and winner + 1)
///         must name the winner winnerOf reads, and winnerOf must revert once the region is reused.
contract CleanroomPvpEventReplayTest is CleanroomDoublesBase {
    uint256 constant LIVE_REGION = 11;
    uint256 constant REPLAY_REGION = 12;
    uint256 constant GAMES = 4;
    bytes32 constant PVP_START = keccak256("PvpStart(uint256,uint256,uint256,uint256)");

    /// @dev The decoded PvpStart record of `handle` among `logs`.
    struct Start {
        address p0;
        address p1;
        uint256 version;
        uint256 desc;
    }

    function _startRecord(Vm.Log[] memory logs, address engine, uint256 handle) internal pure returns (Start memory st) {
        uint256 n;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter == engine && logs[i].topics[0] == PVP_START && uint256(logs[i].topics[1]) == handle) {
                (uint256 p0v, uint256 p1w, uint256 d) = abi.decode(logs[i].data, (uint256, uint256, uint256));
                st = Start(address(uint160(p0v)), address(uint160(p1w)), p0v >> 160, d);
                n++;
            }
        }
        assertEq(n, 1, "one PvpStart record");
    }

    /// @dev Both players rewrite team 0 (other species, other facets) and the current roster moves on:
    ///      nothing a replay may depend on.
    function _editTeams() internal {
        uint256 d = TeamDescLib.DEFAULT_PICKS;
        catalog.setTeam(p0, 0, V_CSV, TeamDescLib.packMon(12, 3, d) | (TeamDescLib.packMon(13, 5, d) << 32)
            | (TeamDescLib.packMon(14, 7, d) << 64) | (TeamDescLib.packMon(15, 9, d) << 96));
        catalog.setTeam(p1, 0, V_CSV, TeamDescLib.packMon(0, 1, d) | (TeamDescLib.packMon(1, 2, d) << 32)
            | (TeamDescLib.packMon(2, 4, d) << 64) | (TeamDescLib.packMon(3, 6, d) << 96));
    }

    DoublesHarness dh;

    function setUp() public override {
        super.setUp();
        dh = new DoublesHarness(catalog);
    }

    /// @dev The engine's turn records among `logs`, in order: (handle, turn id, word).
    function _records(Vm.Log[] memory logs, address engine)
        internal
        pure
        returns (uint256[] memory handles, uint256[] memory turnIds, uint256[] memory words)
    {
        uint256 n;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter == engine && logs[i].topics.length == 1) {
                n++;
            }
        }
        handles = new uint256[](n);
        turnIds = new uint256[](n);
        words = new uint256[](n);
        n = 0;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter != engine || logs[i].topics.length != 1) {
                continue;
            }
            bytes memory d = logs[i].data;
            require(d.length == 34, "record length");
            uint256 w;
            assembly {
                w := mload(add(d, 0x22))
            }
            handles[n] = uint256(logs[i].topics[0]);
            turnIds[n] = uint256(uint8(d[0])) << 8 | uint8(d[1]);
            words[n] = w;
            n++;
        }
    }

    /// @dev Checks the engine's end records (anonymous, two topics: handle, winner + 1) among `logs`:
    ///      none if `winnerPlusOne` is 0, else exactly one, for `handle`, naming that winner.
    function _checkEnd(Vm.Log[] memory logs, address engine, uint256 handle, uint256 winnerPlusOne) internal pure {
        uint256 n;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter != engine || logs[i].topics.length != 2 || uint256(logs[i].topics[0]) >> 40 != 0) {
                continue;
            }
            n++;
            assertEq(uint256(logs[i].topics[0]), handle, "end record handle");
            assertEq(uint256(logs[i].topics[1]), winnerPlusOne, "end record winner");
            assertEq(logs[i].data.length, 0, "end record data");
        }
        assertEq(n, winnerPlusOne == 0 ? 0 : 1, "end records");
    }

    /// @dev Forfeits `handle` for p0 and checks its end record (p1 wins).
    function _forfeitChecked(address engine, uint256 handle) internal {
        vm.recordLogs();
        vm.prank(p0);
        (bool ok,) = engine.call(abi.encodeWithSignature("forfeitPvp(uint256,address)", handle, p1));
        require(ok, "forfeit");
        _checkEnd(vm.getRecordedLogs(), engine, handle, 2);
    }

    function _signed(uint256 turnId, bytes32 key, uint256 entry, string memory name, address target)
        internal
        view
        returns (uint256 packed, bytes32 r, bytes32 vs)
    {
        return _buildTurnSubmissionForDomain(_domainSeparatorFor(name, target), key, uint64(turnId), entry, P0_PK, P1_PK);
    }

    function test_singlesGamesReplayFromTurnRecords() public {
        for (uint256 g; g < GAMES; g++) {
            uint256 seed = _corpusGame(0xC0FFEE, g);
            vm.warp(vm.getBlockTimestamp() + 1);
            (uint256[] memory e,) = _generateSingles(seed);

            // ---- live: production PvP, logs recorded ----
            bytes memory startCd = _crPvpStartCd(LIVE_REGION, address(0));
            vm.recordLogs();
            vm.prank(p1);
            _callOrBubble(address(cr), startCd);
            // The live region's generation counts p0's starts (only this test starts there).
            uint256 h = (LIVE_REGION << 16) | cr.offerNonces(p0);
            for (uint256 i; i < e.length && cr.winnerOf(h) == 0; i++) {
                (uint256 packed, bytes32 r, bytes32 vs) = _signed(i, _signKey(address(cr), h), e[i], "CleanroomEngine", address(cr));
                vm.prank(i % 2 == 0 ? p0 : p1);
                if (g % 2 == 0) {
                    cr.submitTurnAndExecute(h, packed, r, vs);
                } else {
                    _callOrBubble(address(cr), _compactTurnCd(LIVE_REGION, packed, r, vs)); // the compact entry
                }
            }
            Vm.Log[] memory logs = vm.getRecordedLogs();
            (uint256[] memory hs, uint256[] memory ids, uint256[] memory words) = _records(logs, address(cr));
            assertGt(words.length, 0, "records");
            _checkEnd(logs, address(cr), h, cr.winnerOf(h));

            // ---- replay: the decoded logs only (start and turn records), in a fresh battle ----
            Start memory st = _startRecord(logs, address(cr), h);
            assertEq(st.p0, p0);
            assertEq(st.p1, p1);
            assertEq(st.version, V_CSV);
            _editTeams(); // the replay must not read the catalog
            vm.prank(st.p0);
            uint256 h2 = cr.startPvpDesc(REPLAY_REGION, st.p1, st.version, st.desc);
            for (uint256 i; i < words.length; i++) {
                assertEq(hs[i], h, "record handle");
                assertEq(ids[i], i, "record turn id");
                cr.executePvpTurn(h2, words[i]);
            }
            _assertSame(
                _frameSnapshot(cr.pvpFrame(h)), _frameSnapshot(cr.pvpFrame(h2)), words.length, "singles replay"
            );
            assertEq(cr.winnerOf(h2), cr.winnerOf(h), "winner");
            if (cr.winnerOf(h) == 0) {
                _forfeitChecked(address(cr), h);
                vm.prank(p0);
                cr.forfeitPvp(h2, p1);
            }
            assertEq(cr.winnerOf(h), cr.winnerOf(h2), "winner after the end");
        }
        // Once a later battle reuses the region, the old handle's result is gone from storage (the end
        // record is the durable copy): winnerOf reverts.
        uint256 last = (LIVE_REGION << 16) | cr.offerNonces(p0);
        bytes memory again = _crPvpStartCd(LIVE_REGION, address(0));
        vm.prank(p1);
        _callOrBubble(address(cr), again);
        vm.expectRevert(CleanroomShellBase.StaleHandle.selector);
        cr.winnerOf(last);
        assertEq(cr.winnerOf(last + 1), 0, "new battle in progress");
    }

    function _doublesStartCd() internal view returns (bytes memory) {
        return _doublesStartCd(LIVE_REGION, address(0));
    }

    function test_doublesGamesReplayFromTurnRecords() public {
        for (uint256 g; g < GAMES; g++) {
            uint256 seed = _corpusGame(0xD0B1E5, g);
            vm.warp(vm.getBlockTimestamp() + 1);
            (uint256[] memory e,) = _generateDoubles(seed, 1000);

            bytes memory startCd = _doublesStartCd();
            vm.recordLogs();
            vm.prank(p1);
            _callOrBubble(address(dce), startCd);
            uint256 h = (LIVE_REGION << 16) | dce.offerNonces(p0);
            for (uint256 i; i * 2 < e.length && dce.winnerOf(h) == 0; i++) {
                (uint256 c, uint256 rv, bytes32 r, bytes32 vs) = _buildSlotTurnSubmissionForDomain(
                    _domainSeparatorFor("CleanroomDoublesEngine", address(dce)),
                    _signKey(address(dce), h),
                    uint64(i),
                    e[2 * i],
                    e[2 * i + 1],
                    P0_PK,
                    P1_PK
                );
                vm.prank(i % 2 == 0 ? p0 : p1);
                if (g % 2 == 0) {
                    dce.submitSlotTurnAndExecute(h, c, rv, r, vs);
                } else {
                    _callOrBubble(address(dce), _compactSlotTurnCd(LIVE_REGION, c, rv, r, vs));
                }
            }
            Vm.Log[] memory logs = vm.getRecordedLogs();
            (uint256[] memory hs, uint256[] memory ids, uint256[] memory words) = _records(logs, address(dce));
            assertGt(words.length, 0, "records");
            _checkEnd(logs, address(dce), h, dce.winnerOf(h));

            // ---- replay the decoded records through the stateless doubles shell ----
            uint256[] memory pairs = new uint256[](words.length * 2);
            for (uint256 i; i < words.length; i++) {
                assertEq(hs[i], h, "record handle");
                assertEq(ids[i], i, "record turn id");
                pairs[2 * i] = words[i] & type(uint128).max;
                pairs[2 * i + 1] = words[i] >> 128;
            }
            Start memory st = _startRecord(logs, address(dce), h);
            assertEq(st.version, V_CSV);
            _editTeams(); // the replay must not read the catalog
            (uint256 winnerPlusOne, uint256 n, uint256[69] memory fr) =
                dh.previewRawDesc(st.p0, st.p1, st.version, st.desc, pairs);
            assertEq(n, words.length, "turns replayed");
            assertEq(winnerPlusOne, dce.winnerOf(h), "winner");

            uint256 region = uint256(keccak256("chomp.cleanroom.region")) + LIVE_REGION * 128;
            (uint256 core, uint256 p1Vol) =
                FrameLib.unpackState(uint256(vm.load(address(dce), bytes32(region + FrameLib.R_STATE))));
            assertEq(core, fr[FrameLib.W_CORE] & ~(uint256(0xFFFF) << FrameLib.ELAPSED_SHIFT), "CORE");
            assertEq(
                p1Vol & (uint256(0xFFFF) << FrameLib.ACTIVES_SHIFT),
                fr[FrameLib.W_P1] & (uint256(0xFFFF) << FrameLib.ACTIVES_SHIFT),
                "actives"
            );
            if (dce.winnerOf(h) == 0) {
                _forfeitChecked(address(dce), h);
            }
        }
    }
}
