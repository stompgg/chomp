// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import "../../src/Structs.sol";
import {CleanroomCatalog} from "../../src/cleanroom/CleanroomCatalog.sol";
import {FrameLib} from "../../src/cleanroom/FrameLib.sol";
import {RosterData} from "../../src/cleanroom/RosterData.sol";
import {TeamDescLib} from "../../src/cleanroom/TeamDescLib.sol";
import {ParityKitBundle} from "./ParityKitBundle.sol";
import {LegacyReplayBase} from "./LegacyReplayBase.sol";

/// @notice Compact team descriptors against the registry they replace: for every row of the current
///         roster (RosterData.roster(), row id = mon id), every facet and a spread of move selections,
///         the registry's legacy getTeams (monStats with the facet folded by Facets, moves by
///         _resolveCatalogMoves) and its clean-room getCpuMatchDesc (descriptors decoded against the
///         published roster) give the same STATIC words.
contract TeamDescLibTest is LegacyReplayBase {
    address constant OPP = address(0x0FF0);
    address constant USER = address(0xBEEF);
    CleanroomCatalog catalog;
    /// @dev The published roster's handle (TeamDescLib.open).
    uint256 roster;

    function setUp() public {
        _setUpLegacy();
        catalog = new CleanroomCatalog();
        address r = catalog.publishRoster(1, type(ParityKitBundle).runtimeCode, RosterData.roster());
        roster = TeamDescLib.open(r);
        gachaReg.setCleanroomRoster(address(catalog), 1);
        address[] memory w = new address[](1);
        w[0] = OPP;
        gachaReg.setWhitelistedOpponents(w, new address[](0));
        uint256[] memory ids = new uint256[](4);
        (ids[0], ids[1], ids[2], ids[3]) = (0, 1, 2, 3);
        gachaReg.setTeamForUser(p0, 0, ids, new uint8[](4));
    }

    /// @dev Every row of the current roster against the registry the legacy deploy scripts wrote: its
    ///      facet-0 STATIC_S, every pool record (one pick each) and the empty slot.
    function test_rosterMatchesRegistry() public view {
        assertEq(TeamDescLib.rowCount(roster), 16, "rows");
        for (uint256 id; id < 16; id++) {
            (MonStats memory st, uint256[] memory moves,) = gachaReg.getMonData(id);
            assertEq(TeamDescLib.decodeS(roster, TeamDescLib.packMon(id, 0, 0)), _staticS(id, st), "base STATIC_S");
            uint256[] memory pool = RosterData.pool(id);
            assertEq(pool.length, moves.length, "pool size");
            for (uint256 k; k < pool.length; k++) {
                uint256 m = TeamDescLib.decodeM(roster, TeamDescLib.packMon(id, 0, 0xFFF0 | k));
                assertEq(FrameLib.recordAt(m, 0), pool[k], "pool record");
                assertEq(FrameLib.recordAt(m, 3), FrameLib.KIND_EMPTY, "empty pick");
            }
        }
    }

    /// @dev 16 species x 13 facets x 6 move selections, four mons per registry call.
    function test_registryFoldMatchesDescriptors() public {
        uint8[6] memory bitmaps = [uint8(0), 0x0F, 0x1E, 0x1D, 0x13, 0x01];
        for (uint256 f; f <= 12; f++) {
            for (uint256 g; g < 4; g++) {
                for (uint256 b; b < bitmaps.length; b++) {
                    _check(g, f, bitmaps[b]);
                }
            }
        }
    }

    /// @dev Species 4g..4g+3 with facets f, f+1, f+2, f+3 (mod 13) and move selection `bitmap`.
    function _check(uint256 g, uint256 f, uint8 bitmap) internal {
        uint256[] memory ids = new uint256[](4);
        uint8[] memory facets = new uint8[](4);
        uint8[] memory sels = new uint8[](4);
        uint256 cfg;
        for (uint256 i; i < 4; i++) {
            ids[i] = 4 * g + i;
            facets[i] = uint8((f + i) % 13);
            sels[i] = bitmap;
            cfg |= (ids[i] << (i << 3)) | (uint256(facets[i]) << (32 + (i << 2))) | (uint256(bitmap) << (48 + (i << 3)));
        }
        vm.prank(USER);
        gachaReg.setOpponentTeam(OPP, ids, facets, sels);
        (, Mon[] memory legacyTeam) = gachaReg.getTeams(p0, 0, OPP, uint16(uint160(USER)));
        (uint256 version, uint256 desc) = gachaReg.getCpuMatchDesc(p0, 0, OPP, cfg);
        assertEq(version, 1, "current roster version");
        uint256[16] memory w = TeamDescLib.decodeMatch(roster, desc);
        for (uint256 i; i < 4; i++) {
            Mon memory mon = legacyTeam[i];
            assertEq(w[8 + i], _staticS(ids[i], mon.stats), "STATIC_S = legacy folded stats");
            // STATIC_M: slot k holds the pool record of the registry move in slot k.
            (, uint256[] memory words,) = gachaReg.getMonData(ids[i]);
            uint256[] memory pool = RosterData.pool(ids[i]);
            for (uint256 k; k < 4; k++) {
                uint256 rec = FrameLib.recordAt(w[12 + i], k);
                uint256 legacyWord = k < mon.moves.length ? mon.moves[k] : 0;
                if (legacyWord == 0) {
                    assertEq(rec, FrameLib.KIND_EMPTY, "empty slot");
                    continue;
                }
                uint256 pos = type(uint256).max;
                for (uint256 q; q < words.length; q++) {
                    if (words[q] == legacyWord) {
                        pos = q;
                    }
                }
                assertEq(rec, pool[pos], "move slot record");
            }
        }
    }

    function test_descriptorValidation() public view {
        uint256 r = roster;
        assertTrue(TeamDescLib.isValidMon(r, TeamDescLib.packMon(15, 12, TeamDescLib.DEFAULT_PICKS)));
        assertTrue(TeamDescLib.isValidMon(r, TeamDescLib.packMon(0, 0, 0xFFF4)));
        assertFalse(TeamDescLib.isValidMon(r, TeamDescLib.packMon(16, 0, TeamDescLib.DEFAULT_PICKS)), "row");
        assertFalse(TeamDescLib.isValidMon(r, TeamDescLib.packMon(0, 13, TeamDescLib.DEFAULT_PICKS)), "facet");
        assertFalse(TeamDescLib.isValidMon(r, TeamDescLib.packMon(3, 0, 0xFFF4)), "empty pool position");
        assertFalse(TeamDescLib.isValidMon(r, TeamDescLib.packMon(0, 0, 0xFFFE)), "slot 14");
        assertFalse(TeamDescLib.isValidMon(r, TeamDescLib.packMon(0, 0, 0x0010)), "repeated position");
        assertFalse(TeamDescLib.isValidMon(r, TeamDescLib.packMon(0, 0, 0x3210) | (1 << 32)), "high bits");
        assertFalse(
            TeamDescLib.isValidMon(TeamDescLib.open(address(0xdead)), TeamDescLib.packMon(0, 0, 0x3210)), "no roster"
        );
    }

    /// @notice A published version is immutable: republishing it reverts, and a new version is a new
    ///         address (an old battle keeps decoding its own rows).
    function test_rosterVersionsAreImmutable() public {
        bytes memory data = RosterData.roster();
        vm.expectRevert();
        catalog.publishRoster{gas: 5_000_000}(1, "", data);
        address r2 = catalog.publishRoster(2, "", RosterData.roster());
        assertTrue(r2 != TeamDescLib.addressOf(roster), "new version, new address");
        assertEq(r2, catalog.rosterAddress(2));
        // A data-only roster (no kit code) decodes the same rows as the bundle roster.
        uint256 h2 = TeamDescLib.open(r2);
        assertEq(TeamDescLib.rowCount(h2), 16);
        for (uint256 id; id < 16; id++) {
            uint256 d = TeamDescLib.packMon(id, id % 13, TeamDescLib.DEFAULT_PICKS);
            (uint256 s1, uint256 m1) = TeamDescLib.decode(roster, d);
            (uint256 s2, uint256 m2) = TeamDescLib.decode(h2, d);
            assertEq(s1, s2);
            assertEq(m1, m2);
        }
    }

    function _staticS(uint256 monId, MonStats memory s) internal pure returns (uint256) {
        return FrameLib.packStaticS(
            s.hp,
            s.attack,
            s.defense,
            s.specialAttack,
            s.specialDefense,
            s.speed,
            s.stamina,
            uint8(s.type1),
            uint8(s.type2),
            monId,
            RosterData.ability(monId)
        );
    }
}
