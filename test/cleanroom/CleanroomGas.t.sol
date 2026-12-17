// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import "../../src/Constants.sol";
import {IEngineHook} from "../../src/IEngineHook.sol";
import {CleanroomEngine} from "../../src/cleanroom/CleanroomEngine.sol";
import {CleanroomGasBase} from "./CleanroomGasBase.sol";
import {ReplayData} from "./ReplayData.sol";
import {Vm, VmSafe} from "forge-std/Vm.sol";
import {console} from "forge-std/console.sol";

/// @notice Milestone-1 gas criteria 2-6 (ARCHITECTURE.md section 9), measured beside the legacy
///         Engine on the same 27-entry mainnet replay. Run on the default (optimized) profile:
///         `forge test --match-path test/cleanroom/CleanroomGas.t.sol -vv`. Writes no snapshots.
contract CleanroomGasTest is CleanroomGasBase {
    uint256 constant PVP_REGION = 3;

    function _cooled() internal view override returns (address[] memory s) {
        s = new address[](1);
        s[0] = address(catalog);
    }

    // ---------------------------------------------------------------------------------------------
    // helpers
    // ---------------------------------------------------------------------------------------------

    /// @dev Legacy steady state: one full battle on the key first, so later ones recycle storage.
    function _warmLegacy() internal returns (bytes32 key) {
        key = _legacyStart();
        vm.prank(address(legacyMgr));
        legacy.executeBatchedTurns(key, ReplayData.entries());
        legacy.resetCallContext();
    }

    function _raw1(uint256 w) internal pure returns (bytes memory) {
        uint256[] memory one = new uint256[](1);
        one[0] = w;
        return _rawEntries(one);
    }

    function _forfeitEntry() internal pure returns (bytes memory) {
        return abi.encodePacked(uint8(0xFF), new bytes(18));
    }

    function _noopEntries(uint256 n) internal pure returns (bytes memory out) {
        for (uint256 i; i < n; i++) {
            out = abi.encodePacked(out, uint8(126), uint16(0), uint104(1000 + i), uint8(126), uint16(0));
        }
    }

    // ---------------------------------------------------------------------------------------------
    // Criterion 2 / 3: the stateless CPU game
    // ---------------------------------------------------------------------------------------------

    function test_gas_statelessCpuGame() public {
        // ---- legacy: separate start tx + one batched tx, reused storage key ----
        _warmLegacy();
        bytes memory startCd = _legacyStartCd(address(legacyMgr), new IEngineHook[](0), BATTLE_MODE_SINGLES);
        (bytes32 key,) = legacy.computeBattleKey(p0, p1);
        vm.cool(address(legacyRegistry));
        vm.cool(address(legacyMaker));
        uint256 legacyStart = _tx(p1, address(legacyMaker), startCd);
        uint256 legacyStartMega = lastMega;
        uint256 legacyBatch = _tx(
            address(legacyMgr), address(legacy), abi.encodeCall(legacy.executeBatchedTurns, (key, ReplayData.entries()))
        );
        uint256 legacyBatchMega = lastMega;
        require(legacy.getWinner(key) == p1, "legacy replay must finish");

        // ---- clean-room: one stateless transaction ----
        bytes memory raw = _rawEntries(ReplayData.entries());
        uint256 g27 = _tx(p0, address(cr), abi.encodeCall(cr.playCpuGameRaw, (cpu, 0, raw)));
        uint256 g27Mega = lastMega;

        // 1-entry game: the send-in, then a forfeit marker.
        bytes memory one = abi.encodePacked(_raw1(ReplayData.entries()[0]), _forfeitEntry());
        uint256 g1 = _tx(p0, address(cr), abi.encodeCall(cr.playCpuGameRaw, (cpu, 0, one)));
        // Send-in + 26 no-op turns + forfeit, against send-in + forfeit.
        bytes memory noops = abi.encodePacked(_raw1(ReplayData.entries()[0]), _noopEntries(26), _forfeitEntry());
        uint256 gNoop = _tx(p0, address(cr), abi.encodeCall(cr.playCpuGameRaw, (cpu, 0, noops)));

        // Production entry encoding (16-byte seed + 8-byte entries) on the same move script. The seed
        // rng changes every roll, so the game diverges from the replay: indicative only.
        bytes memory seeded = _seededEntries(ReplayData.entries());
        uint256 gSeeded = _tx(
            p0,
            address(cr),
            abi.encodeCall(cr.playCpuGame, (cpu, 0, bytes16(0x0123456789abcdef0123456789abcdef), seeded))
        );
        uint256 gSeededMega = lastMega;

        uint256 legacyTotal = legacyStart + legacyBatch;
        uint256 legacyTotalMega = legacyStartMega + legacyBatchMega;
        console.log("=== Criterion 2: stateless CPU game (27 entries, start + play + settle) ===");
        console.log("  legacy start tx (reused key)        std / mega:", legacyStart, legacyStartMega);
        console.log("  legacy batch tx (reused key)        std / mega:", legacyBatch, legacyBatchMega);
        console.log("  legacy total                        std / mega:", legacyTotal, legacyTotalMega);
        console.log("  clean-room one tx (raw 13B salts)   std / mega:", g27, g27Mega);
        console.log(
            "  reduction vs legacy total (bps)     std / mega:",
            10000 - g27 * 10000 / legacyTotal,
            10000 - g27Mega * 10000 / legacyTotalMega
        );
        console.log("  reduction vs legacy batch only (bps)      std:", 10000 - g27 * 10000 / legacyBatch);
        console.log("  production encoding (seed, 8B entries, diverging game) std / mega:", gSeeded, gSeededMega);
        console.log("=== Criterion 3: marginal cost ===");
        console.log("  1-entry game                                 :", g1);
        console.log("  marginal per entry (g27 - g1) / 26           :", (g27 - g1) / 26);
        console.log("  no-op turn ((send-in + 26 no-ops) - g1) / 26 :", (gNoop - g1) / 26);
        // The rejection gate only means something on the optimized default profile.
        if (keccak256(bytes(vm.envOr("FOUNDRY_PROFILE", string("default")))) != keccak256("fast")) {
            assertLe(g27, 700_000, "milestone-1 rejection threshold");
        }
    }

    function _seededEntries(uint256[] memory e) internal pure returns (bytes memory out) {
        for (uint256 i; i < e.length; i++) {
            uint256 w = e[i];
            out = abi.encodePacked(out, uint8(w), uint16(w >> 8), uint16(i + 1), uint8(w >> 128), uint16(w >> 136));
        }
        out = abi.encodePacked(out, uint8(0xFF), new bytes(7));
    }

    // ---------------------------------------------------------------------------------------------
    // Criterion 4: the same kernel behind the storage shell, one transaction per entry
    // ---------------------------------------------------------------------------------------------

    function test_gas_pvpPerTurn() public {
        uint256[] memory e = ReplayData.entries();
        // Move-vs-move entries: a full turn (stored flag 2) where both sides choose a regular move.
        bool[] memory mvm = new bool[](e.length);

        // ---- legacy per-turn (CPU path, no signature) on a reused key ----
        _warmLegacy();
        bytes32 key = _legacyStart();
        uint256[] memory one = new uint256[](1);
        uint256 legacyMvm;
        uint256 legacyMvmMega;
        uint256 legacyAll;
        for (uint256 i; i < e.length; i++) {
            mvm[i] =
                legacy.getBattleContext(key).playerSwitchForTurnFlag == 2 && uint8(e[i]) < 4 && uint8(e[i] >> 128) < 4;
            one[0] = e[i];
            uint256 g = _tx(address(legacyMgr), address(legacy), abi.encodeCall(legacy.executeBatchedTurns, (key, one)));
            legacyAll += g;
            if (mvm[i]) {
                legacyMvm += g;
                legacyMvmMega += lastMega;
            }
        }

        // ---- clean-room PvP shell: warm the region with one finished battle, then measure ----
        vm.prank(p0);
        uint256 h = cr.startPvp(PVP_REGION, p1, 0);
        for (uint256 i; i < e.length; i++) {
            vm.prank(p0);
            cr.executePvpTurn(h, e[i]);
        }
        vm.prank(p0);
        h = cr.startPvp(PVP_REGION, p1, 0);
        uint256 crMvm;
        uint256 crMvmMega;
        uint256 crAll;
        uint256 crAllMega;
        uint256 nMvm;
        for (uint256 i; i < e.length; i++) {
            uint256 g = _tx(p0, address(cr), abi.encodeCall(cr.executePvpTurn, (h, e[i])));
            crAll += g;
            crAllMega += lastMega;
            if (mvm[i]) {
                crMvm += g;
                crMvmMega += lastMega;
                nMvm++;
            }
        }

        // ---- storage / account tally on a third, storage-congruent battle (recording perturbs gas) ----
        vm.prank(p0);
        h = cr.startPvp(PVP_REGION, p1, 0);
        Tally memory mvmTally;
        uint256 kitCalls;
        for (uint256 i; i < e.length; i++) {
            vm.startStateDiffRecording();
            vm.prank(p0);
            cr.executePvpTurn(h, e[i]);
            Vm.AccountAccess[] memory acc = vm.stopAndReturnStateDiff();
            if (mvm[i]) {
                mvmTally = _addTally(mvmTally, _tally(acc));
                kitCalls += _kitCalls(acc);
            }
        }

        console.log("=== Criterion 4: per-turn transactions, move-vs-move entries ===");
        console.log("  move-vs-move entries                          :", nMvm);
        console.log("  legacy avg std / mega                         :", legacyMvm / nMvm, legacyMvmMega / nMvm);
        console.log("  clean-room PvP shell avg std / mega           :", crMvm / nMvm, crMvmMega / nMvm);
        console.log("  clean-room cold SLOADs avg (x100)             :", mvmTally.coldSload * 100 / nMvm);
        console.log(
            "  clean-room value-changing SSTOREs avg (x100)  :",
            (mvmTally.nzToNz + mvmTally.zToNz + mvmTally.nzToZ) * 100 / nMvm
        );
        console.log("  clean-room extra accounts (kits) avg (x100)   :", mvmTally.extraAccounts * 100 / nMvm);
        console.log("  clean-room kit calls avg (x100)               :", kitCalls * 100 / nMvm);
        console.log("  all 27 entries, legacy / clean-room total std :", legacyAll, crAll);
        console.log("  all 27 entries, clean-room total mega         :", crAllMega);
    }

    function _kitCalls(Vm.AccountAccess[] memory acc) internal view returns (uint256 n) {
        for (uint256 i; i < acc.length; i++) {
            if (acc[i].kind == VmSafe.AccountAccessKind.StaticCall && acc[i].accessor == address(cr)) {
                address a = acc[i].account;
                for (uint256 k = 1; k <= 5; k++) {
                    if (a == cr.kitAddress(k)) {
                        n++;
                    }
                }
            }
        }
    }

    // ---------------------------------------------------------------------------------------------
    // Criteria 5 / 6: callbacks and size
    // ---------------------------------------------------------------------------------------------

    function test_callsAndSize() public {
        bytes memory raw = _rawEntries(ReplayData.entries());
        vm.startStateDiffRecording();
        vm.prank(p0);
        cr.playCpuGameRaw(cpu, 0, raw);
        Vm.AccountAccess[] memory acc = vm.stopAndReturnStateDiff();
        uint256 calls = _kitCalls(acc);
        uint256 callbacks;
        for (uint256 i; i < acc.length; i++) {
            if (acc[i].account == address(cr) && acc[i].accessor != p0 && acc[i].accessor != address(this)) {
                callbacks++;
            }
        }
        CleanroomEngine plain = new CleanroomEngine(catalog);
        console.log("=== Criterion 5: callbacks ===");
        console.log("  kit resolver calls in the replay  :", calls);
        console.log("  calls back into the engine (Tier 2):", callbacks);
        console.log("=== Criterion 6: size ===");
        console.log("  CleanroomEngine (kernel + both shells) bytes:", address(plain).code.length);
        for (uint256 k = 1; k <= 5; k++) {
            console.log("  kit bytes", k, cr.kitAddress(k).code.length);
        }
        assertEq(callbacks, 0, "no Tier 2 callbacks");
    }
}
