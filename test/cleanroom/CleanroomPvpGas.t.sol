// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import "../../src/Constants.sol";
import "../../src/Structs.sol";
import {Vm} from "forge-std/Vm.sol";
import {console} from "forge-std/console.sol";

import {IEngineHook} from "../../src/IEngineHook.sol";
import {IRuleset} from "../../src/IRuleset.sol";
import {CleanroomEngine} from "../../src/cleanroom/CleanroomEngine.sol";
import {SignedCommitLib} from "../../src/commit-manager/SignedCommitLib.sol";
import {BattleOfferLib} from "../../src/matchmaker/BattleOfferLib.sol";
import {IRandomnessOracle} from "../../src/rng/IRandomnessOracle.sol";
import {GasMeasure} from "../abstract/GasMeasure.sol";
import {MockOnBattleEndHook} from "../mocks/MockOnBattleEndHook.sol";
import {CleanroomReplayBase} from "./CleanroomReplayBase.sol";
import {ReplayData} from "./ReplayData.sol";

/// @notice Production PvP end to end on both engines, real content: the 27-entry mainnet replay played
///         as a signed PvP battle. Legacy: SignedMatchmaker.startGame with the built-in dual-signed
///         manager and a registry-shaped OnBattleEnd hook, then submitTurnMovesAndExecute per turn
///         (committer alternates by turn parity, the revealer signs). Clean room: startPvpSigned, then
///         submitTurnAndExecute per turn, same hook. Also the stage-3 / drain-3 async flow on both.
///         Each transaction is measured as its own tx (vm.cool) plus a storage/account tally.
///         Default profile: `forge test --match-path test/cleanroom/CleanroomPvpGas.t.sol -vv`.
contract CleanroomPvpGasTest is CleanroomReplayBase, GasMeasure {
    MockOnBattleEndHook hook;
    uint256 lastMega;

    function setUp() public {
        _setUpLegacy();
        _setUpCleanroom();
        hook = new MockOnBattleEndHook();
        vm.warp(vm.getBlockTimestamp() + 1);
    }

    // ---- signing ----

    function _digest(string memory name, address verifyingContract, bytes32 structHash)
        internal
        view
        returns (bytes32)
    {
        bytes32 domain = keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256(bytes(name)),
                keccak256("1"),
                block.chainid,
                verifyingContract
            )
        );
        return keccak256(abi.encodePacked("\x19\x01", domain, structHash));
    }

    function _compact(uint256 pk, bytes32 digest) internal pure returns (bytes32 r, bytes32 vs) {
        (uint8 v, bytes32 rr, bytes32 s) = vm.sign(pk, digest);
        r = rr;
        vs = s | bytes32(uint256(v - 27) << 255);
    }

    /// @dev The committer-first packing and the revealer's signature for one (p0 | p1) wire entry.
    function _signTurn(string memory name, address target, bytes32 key, uint256 turnId, uint256 entry)
        internal
        view
        returns (uint256 packedMoves, bytes32 r, bytes32 vs)
    {
        bool even = turnId % 2 == 0;
        packedMoves = even ? entry : (entry >> 128) | (entry << 128);
        bytes32 committerMoveHash =
            keccak256(abi.encodePacked(uint8(packedMoves), uint104(packedMoves >> 24), uint16(packedMoves >> 8)));
        bytes32 structHash = SignedCommitLib.hashDualSignedReveal(
            SignedCommitLib.DualSignedReveal({
                battleKey: key,
                turnId: uint64(turnId),
                committerMoveHash: committerMoveHash,
                revealerMoveIndex: uint8(packedMoves >> 128),
                revealerSalt: uint104(packedMoves >> 152),
                revealerExtraData: uint16(packedMoves >> 136)
            })
        );
        (r, vs) = _compact(even ? P1_PK : P0_PK, _digest(name, target, structHash));
    }

    function _tx(address from, address to, bytes memory cd) internal returns (uint256 g) {
        vm.cool(to);
        vm.recordLogs();
        vm.prank(from);
        uint256 g0 = gasleft();
        (bool ok, bytes memory ret) = to.call(cd);
        g = g0 - gasleft();
        if (!ok) {
            assembly {
                revert(add(ret, 0x20), mload(ret))
            }
        }
        lastMega = g + _megaEthExtra(cd, vm.getRecordedLogs());
        legacy.resetCallContext();
    }

    // ---- starts ----

    function _legacyStartCd(bytes32 pairHash) internal view returns (bytes memory) {
        IEngineHook[] memory hooks = new IEngineHook[](1);
        hooks[0] = hook;
        BattleOffer memory offer = BattleOffer({
            battle: Battle({
                p0: p0,
                p0TeamIndex: 0,
                p1: p1,
                p1TeamIndex: 0,
                p2: address(0),
                p2TeamIndex: 0,
                p3: address(0),
                p3TeamIndex: 0,
                teamRegistry: legacyRegistry,
                rngOracle: IRandomnessOracle(address(0)),
                ruleset: IRuleset(INLINE_STAMINA_REGEN_RULESET),
                moveManager: BUILTIN_DUAL_SIGNED_MANAGER,
                matchmaker: legacyMaker,
                engineHooks: hooks
            }),
            pairHashNonce: legacy.pairHashNonces(pairHash),
            battleMode: BATTLE_MODE_SINGLES
        });
        bytes32 digest = legacyMaker.hashTypedData(BattleOfferLib.hashBattleOfferForSigning(offer, 0));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(P0_PK, digest);
        bytes[4] memory seatSigs;
        seatSigs[0] = abi.encodePacked(r, s, v);
        return abi.encodeCall(legacyMaker.startGame, (offer, 0, seatSigs));
    }

    function _approveLegacyMaker() internal {
        address[] memory makers = new address[](1);
        makers[0] = address(legacyMaker);
        vm.prank(p0);
        legacy.updateMatchmakers(makers, new address[](0));
        vm.prank(p1);
        legacy.updateMatchmakers(makers, new address[](0));
    }

    function _crStartCd() internal view returns (bytes memory) {
        CleanroomEngine.PvpOffer memory o = CleanroomEngine.PvpOffer({
            p0: p0, p1: p1, p0Team: 0, p1Team: 0, endHook: address(hook), nonce: uint64(cr.offerNonces(p0))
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
        (bytes32 r, bytes32 vs) = _compact(P0_PK, _digest("CleanroomEngine", address(cr), structHash));
        return abi.encodeCall(cr.startPvpSigned, (5, o, r, vs));
    }

    // ---- games ----

    struct Totals {
        uint256 start;
        uint256 startMega;
        uint256 turns;
        uint256 turnsMega;
        uint256 n;
    }

    function _legacyGame(bool measure) internal returns (Totals memory t) {
        (bytes32 key, bytes32 pairHash) = legacy.computeBattleKey(p0, p1);
        bytes memory cd = _legacyStartCd(pairHash);
        vm.cool(address(legacyRegistry));
        vm.cool(address(legacyMaker));
        t.start = _tx(p1, address(legacyMaker), cd);
        t.startMega = lastMega;
        vm.warp(vm.getBlockTimestamp() + 1);
        uint256[] memory e = ReplayData.entries();
        for (uint256 i; i < e.length && legacy.getWinner(key) == address(0); i++) {
            (uint256 packed, bytes32 r, bytes32 vs) = _signTurn("ChompEngine", address(legacy), key, i, e[i]);
            address committer = i % 2 == 0 ? p0 : p1;
            uint256 g =
                _tx(committer, address(legacy), abi.encodeCall(legacy.submitTurnMovesAndExecute, (key, packed, r, vs)));
            if (measure) {
                t.turns += g;
                t.turnsMega += lastMega;
                t.n++;
            }
        }
        require(legacy.getWinner(key) == p1, "legacy PvP replay must finish");
    }

    function _crGame(bool measure) internal returns (Totals memory t) {
        vm.cool(address(catalog));
        t.start = _tx(p1, address(cr), _crStartCd());
        t.startMega = lastMega;
        // Region 5's generation is the number of battles p0 has started there (only this test uses it).
        uint256 handle = (5 << 16) | cr.offerNonces(p0);
        vm.warp(vm.getBlockTimestamp() + 1);
        uint256[] memory e = ReplayData.entries();
        uint256 w;
        for (uint256 i; i < e.length && w == 0; i++) {
            (uint256 packed, bytes32 r, bytes32 vs) =
                _signTurn("CleanroomEngine", address(cr), bytes32(handle), i, e[i]);
            address committer = i % 2 == 0 ? p0 : p1;
            uint256 g = _tx(committer, address(cr), abi.encodeCall(cr.submitTurnAndExecute, (handle, packed, r, vs)));
            if (measure) {
                t.turns += g;
                t.turnsMega += lastMega;
                t.n++;
            }
            w = cr.results(handle) & 0xFF;
        }
        require(w == 2, "clean-room PvP replay must finish");
    }

    function test_pvpEndToEnd_replay() public {
        _approveLegacyMaker();
        _legacyGame(false); // warm the recycled storage key
        Totals memory l = _legacyGame(true);
        _crGame(false); // warm the region
        Totals memory c = _crGame(true);
        console.log("=== PvP end to end: 27-entry replay as a signed PvP game (registry-shaped end hook) ===");
        console.log("  start tx          legacy std / mega:", l.start, l.startMega);
        console.log("  start tx      clean-room std / mega:", c.start, c.startMega);
        console.log("  27 turn txs       legacy std / mega:", l.turns, l.turnsMega);
        console.log("  27 turn txs   clean-room std / mega:", c.turns, c.turnsMega);
        console.log("  per turn          legacy std / mega:", l.turns / l.n, l.turnsMega / l.n);
        console.log("  per turn      clean-room std / mega:", c.turns / c.n, c.turnsMega / c.n);
        console.log("  whole game        legacy std / mega:", l.start + l.turns, l.startMega + l.turnsMega);
        console.log("  whole game    clean-room std / mega:", c.start + c.turns, c.startMega + c.turnsMega);
        console.log(
            "  reduction (bps)           std / mega:",
            10000 - (c.start + c.turns) * 10000 / (l.start + l.turns),
            10000 - (c.startMega + c.turnsMega) * 10000 / (l.startMega + l.turnsMega)
        );
    }

    function test_pvpStageThenDrain() public {
        _approveLegacyMaker();
        uint256[] memory e = ReplayData.entries();
        // ---- legacy ----
        (bytes32 key, bytes32 pairHash) = legacy.computeBattleKey(p0, p1);
        _tx(p1, address(legacyMaker), _legacyStartCd(pairHash));
        vm.warp(vm.getBlockTimestamp() + 1);
        uint256 lStage;
        for (uint256 i; i < 3; i++) {
            (uint256 packed, bytes32 r, bytes32 vs) = _signTurn("ChompEngine", address(legacy), key, i, e[i]);
            lStage += _tx(
                i % 2 == 0 ? p0 : p1, address(legacy), abi.encodeCall(legacy.submitTurnMoves, (key, packed, r, vs))
            );
        }
        uint256 lDrain = _tx(address(0xCAFE), address(legacy), abi.encodeCall(legacy.executeBuffered, (key)));
        // ---- clean room ----
        _tx(p1, address(cr), _crStartCd());
        uint256 handle = (5 << 16) | cr.offerNonces(p0);
        uint256 cStage;
        for (uint256 i; i < 3; i++) {
            (uint256 packed, bytes32 r, bytes32 vs) =
                _signTurn("CleanroomEngine", address(cr), bytes32(handle), i, e[i]);
            cStage += _tx(i % 2 == 0 ? p0 : p1, address(cr), abi.encodeCall(cr.submitTurn, (handle, packed, r, vs)));
        }
        uint256 cDrain = _tx(address(0xCAFE), address(cr), abi.encodeCall(cr.executeBuffered, (handle)));
        assertEq(legacy.getTurnIdForBattleState(key), 3, "legacy drained three turns");
        console.log("=== PvP stage 3 turns, then drain (replay entries 0-2) ===");
        console.log("  stage 3 txs   legacy / clean-room:", lStage, cStage);
        console.log("  drain 1 tx    legacy / clean-room:", lDrain, cDrain);
    }
    // ---- per-turn breakdown ----

    struct Parts {
        uint256 total;
        uint256 intrinsic;
        uint256 calldata_;
        uint256 logs;
        uint256 coldReads;
        uint256 warmReads;
        uint256 writes;
        uint256 accounts;
        uint256 n;
    }

    /// @dev One measured tx, split into intrinsic, calldata, log, storage and cold-account gas (EIP-2929 /
    ///      2200 / 2028 prices); the rest of `total` is execution (compute, memory, signature recovery).
    function _part(Parts memory p, address from, address to, bytes memory cd) internal {
        vm.cool(to);
        vm.recordLogs();
        vm.startStateDiffRecording();
        vm.prank(from);
        uint256 g0 = gasleft();
        (bool ok, bytes memory ret) = to.call(cd);
        uint256 g = g0 - gasleft();
        Vm.AccountAccess[] memory acc = vm.stopAndReturnStateDiff();
        if (!ok) {
            assembly {
                revert(add(ret, 0x20), mload(ret))
            }
        }
        legacy.resetCallContext();
        Tally memory t = _tally(acc);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        p.total += g;
        p.intrinsic += 21000;
        for (uint256 i; i < cd.length; i++) {
            p.calldata_ += cd[i] == 0 ? 4 : 16;
        }
        for (uint256 i; i < logs.length; i++) {
            p.logs += 375 + 375 * logs[i].topics.length + 8 * logs[i].data.length;
        }
        p.coldReads += (t.coldSload + t.coldWriteTouch) * 2100;
        p.warmReads += (t.totalSload - t.coldSload) * 100;
        p.writes += t.zToNz * 20000 + (t.nzToNz + t.nzToZ) * 2900 + t.noop * 100;
        p.accounts += t.extraAccounts * 2600;
        p.n++;
    }

    function _printParts(string memory tag, Parts memory p) internal pure {
        uint256 known = p.intrinsic + p.calldata_ + p.logs + p.coldReads + p.warmReads + p.writes + p.accounts;
        console.log(tag);
        console.log("    total                     :", p.total / p.n);
        console.log("    intrinsic + calldata      :", (p.intrinsic + p.calldata_) / p.n);
        console.log("    logs                      :", p.logs / p.n);
        console.log("    cold storage touches      :", p.coldReads / p.n);
        console.log("    warm reads                :", p.warmReads / p.n);
        console.log("    storage writes            :", p.writes / p.n);
        console.log("    cold accounts (kits, hook):", p.accounts / p.n);
        console.log("    execution (rest)          :", p.total > known ? (p.total - known) / p.n : 0);
    }

    /// @notice Where a PvP turn's gas goes, per turn, on both engines (27-entry replay, signed turns).
    function test_pvpTurnBreakdown() public {
        _approveLegacyMaker();
        _legacyGame(false);
        _crGame(false);
        uint256[] memory e = ReplayData.entries();
        Parts memory l;
        {
            (bytes32 key, bytes32 pairHash) = legacy.computeBattleKey(p0, p1);
            _tx(p1, address(legacyMaker), _legacyStartCd(pairHash));
            vm.warp(vm.getBlockTimestamp() + 1);
            for (uint256 i; i < e.length && legacy.getWinner(key) == address(0); i++) {
                (uint256 packed, bytes32 r, bytes32 vs) = _signTurn("ChompEngine", address(legacy), key, i, e[i]);
                _part(
                    l,
                    i % 2 == 0 ? p0 : p1,
                    address(legacy),
                    abi.encodeCall(legacy.submitTurnMovesAndExecute, (key, packed, r, vs))
                );
            }
        }
        Parts memory c;
        {
            _tx(p1, address(cr), _crStartCd());
            uint256 handle = (5 << 16) | cr.offerNonces(p0);
            vm.warp(vm.getBlockTimestamp() + 1);
            for (uint256 i; i < e.length && cr.results(handle) == 0; i++) {
                (uint256 packed, bytes32 r, bytes32 vs) =
                    _signTurn("CleanroomEngine", address(cr), bytes32(handle), i, e[i]);
                _part(
                    c, i % 2 == 0 ? p0 : p1, address(cr), abi.encodeCall(cr.submitTurnAndExecute, (handle, packed, r, vs))
                );
            }
        }
        console.log("=== PvP turn breakdown, average per turn (27-entry replay, submit-and-execute) ===");
        _printParts("  legacy", l);
        _printParts("  clean-room", c);
    }
}
