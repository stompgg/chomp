// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {CleanroomDoublesEngine} from "../../src/cleanroom/CleanroomDoublesEngine.sol";
import {CleanroomEngine} from "../../src/cleanroom/CleanroomEngine.sol";
import {FrameLib} from "../../src/cleanroom/FrameLib.sol";
import {BatchHelper} from "../abstract/BatchHelper.sol";
import {DoublesDifferentialBase} from "./DoublesDifferentialBase.sol";
import {DoublesPvpHarness} from "./DoublesPvpHarness.sol";
import {ReplaySnapshot} from "./LegacyReplayBase.sol";

/// @notice Plumbing for the PvP region-path tests (CleanroomPvpRegionDifferential,
///         CleanroomPvpStageDrain): both PvP shells driven through their production entry points with
///         real signatures (signed start over catalog teams, submit-and-execute, the compact entry,
///         staging), the unsigned harness entries, the state of a region as a snapshot, bit-exact frame
///         comparison, and a "prior game" that leaves a region holding a finished battle's stale words.
abstract contract PvpRegionBase is DoublesDifferentialBase, BatchHelper {
    /// @dev How a turn is submitted: the harness's unsigned entry (executePvpTurn / executeSlotTurn), the
    ///      signed submit-and-execute, or the compact calldata entry.
    uint256 constant HOW_HARNESS = 0;
    uint256 constant HOW_FULL = 1;
    uint256 constant HOW_COMPACT = 2;

    // Singles move mix for the tests that pick from clean-room state alone.
    uint256 constant S_SWITCH_PCT = 12;
    uint256 constant S_REST_PCT = 22;

    DoublesPvpHarness dpe;

    function setUp() public virtual override {
        super.setUp();
        dpe = new DoublesPvpHarness(catalog);
    }

    // ---------------------------------------------------------------------------------------------
    // Signed starts and turns
    // ---------------------------------------------------------------------------------------------

    /// @dev Puts the match's two teams in the catalog as p0's and p1's team 0 (roster V_CSV).
    function _setCatalogTeams(uint256 aDesc, uint256 bDesc) internal {
        catalog.setTeam(p0, 0, V_CSV, aDesc);
        catalog.setTeam(p1, 0, V_CSV, bDesc);
    }

    /// @dev A p0-signed singles start submitted by p1 into `region`; returns the handle.
    function _singlesStart(uint256 region) internal returns (uint256 handle) {
        CleanroomEngine.PvpOffer memory o = CleanroomEngine.PvpOffer({
            p0: p0, p1: p1, p0Team: 0, p1Team: 0, endHook: address(0), nonce: uint64(cr.offerNonces(p0)), deadline: type(uint64).max
        });
        bytes32 structHash = keccak256(
            abi.encode(
                keccak256("PvpOffer(address p0,address p1,uint16 p0Team,uint16 p1Team,address endHook,uint64 nonce,uint64 deadline)"),
                o.p0,
                o.p1,
                o.p0Team,
                o.p1Team,
                o.endHook,
                o.nonce,
                o.deadline
            )
        );
        (bytes32 r, bytes32 vs) = _signTypedCompact(P0_PK, _domainSeparatorFor("CleanroomEngine", address(cr)), structHash);
        vm.prank(p1);
        handle = cr.startPvpSigned(region, o, r, vs);
    }

    /// @dev A p0-signed doubles start submitted by p1 into `region`; returns the handle.
    function _doublesStart(uint256 region) internal returns (uint256 handle) {
        CleanroomDoublesEngine.PvpOffer memory o = CleanroomDoublesEngine.PvpOffer({
            p0: p0, p1: p1, p0Team: 0, p1Team: 0, endHook: address(0), nonce: uint64(dpe.offerNonces(p0)), deadline: type(uint64).max
        });
        bytes32 structHash = keccak256(
            abi.encode(
                keccak256(
                    "DoublesOffer(address p0,address p1,uint16 p0Team,uint16 p1Team,address endHook,uint64 nonce,uint64 deadline)"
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
            _signTypedCompact(P0_PK, _domainSeparatorFor("CleanroomDoublesEngine", address(dpe)), structHash);
        vm.prank(p1);
        handle = dpe.startDoublesPvpSigned(region, o, r, vs);
    }

    /// @dev The battle key a turn signature binds: the handle with the start timestamp (from the region's
    ///      HDR word) at bit 40 (CleanroomShellBase._battleKey).
    function _signKey(address engine, uint256 handle) internal view returns (bytes32) {
        uint256 slot = uint256(keccak256("chomp.cleanroom.region")) + (handle >> 16) * 128 + FrameLib.R_HDR;
        uint256 hdr = uint256(vm.load(engine, bytes32(slot)));
        return bytes32(handle | (((hdr >> FrameLib.START_SHIFT) & 0xFFFFFFFFFF) << 40));
    }

    function _committer(uint256 turnId) internal view returns (address) {
        return turnId % 2 == 0 ? p0 : p1;
    }

    function _call(address to, address from, bytes memory cd) internal returns (uint256 ret) {
        vm.prank(from);
        (bool ok, bytes memory out) = to.call(cd);
        if (!ok) {
            assembly ("memory-safe") {
                revert(add(out, 0x20), mload(out))
            }
        }
        ret = out.length >= 32 ? abi.decode(out, (uint256)) : 0;
    }

    /// @dev Singles turn `turnId` (the battle's turn count, staged turns included) of wire entry `entry`.
    ///      Returns winner + 1 (the turn's own result; a drained earlier game-over is not seen here).
    function _singlesTurn(uint256 region, uint256 handle, uint256 turnId, uint256 entry, uint256 how)
        internal
        returns (uint256)
    {
        if (how == HOW_HARNESS) {
            return _call(address(cr), p0, abi.encodeCall(cr.executePvpTurn, (handle, entry)));
        }
        (uint256 packed, bytes32 r, bytes32 vs) = _buildTurnSubmissionForDomain(
            _domainSeparatorFor("CleanroomEngine", address(cr)), _signKey(address(cr), handle), uint64(turnId), entry, P0_PK, P1_PK
        );
        if (how == HOW_FULL) {
            return _call(
                address(cr), _committer(turnId), abi.encodeCall(cr.submitTurnAndExecute, (handle, packed, r, vs))
            );
        }
        return _call(
            address(cr),
            _committer(turnId),
            abi.encodePacked(
                CleanroomEngine.turnStUVA1.selector, uint24(region), uint128(packed), uint128(packed >> 128), r, vs
            )
        );
    }

    /// @dev Stages singles turn `turnId` (submitTurn: signed, not run).
    function _singlesStage(uint256 handle, uint256 turnId, uint256 entry) internal {
        (uint256 packed, bytes32 r, bytes32 vs) = _buildTurnSubmissionForDomain(
            _domainSeparatorFor("CleanroomEngine", address(cr)), _signKey(address(cr), handle), uint64(turnId), entry, P0_PK, P1_PK
        );
        _call(address(cr), _committer(turnId), abi.encodeCall(cr.submitTurn, (handle, packed, r, vs)));
    }

    /// @dev Doubles turn `turnId` of side words `s0` and `s1` (128 bits each).
    function _doublesTurn(uint256 region, uint256 handle, uint256 turnId, uint256 s0, uint256 s1, uint256 how)
        internal
        returns (uint256)
    {
        if (how == HOW_HARNESS) {
            return _call(address(dpe), p0, abi.encodeCall(dpe.executeSlotTurn, (handle, s0, s1)));
        }
        (uint256 c, uint256 rv, bytes32 r, bytes32 vs) = _buildSlotTurnSubmissionForDomain(
            _domainSeparatorFor("CleanroomDoublesEngine", address(dpe)),
            _signKey(address(dpe), handle),
            uint64(turnId),
            s0,
            s1,
            P0_PK,
            P1_PK
        );
        if (how == HOW_FULL) {
            return _call(
                address(dpe),
                _committer(turnId),
                abi.encodeCall(dpe.submitSlotTurnAndExecute, (handle, c, rv, r, vs))
            );
        }
        return _call(
            address(dpe),
            _committer(turnId),
            abi.encodePacked(
                CleanroomDoublesEngine.slotTviqK1.selector, uint24(region), uint128(c), uint128(rv), r, vs
            )
        );
    }

    /// @dev Stages doubles turn `turnId` (submitSlotTurn).
    function _doublesStage(uint256 handle, uint256 turnId, uint256 s0, uint256 s1) internal {
        (uint256 c, uint256 rv, bytes32 r, bytes32 vs) = _buildSlotTurnSubmissionForDomain(
            _domainSeparatorFor("CleanroomDoublesEngine", address(dpe)),
            _signKey(address(dpe), handle),
            uint64(turnId),
            s0,
            s1,
            P0_PK,
            P1_PK
        );
        _call(address(dpe), _committer(turnId), abi.encodeCall(dpe.submitSlotTurn, (handle, c, rv, r, vs)));
    }

    // ---------------------------------------------------------------------------------------------
    // Region state
    // ---------------------------------------------------------------------------------------------

    function _singlesSnap(uint256 handle) internal view returns (ReplaySnapshot memory) {
        return _frameSnapshot(cr.pvpFrame(handle));
    }

    function _doublesSnap(uint256 handle) internal view returns (ReplaySnapshot memory) {
        return _frameSnapshot(dpe.pvpFrame(handle));
    }

    /// @dev One singles turn's wire entry from the clean-room state alone (no legacy engine).
    function _singlesEntry(uint256 seed, uint256 t, ReplaySnapshot memory st, uint256 match_)
        internal
        pure
        returns (uint256)
    {
        uint256 r = _rand(seed, 1000 + t);
        bool turn0 = st.turnId == 0;
        uint256 m0 = _pick(r, st, 0, turn0 || st.flag == 0, S_SWITCH_PCT, S_REST_PCT, match_);
        uint256 m1 = _pick(r >> 128, st, 1, turn0 || st.flag == 1, S_SWITCH_PCT, S_REST_PCT, match_);
        return _entry(m0, m1, r);
    }

    /// @dev Plays a random clean-room-only singles game of at most `turns` turns in `region` (a start
    ///      from the descriptor of two random teams), then ends it: whatever it left in the region is what
    ///      the next battle there starts over.
    function _priorSingles(uint256 seed, uint256 region, uint256 turns) internal {
        Side memory a = _side(seed, 0);
        Side memory b = _side(seed, 1);
        uint256 match_ = a.desc | (b.desc << 128);
        vm.prank(p0);
        uint256 h = cr.startPvpDesc(region, p1, V_CSV, match_);
        for (uint256 t; t < turns; t++) {
            ReplaySnapshot memory st = _singlesSnap(h);
            if (st.winner != 2) {
                break;
            }
            _call(address(cr), p0, abi.encodeCall(cr.executePvpTurn, (h, _singlesEntry(seed, t, st, match_))));
        }
        if (cr.winnerOf(h) == 0) {
            vm.prank(p0);
            cr.forfeitPvp(h, p1);
        }
    }

    /// @dev The doubles twin of _priorSingles.
    function _priorDoubles(uint256 seed, uint256 region, uint256 turns) internal {
        Side memory a = _side(seed, 0);
        Side memory b = _side(seed, 1);
        vm.prank(p0);
        uint256 h = dpe.startDoublesDesc(region, p1, V_CSV, a.desc | (b.desc << 128));
        for (uint256 t; t < turns; t++) {
            uint256[69] memory fr = dpe.pvpFrame(h);
            ReplaySnapshot memory st = _frameSnapshot(fr);
            if (st.winner != 2) {
                break;
            }
            uint256[] memory pair = _pairFor(_rand(seed, 5000 + t), st, _crSlots(fr));
            _call(address(dpe), p0, abi.encodeCall(dpe.executeSlotTurn, (h, pair[0], pair[1])));
        }
        if (dpe.winnerOf(h) == 0) {
            vm.prank(p0);
            dpe.forfeitPvp(h, p1);
        }
    }

    // ---------------------------------------------------------------------------------------------
    // Frame comparison
    // ---------------------------------------------------------------------------------------------

    /// @dev The live (nonzero id) instances of bucket `k`, in order, from its live words. A removed instance
    ///      leaves a tombstone (id cleared) and a bucket that shrinks to zero words keeps its old words in a
    ///      frame that never reloads them while a region does not, so the dead slots are what two correct
    ///      frames may differ in; the live ones, and their order, may not.
    function _liveInstances(uint256[69] memory fr, uint256 k) internal pure returns (uint256[] memory out) {
        uint256 words = FrameLib.bucketWordsOf(fr[FrameLib.W_P1], k);
        uint256[] memory all = new uint256[](words * 4);
        uint256 n;
        for (uint256 j; j < words * 4; j++) {
            uint256 inst = (fr[FrameLib.W_EFFECT + 3 * k + (j >> 2)] >> ((j & 3) << 6)) & FrameLib.REC_MASK;
            if (inst & 0xFFFF != 0) {
                all[n++] = inst;
            }
        }
        out = new uint256[](n);
        for (uint256 j; j < n; j++) {
            out[j] = all[j];
        }
    }

    /// @dev Equality of the battle state two frames hold: CORE (the elapsed field is not stored), P1's
    ///      battle bits (actives, end-hook rule bit, implied-debuff bits; not the address, the staged count
    ///      or the bucket word counts), every STATIC word, each bucket's live effect instances in order
    ///      (_liveInstances), and the live boost sources (the unused half of an odd count's last word is
    ///      stale). The word counts are left out because a bucket's compaction depends on the kernel's
    ///      memory-only "tombstone since the last compaction" flag, which a fully loaded frame carries from
    ///      turn to turn and a PvP call starts without; the live instances are the same either way.
    function _assertFramesEqual(uint256[69] memory a, uint256[69] memory b, string memory tag) internal pure {
        uint256 notElapsed = ~(uint256(0xFFFF) << FrameLib.ELAPSED_SHIFT);
        assertEq(a[FrameLib.W_CORE] & notElapsed, b[FrameLib.W_CORE] & notElapsed, string.concat(tag, " core"));
        uint256 battleBits = ((uint256(1) << 48) - 1) << 160; // actives, end-hook rule bit, implied-debuff bits
        assertEq(a[FrameLib.W_P1] & battleBits, b[FrameLib.W_P1] & battleBits, string.concat(tag, " p1"));
        for (uint256 i; i < 8; i++) {
            assertEq(a[FrameLib.W_STATIC_S + i], b[FrameLib.W_STATIC_S + i], string.concat(tag, " static S"));
            assertEq(a[FrameLib.W_STATIC_M + i], b[FrameLib.W_STATIC_M + i], string.concat(tag, " static M"));
        }
        for (uint256 k; k < FrameLib.BUCKETS; k++) {
            uint256[] memory x = _liveInstances(a, k);
            uint256[] memory y = _liveInstances(b, k);
            string memory bk = string.concat(tag, " effect bucket ", vm.toString(k));
            assertEq(x.length, y.length, string.concat(bk, " live instances"));
            for (uint256 j; j < x.length && j < y.length; j++) {
                assertEq(x[j], y[j], string.concat(bk, " instance ", vm.toString(j)));
            }
        }
        // Two sources per word, 128 bits each; the unused half of an odd count's last word is stale.
        uint256 boosts = FrameLib.boostCountOf(a[FrameLib.W_CORE]);
        for (uint256 j; j < boosts; j++) {
            assertEq(
                (a[FrameLib.W_BOOST + (j >> 1)] >> ((j & 1) << 7)) & type(uint128).max,
                (b[FrameLib.W_BOOST + (j >> 1)] >> ((j & 1) << 7)) & type(uint128).max,
                string.concat(tag, " boost source ", vm.toString(j))
            );
        }
    }
}
