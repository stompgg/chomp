// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import "../../src/Structs.sol";
import {FrameLib} from "../../src/cleanroom/FrameLib.sol";
import {RosterData} from "../../src/cleanroom/RosterData.sol";
import {TeamDescLib} from "../../src/cleanroom/TeamDescLib.sol";
import {LegacyReplayBase} from "./LegacyReplayBase.sol";

/// @notice Compact team descriptors against the registry they replace: for every species, every facet
///         and a spread of move selections, the registry's legacy getTeams (monStats with the facet
///         folded by Facets, moves by _resolveCatalogMoves) and its clean-room getPackedMatch (now
///         decoded from descriptors and the species table in code) give the same STATIC words.
contract TeamDescLibTest is LegacyReplayBase {
    address constant OPP = address(0x0FF0);
    address constant USER = address(0xBEEF);

    function setUp() public {
        _setUpLegacy();
        address[] memory w = new address[](1);
        w[0] = OPP;
        gachaReg.setWhitelistedOpponents(w, new address[](0));
        uint256[] memory ids = new uint256[](4);
        (ids[0], ids[1], ids[2], ids[3]) = (0, 1, 2, 3);
        gachaReg.setTeamForUser(p0, 0, ids, new uint8[](4));
    }

    /// @dev Every species' table row against the registry the legacy deploy scripts wrote.
    function test_speciesTableMatchesRegistry() public view {
        for (uint256 id; id < 16; id++) {
            (MonStats memory st, uint256[] memory moves,) = gachaReg.getMonData(id);
            (uint256 s, uint256 p0w, uint256 p1w) = RosterData.species(id);
            assertEq(s, _staticS(id, st), "base STATIC_S");
            uint256[] memory pool = RosterData.pool(id);
            assertEq(pool.length, moves.length, "pool size");
            for (uint256 k; k < pool.length; k++) {
                assertEq(((k < 4 ? p0w : p1w) >> ((k & 3) << 6)) & FrameLib.REC_MASK, pool[k], "pool record");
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
        uint256[16] memory w = gachaReg.getPackedMatch(p0, 0, OPP, cfg);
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

    function test_descriptorValidation() public pure {
        assertTrue(TeamDescLib.isValidMon(TeamDescLib.packMon(15, 12, TeamDescLib.DEFAULT_PICKS)));
        assertTrue(TeamDescLib.isValidMon(TeamDescLib.packMon(0, 0, 0xFFF4)));
        assertFalse(TeamDescLib.isValidMon(TeamDescLib.packMon(16, 0, TeamDescLib.DEFAULT_PICKS)), "species");
        assertFalse(TeamDescLib.isValidMon(TeamDescLib.packMon(0, 13, TeamDescLib.DEFAULT_PICKS)), "facet");
        assertFalse(TeamDescLib.isValidMon(TeamDescLib.packMon(3, 0, 0xFFF4)), "empty pool position");
        assertFalse(TeamDescLib.isValidMon(TeamDescLib.packMon(0, 0, 0x0010)), "repeated position");
        assertFalse(TeamDescLib.isValidMon(TeamDescLib.packMon(0, 0, 0x3210) | (1 << 28)), "reserved bits");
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
