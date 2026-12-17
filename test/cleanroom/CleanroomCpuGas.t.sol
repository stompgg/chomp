// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import "../../src/Constants.sol";
import "../../src/Structs.sol";
import {console} from "forge-std/console.sol";

import {IEngine} from "../../src/IEngine.sol";
import {IEngineHook} from "../../src/IEngineHook.sol";
import {IRuleset} from "../../src/IRuleset.sol";
import {ICleanroomRegistry} from "../../src/cleanroom/CleanroomEngine.sol";
import {RosterData} from "../../src/cleanroom/RosterData.sol";
import {CPU} from "../../src/cpu/CPU.sol";
import {GachaTeamRegistry} from "../../src/game-layer/GachaTeamRegistry.sol";
import {IGachaRNG} from "../../src/rng/IGachaRNG.sol";
import {IRandomnessOracle} from "../../src/rng/IRandomnessOracle.sol";
import {GasMeasure} from "../abstract/GasMeasure.sol";
import {CleanroomReplayBase} from "./CleanroomReplayBase.sol";
import {ReplayData} from "./ReplayData.sol";

/// @notice Production CPU game end to end on both engines against the real game layer.
///         Legacy (main): CPU.startCustomBattle (phantom CPU config write + start, team reads from
///         GachaTeamRegistry, registry attached as the reward hook), then CPUMoveManager.executeGame.
///         Clean room: playCpuGameRegistryRaw in one transaction: packed team words from a
///         GachaTeamRegistry bound to the clean-room engine, every entry, and the same registry
///         reward code (points, exp, facet draws, quests) at the end.
///         The game is generated once on legacy (random legal moves to a finish) and replayed on both.
contract CleanroomCpuGasTest is CleanroomReplayBase, GasMeasure {
    CPU cpuL;
    address constant CPU_C = address(0xC0C0);
    GachaTeamRegistry reg2;
    uint256 lastMega;

    uint256[4] P0_TEAM = [uint256(1), 5, 7, 6];
    uint256[4] CPU_TEAM = [uint256(5), 7, 4, 1];

    function setUp() public {
        _setUpLegacy();
        _setUpCleanroom();
        // The Embursa kit's rng domain is the replay's Tinderclaws address: point the registry's
        // Embursa ability there (the same code is etched at it in setup).
        (MonStats memory es,, uint256[] memory ea) = gachaReg.getMonData(ReplayData.EMBURSA_ID);
        uint256[] memory add = new uint256[](1);
        add[0] = ((ea[0] >> 160) << 160) | uint256(uint160(ReplayData.MAINNET_TINDERCLAWS));
        gachaReg.modifyMon(ReplayData.EMBURSA_ID, es, new uint256[](0), new uint256[](0), add, ea);

        // ---- legacy: CPU contract + registry config ----
        cpuL = new CPU(IEngine(address(legacy)), new address[](0));
        address[] memory w = new address[](1);
        w[0] = address(cpuL);
        gachaReg.setWhitelistedOpponents(w, new address[](0));
        uint256[] memory ids = new uint256[](4);
        for (uint256 i; i < 4; i++) {
            ids[i] = P0_TEAM[i];
        }
        gachaReg.setTeamForUser(p0, 0, ids, new uint8[](4));

        // ---- clean room: a registry bound to the clean-room engine, with the packed catalog ----
        reg2 = new GachaTeamRegistry(4, 4, IEngine(address(cr)), IGachaRNG(address(0)), GachaTeamRegistry(address(0)));
        for (uint256 id; id < 16; id++) {
            (MonStats memory st, uint256[] memory mv, uint256[] memory ab) = gachaReg.getMonData(id);
            reg2.createMon(id, st, mv, ab, new bytes32[](0), new bytes32[](0));
            reg2.setCleanroomCatalog(id, RosterData.pool(id), _ability(id));
        }
        w[0] = CPU_C;
        reg2.setWhitelistedOpponents(w, new address[](0));
        reg2.setTeamForUser(p0, 0, ids, new uint8[](4));
        cr.setRegistry(ICleanroomRegistry(address(reg2)));
        vm.warp(vm.getBlockTimestamp() + 1 days);
    }

    function _legacyStartCd() internal view returns (bytes memory) {
        uint256[] memory monIndices = new uint256[](4);
        for (uint256 i; i < 4; i++) {
            monIndices[i] = CPU_TEAM[i];
        }
        IEngineHook[] memory hooks = new IEngineHook[](1);
        hooks[0] = IEngineHook(address(gachaReg));
        CustomBattleProposal memory p = CustomBattleProposal({
            p0: p0,
            p0TeamIndex: 0,
            monIndices: monIndices,
            facetIds: new uint8[](4),
            moveSelections: new uint8[](4),
            teamRegistry: gachaReg,
            rngOracle: IRandomnessOracle(address(0)),
            ruleset: IRuleset(INLINE_STAMINA_REGEN_RULESET),
            moveManager: address(cpuL),
            matchmaker: cpuL,
            engineHooks: hooks,
            battleMode: BATTLE_MODE_SINGLES
        });
        return abi.encodeCall(cpuL.startCustomBattle, (p));
    }

    function _approve() internal {
        address[] memory m = new address[](1);
        m[0] = address(cpuL);
        vm.prank(p0);
        legacy.updateMatchmakers(m, new address[](0));
    }

    function _tx(address to, bytes memory cd) internal returns (uint256 g) {
        vm.cool(to);
        vm.cool(address(gachaReg));
        vm.cool(address(reg2));
        vm.recordLogs();
        vm.prank(p0);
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

    /// @dev Plays random legal turns on a legacy CPU battle to a finish; returns the 19-byte entries.
    function _generateGame(uint256 seed) internal returns (bytes memory entries) {
        (bytes32 key,) = legacy.computeBattleKey(p0, address(cpuL));
        _tx(address(cpuL), _legacyStartCd());
        for (uint256 t; t < 200 && legacy.getWinner(key) == address(0); t++) {
            BattleContext memory ctx = legacy.getBattleContext(key);
            uint256 r = uint256(keccak256(abi.encode(seed, t)));
            bytes memory e = abi.encodePacked(
                _pickMove(key, ctx, 0, r), uint104(r >> 40), _pickMove(key, ctx, 1, r >> 128)
            );
            vm.prank(p0);
            cpuL.executeGame(key, e);
            legacy.resetCallContext();
            entries = abi.encodePacked(entries, e);
        }
        require(legacy.getWinner(key) != address(0), "generated game must finish");
    }

    /// @dev move 8 | extra 16, big-endian (the 19-byte entry halves).
    function _pickMove(bytes32 key, BattleContext memory ctx, uint256 side, uint256 r) internal view returns (bytes3) {
        uint256 active = side == 0 ? ctx.p0ActiveMonIndex : ctx.p1ActiveMonIndex;
        uint256 ko = legacy.getKOBitmap(key, side);
        bool mustSwitch = ctx.turnId == 0 || ctx.playerSwitchForTurnFlag == side;
        if (mustSwitch || r % 100 < 10) {
            for (uint256 k; k < 4; k++) {
                uint256 t = ((r >> 8) + k) % 4;
                if (ko & (1 << t) == 0 && (t != active || ctx.turnId == 0)) {
                    return bytes3(uint24((125 << 16) | t));
                }
            }
            return bytes3(uint24(126 << 16));
        }
        if (r % 100 < 18) {
            return bytes3(uint24(126 << 16));
        }
        return bytes3(uint24((((r >> 16) % 4) << 16) | ((r >> 24) % 4)));
    }

    function test_cpuEndToEnd() public {
        _approve();
        bytes memory entries = _generateGame(vm.envOr("CLEANROOM_CPU_SEED", uint256(7)));
        uint256 n = entries.length / 19;

        // ---- legacy: start tx + executeGame tx (registry rewards at the end); the generating game
        //      already warmed the storage key and the registry's player state ----
        (bytes32 key,) = legacy.computeBattleKey(p0, address(cpuL));
        uint256 lPointsBefore = gachaReg.pointsBalance(p0);
        uint256 lStart = _tx(address(cpuL), _legacyStartCd());
        uint256 lStartMega = lastMega;
        uint256 lPlay = _tx(address(cpuL), abi.encodeCall(cpuL.executeGame, (key, entries)));
        uint256 lPlayMega = lastMega;
        require(legacy.getWinner(key) != address(0), "legacy game finished");
        uint256 lPoints = gachaReg.pointsBalance(p0) - lPointsBefore;

        // ---- clean room: one tx ----
        uint256 cfg;
        for (uint256 i; i < 4; i++) {
            cfg |= CPU_TEAM[i] << (i << 3);
        }
        bytes memory cd = abi.encodeCall(cr.playCpuGameRegistryRaw, (CPU_C, 0, cfg, entries));
        _tx(address(cr), cd); // warm the registry's player state, as the generating game did on legacy
        uint256 cPointsBefore = reg2.pointsBalance(p0);
        uint256 cGame = _tx(address(cr), cd);
        uint256 cGameMega = lastMega;
        assertEq(reg2.pointsBalance(p0) - cPointsBefore, lPoints, "same rewards from the same registry code");
        console.log("=== CPU end to end (real GachaTeamRegistry teams + rewards), entries:", n);
        console.log("  legacy start tx       std / mega:", lStart, lStartMega);
        console.log("  legacy executeGame tx std / mega:", lPlay, lPlayMega);
        console.log("  legacy total          std / mega:", lStart + lPlay, lStartMega + lPlayMega);
        console.log("  clean-room one tx     std / mega:", cGame, cGameMega);
        console.log(
            "  reduction (bps)       std / mega:",
            10000 - cGame * 10000 / (lStart + lPlay),
            10000 - cGameMega * 10000 / (lStartMega + lPlayMega)
        );
    }

}
