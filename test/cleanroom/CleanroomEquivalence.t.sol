// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {RosterData} from "../../src/cleanroom/RosterData.sol";
import {TeamDescLib} from "../../src/cleanroom/TeamDescLib.sol";
import {KitBundle} from "../../src/cleanroom/kits/KitBundle.sol";
import {CleanroomReplayBase} from "./CleanroomReplayBase.sol";
import {ReplaySnapshot} from "./LegacyReplayBase.sol";
import {ReplayData} from "./ReplayData.sol";

/// @notice Milestone-1 criterion 1: after each of the 27 entries, every mon's HP, stamina, KO,
///         status and skip flag, both actives, the switch flag, the turn id and the winner equal the
///         legacy Engine's — through the PvP shell (one transaction per entry) and through the
///         stateless CPU shell (the frame after each prefix). Boosted stats are compared too.
contract CleanroomEquivalenceTest is CleanroomReplayBase {
    function setUp() public {
        _setUpLegacy();
        _setUpCleanroom();
    }

    /// @dev A roster version is one contract: the KitBundle runtime, then its rows.
    function test_rosterHoldsKitCode() public view {
        address r = catalog.rosterAddress(V_CSV);
        bytes memory kit = type(KitBundle).runtimeCode;
        assertGt(r.code.length, kit.length);
        assertEq(keccak256(_slice(r.code, kit.length)), keccak256(kit));
        assertEq(TeamDescLib.rowCount(TeamDescLib.open(r)), RosterData.SPECIES);
    }

    function _slice(bytes memory b, uint256 n) private pure returns (bytes memory out) {
        out = new bytes(n);
        for (uint256 i; i < n; i++) {
            out[i] = b[i];
        }
    }

    function test_equivalence_pvpShell() public {
        vm.warp(vm.getBlockTimestamp() + 1);
        bytes32 key = _legacyStart();
        vm.prank(p0);
        uint256 handle = cr.startPvp(7, p1, 0);
        uint256[] memory e = ReplayData.entries();
        for (uint256 i; i < e.length; i++) {
            _legacyStep(key, e[i]);
            vm.prank(p0);
            cr.executePvpTurn(handle, e[i]);
            _assertSame(_legacySnapshot(key), _frameSnapshot(cr.pvpFrame(handle)), i, "pvp");
        }
        assertEq(cr.results(handle) & 0xFF, 2, "p1 wins");
    }

    function test_equivalence_cpuShell() public {
        vm.warp(vm.getBlockTimestamp() + 1);
        bytes32 key = _legacyStart();
        uint256[] memory e = ReplayData.entries();
        bytes memory raw = _rawEntries(e);
        for (uint256 i; i < e.length; i++) {
            _legacyStep(key, e[i]);
            _assertSame(_legacySnapshot(key), _frameSnapshot(cr.previewRaw(p0, cpu, 0, raw, i + 1)), i, "cpu");
        }
        vm.prank(p0);
        assertEq(cr.playCpuGameRaw(cpu, 0, raw), 2, "p1 wins in one transaction");
    }
}
