// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {IEngine} from "../../src/IEngine.sol";
import {BattleEndContext, Mon, MonStats} from "../../src/Structs.sol";
import {CleanroomDoublesEngine} from "../../src/cleanroom/CleanroomDoublesEngine.sol";
import {CleanroomEngine} from "../../src/cleanroom/CleanroomEngine.sol";
import {CleanroomShellBase, ICleanroomRegistry} from "../../src/cleanroom/CleanroomShellBase.sol";
import {FrameLib} from "../../src/cleanroom/FrameLib.sol";
import {TeamDescLib} from "../../src/cleanroom/TeamDescLib.sol";
import {GachaTeamRegistry} from "../../src/game-layer/GachaTeamRegistry.sol";
import {IGachaRNG} from "../../src/rng/IGachaRNG.sol";
import {RosterData} from "../../src/cleanroom/RosterData.sol";
import {CleanroomDoublesBase} from "./CleanroomDoublesBase.sol";
import {ParityKitBundle} from "./ParityKitBundle.sol";
import {Vm} from "forge-std/Vm.sol";

/// @notice PvP over the game-layer registry's teams on both clean-room engines: a registry-backed start
///         (the registry resolves each player's live team against its current roster version), the
///         registry as end hook with the engines serving its settlement callbacks (getBattleEndContext
///         and the mon-state views), rewards granted at a KO ending, none for timeouts and forfeits,
///         and no reward path for catalog (stand-in) battles.
contract CleanroomPvpRegistryTest is CleanroomDoublesBase {
    GachaTeamRegistry reg;
    uint256 constant REGION = 9;
    bytes32 constant GACHA_EVENT = keccak256("GachaEvent(bytes32,uint256,uint256)");

    function setUp() public override {
        super.setUp();
        reg = new GachaTeamRegistry(4, 4, IEngine(address(cr)), IGachaRNG(address(0)), GachaTeamRegistry(address(0)));
        for (uint256 id; id < 16; id++) {
            (MonStats memory st, uint256[] memory mv, uint256[] memory ab) = gachaReg.getMonData(id);
            reg.createMon(id, st, mv, ab, new bytes32[](0), new bytes32[](0));
        }
        reg.setCleanroomRoster(address(catalog), V_CSV);
        reg.setCleanroomEngine(address(dce), true);
        cr.setRegistry(ICleanroomRegistry(address(reg)));
        dce.setRegistry(ICleanroomRegistry(address(reg)));
        vm.warp(vm.getBlockTimestamp() + 1 days);
    }

    /// @dev One corpus game's teams on legacy, the catalog and the registry: species `a` for p0 and `b`
    ///      for p1 (8 bits per mon), facet 0 and the default four pool moves (the registry's default
    ///      loadout), so all three agree.
    function _setTeams(uint256 a, uint256 b) internal {
        _setTeam(p0, a);
        _setTeam(p1, b);
    }

    function _setTeam(address player, uint256 species) internal {
        Mon[] memory legacyTeam = new Mon[](4);
        uint256 team;
        uint256[] memory ids = new uint256[](4);
        for (uint256 i; i < 4; i++) {
            uint256 id = (species >> (i << 3)) & 0xFF;
            ids[i] = id;
            (Mon memory mon, uint256 desc,,) = _csvMon(id, 0, TeamDescLib.DEFAULT_PICKS);
            legacyTeam[i] = mon;
            team |= desc << (i << 5);
        }
        legacyRegistry.setTeam(player, legacyTeam);
        catalog.setTeam(player, 0, V_CSV, team);
        reg.setTeamForUser(player, 0, ids, new uint8[](4));
    }

    function _singlesOffer(uint64 deadline) internal view returns (bytes memory) {
        CleanroomEngine.RegistryOffer memory o = CleanroomEngine.RegistryOffer({
            p0: p0, p1: p1, p0Team: 0, p1Team: 0, nonce: uint64(cr.offerNonces(p0)), deadline: deadline
        });
        bytes32 structHash = keccak256(
            abi.encode(
                keccak256(
                    "PvpRegistryOffer(address p0,address p1,uint16 p0Team,uint16 p1Team,uint64 nonce,uint64 deadline)"
                ),
                o.p0,
                o.p1,
                o.p0Team,
                o.p1Team,
                o.nonce,
                o.deadline
            )
        );
        (bytes32 r, bytes32 vs) =
            _signTypedCompact(P0_PK, _domainSeparatorFor("CleanroomEngine", address(cr)), structHash);
        return abi.encodeCall(cr.startPvpRegistrySigned, (REGION, o, r, vs));
    }

    function _doublesOffer() internal view returns (bytes memory) {
        CleanroomDoublesEngine.RegistryOffer memory o = CleanroomDoublesEngine.RegistryOffer({
            p0: p0, p1: p1, p0Team: 0, p1Team: 0, nonce: uint64(dce.offerNonces(p0)), deadline: type(uint64).max
        });
        bytes32 structHash = keccak256(
            abi.encode(
                keccak256(
                    "DoublesRegistryOffer(address p0,address p1,uint16 p0Team,uint16 p1Team,uint64 nonce,uint64 deadline)"
                ),
                o.p0,
                o.p1,
                o.p0Team,
                o.p1Team,
                o.nonce,
                o.deadline
            )
        );
        (bytes32 r, bytes32 vs) =
            _signTypedCompact(P0_PK, _domainSeparatorFor("CleanroomDoublesEngine", address(dce)), structHash);
        return abi.encodeCall(dce.startDoublesRegistrySigned, (REGION, o, r, vs));
    }

    function _hookFailures(Vm.Log[] memory logs) internal view returns (uint256 n) {
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter != address(cr) && logs[i].emitter != address(dce)) {
                continue;
            }
            if (logs[i].topics[0] == keccak256("PvpHookFailed(uint256)")) {
                n++;
            }
        }
    }

    function _gachaEvents(Vm.Log[] memory logs, uint256 handle) internal view returns (uint256 n) {
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter == address(reg) && logs[i].topics[0] == GACHA_EVENT) {
                assertEq(uint256(logs[i].topics[1]), handle, "GachaEvent battle key = handle");
                n++;
            }
        }
    }

    /// @dev A finished legacy-generated singles game for the current teams (tries seeds until one ends).
    function _finishedSingles() internal returns (uint256[] memory e) {
        for (uint256 s = 1; s < 40; s++) {
            bool fin;
            (e, fin) = _generateSingles(_rand(0x5EED, s));
            if (fin) {
                return e;
            }
        }
        revert("no finished singles game");
    }

    function _finishedDoubles() internal returns (uint256[] memory e) {
        for (uint256 s = 1; s < 40; s++) {
            bool fin;
            (e, fin) = _generateDoubles(_rand(0xD0B1E, s), 1000);
            if (fin) {
                return e;
            }
        }
        revert("no finished doubles game");
    }

    function test_singlesRegistryBattleGrantsRewards() public {
        _setTeams(0x03_02_01_00, 0x07_06_05_04);
        uint256[] memory e = _finishedSingles();
        uint256 p0Before = reg.pointsBalance(p0);
        uint256 p1Before = reg.pointsBalance(p1);

        vm.recordLogs();
        bytes memory startCdcr = _singlesOffer(type(uint64).max);
        vm.prank(p1);
        _callOrBubble(address(cr), startCdcr);
        uint256 h = (REGION << 16) | cr.offerNonces(p0);
        // The registry resolved the same descriptor the catalog holds for these teams.
        (uint256 version, uint256 desc) = catalog.getMatchDesc(p0, 0, p1, 0);
        (uint256 rv, uint256 rd) = reg.getPvpMatchDesc(p0, 0, p1, 0);
        assertEq(rv, version);
        assertEq(rd, desc, "registry descriptor = catalog descriptor");

        uint256 w;
        for (uint256 i; i < e.length && w == 0; i++) {
            (uint256 packed, bytes32 r, bytes32 vs) = _buildTurnSubmissionForDomain(
                _domainSeparatorFor("CleanroomEngine", address(cr)),
                _signKey(address(cr), h),
                uint64(i),
                e[i],
                P0_PK,
                P1_PK
            );
            vm.prank(i % 2 == 0 ? p0 : p1);
            w = cr.submitTurnAndExecute(h, packed, r, vs);
        }
        assertGt(w, 0, "the game ended on KOs");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(_gachaEvents(logs, h), 1, "registry rewards settled");
        assertEq(_hookFailures(logs), 0, "the registry's hook fits the engine's gas cap");
        assertGt(reg.pointsBalance(p0), p0Before, "p0 rewarded");
        assertGt(reg.pointsBalance(p1), p1Before, "p1 rewarded");
        // Outside a settlement the engine serves no context.
        vm.expectRevert(CleanroomShellBase.NoSettlement.selector);
        cr.getBattleEndContext(bytes32(h));
    }

    function test_doublesRegistryBattleGrantsRewards() public {
        _setTeams(0x03_02_01_00, 0x07_06_05_04);
        uint256[] memory e = _finishedDoubles();
        uint256 p0Before = reg.pointsBalance(p0);
        vm.recordLogs();
        bytes memory startCddce = _doublesOffer();
        vm.prank(p1);
        _callOrBubble(address(dce), startCddce);
        uint256 h = (REGION << 16) | dce.offerNonces(p0);
        uint256 w;
        for (uint256 i; i * 2 < e.length && w == 0; i++) {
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
            w = dce.submitSlotTurnAndExecute(h, c, rv, r, vs);
        }
        assertGt(w, 0, "the game ended on KOs");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(_gachaEvents(logs, h), 1, "registry rewards settled");
        assertEq(_hookFailures(logs), 0, "the registry's hook fits the engine's gas cap");
        assertGt(reg.pointsBalance(p0), p0Before, "p0 rewarded");
    }

    /// @dev A game-ending drain of staged turns settles rewards too (executeBuffered names the players).
    function test_stagedFinishSettlesRewards() public {
        _setTeams(0x03_02_01_00, 0x07_06_05_04);
        uint256[] memory e = _finishedSingles();
        bytes memory startCdcr = _singlesOffer(type(uint64).max);
        vm.prank(p1);
        _callOrBubble(address(cr), startCdcr);
        uint256 h = (REGION << 16) | cr.offerNonces(p0);
        uint256 n = e.length;
        // Run all but the last 3 turns directly, stage the last 3.
        uint256 direct = n > 3 ? n - 3 : 0;
        for (uint256 i; i < n; i++) {
            (uint256 packed, bytes32 r, bytes32 vs) = _buildTurnSubmissionForDomain(
                _domainSeparatorFor("CleanroomEngine", address(cr)),
                _signKey(address(cr), h),
                uint64(i),
                e[i],
                P0_PK,
                P1_PK
            );
            vm.prank(i % 2 == 0 ? p0 : p1);
            if (i < direct) {
                cr.submitTurnAndExecute(h, packed, r, vs);
            } else {
                cr.submitTurn(h, packed, r, vs);
            }
        }
        vm.recordLogs();
        assertGt(cr.executeBuffered(h, p0, p1), 0, "the drain ended the game");
        assertEq(_gachaEvents(vm.getRecordedLogs(), h), 1, "registry rewards settled");
        // Wrong players are refused.
        vm.expectRevert(CleanroomShellBase.NotPlayers.selector);
        cr.executeBuffered(h, p1, p0);
    }

    function test_forfeitAndStaleGrantNoRewards() public {
        _setTeams(0x03_02_01_00, 0x07_06_05_04);
        uint256 p0Before = reg.pointsBalance(p0);
        bytes memory startCdcr = _singlesOffer(type(uint64).max);
        vm.prank(p1);
        _callOrBubble(address(cr), startCdcr);
        uint256 h = (REGION << 16) | cr.offerNonces(p0);
        vm.recordLogs();
        vm.prank(p0);
        cr.forfeitPvp(h, p1);
        assertEq(_gachaEvents(vm.getRecordedLogs(), h), 0, "no reward for a forfeit");
        assertEq(reg.pointsBalance(p0), p0Before);

        bytes memory startCd2 = _singlesOffer(type(uint64).max);
        vm.prank(p1);
        _callOrBubble(address(cr), startCd2);
        uint256 h2 = (REGION << 16) | cr.offerNonces(p0);
        vm.warp(vm.getBlockTimestamp() + 1 hours + 1);
        vm.recordLogs();
        cr.endStalePvp(h2);
        assertEq(_gachaEvents(vm.getRecordedLogs(), h2), 0, "no reward for a timeout");
    }

    function test_registryStartValidatesTeams() public {
        _setTeams(0x03_02_01_00, 0x07_06_05_04);
        // A team index with no live team.
        CleanroomEngine.RegistryOffer memory o = CleanroomEngine.RegistryOffer({
            p0: p0, p1: p1, p0Team: 3, p1Team: 0, nonce: 0, deadline: type(uint64).max
        });
        vm.expectRevert();
        reg.getPvpMatchDesc(o.p0, o.p0Team, o.p1, o.p1Team);
        // A whitelisted CPU account cannot be a PvP side.
        address[] memory w = new address[](1);
        w[0] = p1;
        reg.setWhitelistedOpponents(w, new address[](0));
        vm.expectRevert(GachaTeamRegistry.CpuInPvp.selector);
        reg.getPvpMatchDesc(p0, 0, p1, 0);
    }

    /// @dev A catalog (stand-in) battle that names the registry as its end hook gets no rewards: the
    ///      engine publishes no settlement context for it, so the registry's hook fails (tolerated).
    function test_catalogBattleCannotUseTheRegistryHook() public {
        _setTeams(0x03_02_01_00, 0x07_06_05_04);
        uint256[] memory e = _finishedSingles();
        uint256 p0Before = reg.pointsBalance(p0);
        bytes memory startCdcr = _crPvpStartCd(REGION, address(reg));
        vm.prank(p1);
        _callOrBubble(address(cr), startCdcr);
        uint256 h = (REGION << 16) | cr.offerNonces(p0);
        vm.recordLogs();
        uint256 w;
        for (uint256 i; i < e.length && w == 0; i++) {
            (uint256 packed, bytes32 r, bytes32 vs) = _buildTurnSubmissionForDomain(
                _domainSeparatorFor("CleanroomEngine", address(cr)),
                _signKey(address(cr), h),
                uint64(i),
                e[i],
                P0_PK,
                P1_PK
            );
            vm.prank(i % 2 == 0 ? p0 : p1);
            w = cr.submitTurnAndExecute(h, packed, r, vs);
        }
        assertGt(w, 0);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(_gachaEvents(logs, h), 0, "no GachaEvent");
        assertEq(reg.pointsBalance(p0), p0Before, "no points");
        bool failed;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter == address(cr) && logs[i].topics[0] == keccak256("PvpHookFailed(uint256)")) {
                failed = true;
            }
        }
        assertTrue(failed, "the hook failed and the end went through");
    }

    function test_registryStartNeedsARegistry() public {
        CleanroomEngine fresh = new CleanroomEngine(catalog);
        CleanroomEngine.RegistryOffer memory o = CleanroomEngine.RegistryOffer({
            p0: p0, p1: p1, p0Team: 0, p1Team: 0, nonce: 0, deadline: type(uint64).max
        });
        vm.prank(p1);
        vm.expectRevert(CleanroomShellBase.NoRegistry.selector);
        fresh.startPvpRegistrySigned(1, o, bytes32(0), bytes32(0));
    }

    /// @dev One current roster version for every new battle: the registry stores teams as version-free
    ///      mon ids, so after a rebalance (a new version) the same teams start on the new one, while a
    ///      battle in flight keeps the version it began under.
    function test_newBattlesUseTheCurrentRosterVersion() public {
        _setTeams(0x03_02_01_00, 0x07_06_05_04);
        bytes memory cdA = _singlesOffer(type(uint64).max);
        vm.prank(p1);
        _callOrBubble(address(cr), cdA);
        uint256 hA = (REGION << 16) | cr.offerNonces(p0);

        catalog.publishRoster(3, type(ParityKitBundle).runtimeCode, RosterData.roster());
        reg.setCleanroomRoster(address(catalog), 3);
        (uint256 version,) = reg.getPvpMatchDesc(p0, 0, p1, 0);
        assertEq(version, 3, "the registry serves the new version");

        bytes memory cdB = _doublesOffer();
        vm.recordLogs();
        vm.prank(p1);
        _callOrBubble(address(dce), cdB);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool seen;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter == address(dce) && logs[i].topics[0] == keccak256("PvpStart(uint256,uint256,uint256,uint256)")) {
                (uint256 a,,) = abi.decode(logs[i].data, (uint256, uint256, uint256));
                assertEq(a >> 160, 3, "the new battle starts on version 3");
                seen = true;
            }
        }
        assertTrue(seen);
        // Battle A, started before the switch, is pinned to version 1.
        uint256 hdrA = uint256(vm.load(address(cr), bytes32(uint256(keccak256("chomp.cleanroom.region")) + REGION * 128)));
        assertEq((hdrA >> FrameLib.ROSTER_SHIFT) & 0xFFFF, V_CSV, "in-flight battle keeps its version");
        assertEq(cr.winnerOf(hA), 0);
    }

    /// @dev The doubles CPU game against the registry: the same rewards path as the singles one.
    function test_doublesCpuGameAgainstTheRegistryGrantsRewards() public {
        address cpuAcct = address(0xC0C0);
        address[] memory w = new address[](1);
        w[0] = cpuAcct;
        reg.setWhitelistedOpponents(w, new address[](0));
        _setTeams(0x03_02_01_00, 0x07_06_05_04);
        uint256[] memory e = _finishedDoubles();
        uint256 cfg = 0x07_06_05_04; // the CPU team's mon ids; facets 0, default moves
        (uint256 version, uint256 desc) = reg.getCpuMatchDesc(p0, 0, cpuAcct, cfg);
        (uint256 cv, uint256 cd) = catalog.getMatchDesc(p0, 0, p1, 0);
        assertEq(version, cv);
        assertEq(desc, cd, "registry CPU descriptor = catalog descriptor");
        uint256 before = reg.pointsBalance(p0);
        vm.recordLogs();
        vm.prank(p0);
        uint256 winner = dce.playDoublesRegistry(cpuAcct, 0, cfg, e);
        assertGt(winner, 0);
        assertGt(reg.pointsBalance(p0), before, "rewarded");
        bool battle;
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter == address(dce) && logs[i].topics[0] == keccak256("DoublesBattle(address,uint256,uint256)")) {
                (uint256 packed, uint256 d) = abi.decode(logs[i].data, (uint256, uint256));
                assertEq(d, desc);
                assertEq((packed >> 74) & 0xFFFF, version);
                battle = true;
            }
        }
        assertTrue(battle, "DoublesBattle record");
    }
}
