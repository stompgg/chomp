// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {CleanroomDoublesEngine} from "../../src/cleanroom/CleanroomDoublesEngine.sol";
import {FrameLib} from "../../src/cleanroom/FrameLib.sol";
import {CleanroomDoublesBase} from "./CleanroomDoublesBase.sol";
import {DoublesHarness} from "./DoublesHarness.sol";
import {Vm} from "forge-std/Vm.sol";

/// @notice The turn record (CleanroomShellBase._emitTurn: a topic-free log, handle 5 | turn id 2 | turn
///         word 32) is enough to replay a battle. Corpus games are played as production PvP battles
///         (signed start, one signed submit-and-execute per turn) while the logs are recorded; the
///         records alone are then decoded and replayed (odd games submit through the compact entries), and the replay must reach the same state and
///         winner. Singles replays through the PvP shell in a second region (the harness's unsigned
///         turn); doubles through the stateless doubles shell, compared with the PvP region's state.
contract CleanroomPvpEventReplayTest is CleanroomDoublesBase {
    uint256 constant LIVE_REGION = 11;
    uint256 constant REPLAY_REGION = 12;
    uint256 constant GAMES = 4;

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
            if (logs[i].emitter == engine && logs[i].topics.length == 0) {
                n++;
            }
        }
        handles = new uint256[](n);
        turnIds = new uint256[](n);
        words = new uint256[](n);
        n = 0;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter != engine || logs[i].topics.length != 0) {
                continue;
            }
            bytes memory d = logs[i].data;
            require(d.length == 39, "record length");
            uint256 head;
            uint256 w;
            assembly {
                head := mload(add(d, 0x20))
                w := mload(add(d, 0x27))
            }
            handles[n] = head >> 216;
            turnIds[n] = (head >> 200) & 0xFFFF;
            words[n] = w;
            n++;
        }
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
            uint256 seed = _rand(0xC0FFEE, g);
            _randomTeam(seed, 0, p0);
            _randomTeam(seed, 1, p1);
            vm.warp(vm.getBlockTimestamp() + 1);
            (uint256[] memory e,) = _generateSingles(seed);

            // ---- live: production PvP, logs recorded ----
            bytes memory startCd = _crPvpStartCd(LIVE_REGION, address(0));
            vm.prank(p1);
            _callOrBubble(address(cr), startCd);
            // The live region's generation counts p0's starts (only this test starts there).
            uint256 h = (LIVE_REGION << 16) | cr.offerNonces(p0);
            vm.recordLogs();
            for (uint256 i; i < e.length && cr.results(h) == 0; i++) {
                (uint256 packed, bytes32 r, bytes32 vs) = _signed(i, bytes32(h), e[i], "CleanroomEngine", address(cr));
                vm.prank(i % 2 == 0 ? p0 : p1);
                if (g % 2 == 0) {
                    cr.submitTurnAndExecute(h, packed, r, vs);
                } else {
                    _callOrBubble(address(cr), _compactTurnCd(LIVE_REGION, packed, r, vs)); // the compact entry
                }
            }
            (uint256[] memory hs, uint256[] memory ids, uint256[] memory words) =
                _records(vm.getRecordedLogs(), address(cr));
            assertGt(words.length, 0, "records");

            // ---- replay: the decoded records only, in a fresh battle between the same teams ----
            vm.prank(p0);
            uint256 h2 = cr.startPvp(REPLAY_REGION, p1, 0);
            for (uint256 i; i < words.length; i++) {
                assertEq(hs[i], h, "record handle");
                assertEq(ids[i], i, "record turn id");
                cr.executePvpTurn(h2, words[i]);
            }
            _assertSame(
                _frameSnapshot(cr.pvpFrame(h)), _frameSnapshot(cr.pvpFrame(h2)), words.length, "singles replay"
            );
            assertEq(cr.results(h2) & 0xFF, cr.results(h) & 0xFF, "winner");
            if (cr.results(h) == 0) {
                vm.prank(p0);
                cr.forfeitPvp(h, p1);
                vm.prank(p0);
                cr.forfeitPvp(h2, p1);
            }
        }
    }

    function _doublesStartCd() internal view returns (bytes memory) {
        CleanroomDoublesEngine.PvpOffer memory o = CleanroomDoublesEngine.PvpOffer({
            p0: p0, p1: p1, p0Team: 0, p1Team: 0, endHook: address(0), nonce: uint64(dce.offerNonces(p0))
        });
        bytes32 structHash = keccak256(
            abi.encode(
                keccak256(
                    "DoublesOffer(address p0,address p1,uint16 p0Team,uint16 p1Team,address endHook,uint64 nonce)"
                ),
                o.p0,
                o.p1,
                o.p0Team,
                o.p1Team,
                o.endHook,
                o.nonce
            )
        );
        (bytes32 r, bytes32 vs) =
            _signTypedCompact(P0_PK, _domainSeparatorFor("CleanroomDoublesEngine", address(dce)), structHash);
        return abi.encodeCall(dce.startDoublesPvpSigned, (LIVE_REGION, o, r, vs));
    }

    function test_doublesGamesReplayFromTurnRecords() public {
        for (uint256 g; g < GAMES; g++) {
            uint256 seed = _rand(0xD0B1E5, g);
            _randomTeam(seed, 0, p0);
            _randomTeam(seed, 1, p1);
            vm.warp(vm.getBlockTimestamp() + 1);
            (uint256[] memory e,) = _generateDoubles(seed, 1000);

            bytes memory startCd = _doublesStartCd();
            vm.prank(p1);
            _callOrBubble(address(dce), startCd);
            uint256 h = (LIVE_REGION << 16) | dce.offerNonces(p0);
            vm.recordLogs();
            for (uint256 i; i * 2 < e.length && dce.results(h) == 0; i++) {
                (uint256 c, uint256 rv, bytes32 r, bytes32 vs) = _buildSlotTurnSubmissionForDomain(
                    _domainSeparatorFor("CleanroomDoublesEngine", address(dce)),
                    bytes32(h),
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
            (uint256[] memory hs, uint256[] memory ids, uint256[] memory words) =
                _records(vm.getRecordedLogs(), address(dce));
            assertGt(words.length, 0, "records");

            // ---- replay the decoded records through the stateless doubles shell ----
            uint256[] memory pairs = new uint256[](words.length * 2);
            for (uint256 i; i < words.length; i++) {
                assertEq(hs[i], h, "record handle");
                assertEq(ids[i], i, "record turn id");
                pairs[2 * i] = words[i] & type(uint128).max;
                pairs[2 * i + 1] = words[i] >> 128;
            }
            (uint256 winnerPlusOne, uint256 n, uint256[69] memory fr) = dh.previewRaw(p0, cpu, 0, pairs);
            assertEq(n, words.length, "turns replayed");
            assertEq(winnerPlusOne, dce.results(h) & 0xFF, "winner");

            uint256 region = uint256(keccak256("chomp.cleanroom.region")) + LIVE_REGION * 128;
            (uint256 core, uint256 p1Vol) =
                FrameLib.unpackState(uint256(vm.load(address(dce), bytes32(region + FrameLib.R_STATE))));
            assertEq(core, fr[FrameLib.W_CORE] & ~(uint256(0xFFFF) << FrameLib.ELAPSED_SHIFT), "CORE");
            assertEq(
                p1Vol & (uint256(0xFFFF) << FrameLib.ACTIVES_SHIFT),
                fr[FrameLib.W_P1] & (uint256(0xFFFF) << FrameLib.ACTIVES_SHIFT),
                "actives"
            );
            if (dce.results(h) == 0) {
                vm.prank(p0);
                dce.forfeitPvp(h, p1);
            }
        }
    }
}
