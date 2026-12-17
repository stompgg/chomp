// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {Mon, MonStats} from "../../src/Structs.sol";
import {CleanroomDoublesEngine} from "../../src/cleanroom/CleanroomDoublesEngine.sol";
import {CleanroomEngine} from "../../src/cleanroom/CleanroomEngine.sol";
import {TeamDescLib} from "../../src/cleanroom/TeamDescLib.sol";
import {BatchHelper} from "../abstract/BatchHelper.sol";
import {GasMeasure} from "../abstract/GasMeasure.sol";
import {CleanroomReplayBase} from "./CleanroomReplayBase.sol";
import {ReplaySnapshot} from "./LegacyReplayBase.sol";

/// @notice Shared plumbing of the clean-room gas suites: the measured transaction, the random corpus
///         team, and the singles corpus generator. Run gas suites on the default (optimized) profile;
///         none of them writes snapshots.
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

    function setUp() public virtual {
        _setUpLegacy();
        _setUpCleanroom();
        vm.warp(vm.getBlockTimestamp() + 1);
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
        lastMega = g + _megaEthExtra(cd, vm.getRecordedLogs());
        legacy.resetCallContext();
    }

    /// @dev Calldata of a p0-signed CleanroomEngine.startPvpSigned for p0 vs p1 (team 0 each) in `region`,
    ///      submitted by p1.
    function _crPvpStartCd(uint256 region, address endHook) internal view returns (bytes memory) {
        CleanroomEngine.PvpOffer memory o = CleanroomEngine.PvpOffer({
            p0: p0, p1: p1, p0Team: 0, p1Team: 0, endHook: endHook, nonce: uint64(cr.offerNonces(p0))
        });
        bytes32 structHash = keccak256(
            abi.encode(
                keccak256("PvpOffer(address p0,address p1,uint16 p0Team,uint16 p1Team,address endHook,uint64 nonce)"),
                o.p0,
                o.p1,
                o.p0Team,
                o.p1Team,
                o.endHook,
                o.nonce
            )
        );
        (bytes32 r, bytes32 vs) =
            _signTypedCompact(P0_PK, _domainSeparatorFor("CleanroomEngine", address(cr)), structHash);
        return abi.encodeCall(cr.startPvpSigned, (region, o, r, vs));
    }

    /// @dev Calldata of CleanroomEngine.submitTurnCompact for a committer-first packed turn (as
    ///      submitTurnAndExecute takes it) in region `index`.
    function _compactTurnCd(uint256 index, uint256 packed, bytes32 r, bytes32 vs) internal pure returns (bytes memory) {
        return abi.encodePacked(
            CleanroomEngine.submitTurnCompact.selector, uint24(index), uint128(packed), uint128(packed >> 128), r, vs
        );
    }

    /// @dev Calldata of CleanroomDoublesEngine.submitSlotTurnCompact in region `index`.
    function _compactSlotTurnCd(uint256 index, uint256 committer, uint256 revealer, bytes32 r, bytes32 vs)
        internal
        pure
        returns (bytes memory)
    {
        return abi.encodePacked(
            CleanroomDoublesEngine.submitSlotTurnCompact.selector, uint24(index), uint128(committer), uint128(revealer), r, vs
        );
    }

    /// @dev Random team of four species (repeats allowed) with their default move sets (the first four
    ///      pool moves, the catalog's selection), on both engines as `player`'s team 0.
    function _randomTeam(uint256 seed, uint256 side, address player) internal {
        Mon[] memory legacyTeam = new Mon[](4);
        uint256 team;
        for (uint256 i; i < 4; i++) {
            uint256 monId = _rand(seed, 100 + side * 10 + i) % 16;
            (MonStats memory stats, uint256[] memory words, uint256[] memory abilities) = gachaReg.getMonData(monId);
            uint256[] memory moves = new uint256[](words.length < 4 ? words.length : 4);
            for (uint256 k; k < moves.length; k++) {
                moves[k] = words[k];
            }
            legacyTeam[i] = Mon({stats: stats, ability: _replayAbility(monId, abilities), moves: moves});
            team |= TeamDescLib.packMon(monId, 0, TeamDescLib.DEFAULT_PICKS) << (i << 5);
        }
        legacyRegistry.setTeam(player, legacyTeam);
        catalog.setTeam(player, 0, V_CSV, team);
    }

    /// @dev Plays one random singles game on legacy (one entry per call, legal random moves until game
    ///      over or SINGLES_MAX_TURNS, then a forfeit) and returns its wire entries.
    function _generateSingles(uint256 seed) internal returns (uint256[] memory entries, bool finished) {
        bytes32 key = _corpusStart();
        uint256[] memory buf = new uint256[](SINGLES_MAX_TURNS);
        uint256 n;
        ReplaySnapshot memory st = _legacyPickState(key);
        for (uint256 t; t < SINGLES_MAX_TURNS && st.winner == 2; t++) {
            uint256 r = _rand(seed, 1000 + t);
            bool turn0 = st.turnId == 0;
            uint256 m0 = _pick(r, st, 0, turn0 || st.flag == 0, CORPUS_SWITCH_PCT, CORPUS_REST_PCT);
            uint256 m1 = _pick(r >> 128, st, 1, turn0 || st.flag == 1, CORPUS_SWITCH_PCT, CORPUS_REST_PCT);
            uint256 entry = saltSeed == 0 ? _entry(m0, m1, r) : _seededSaltEntry(m0, m1, t);
            _corpusStep(key, entry);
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
}
