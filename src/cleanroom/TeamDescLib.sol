// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {FrameLib} from "./FrameLib.sol";
import {RosterData} from "./RosterData.sol";

/// @title TeamDescLib
/// @notice Compact team descriptors: a mon is (species, facet, move picks), 32 bits, and a whole match
///         (both teams, 8 mons) is one word. The STATIC words the kernel reads are derived from a
///         descriptor and the species tables in code (RosterData.staticS / poolWords), so neither the
///         catalog nor the PvP region stores them. The catalog, the registry's clean-room path and the
///         PvP shell's lazy load all decode here, so they share one copy of the derived stats.
/// @dev Mon descriptor (32 bits):
///        species 8 @0 | facet 4 @8 | picks 16 @12 | reserved 4 @28
///      picks: four 4-bit pool positions, move slot k at bits 4k; PICK_EMPTY leaves the slot empty
///      (a KIND_EMPTY record). A team is four mon descriptors (mon i at 32i); a match word is
///      p0's team in the low 128 bits and p1's in the high (lane l at 32l, as FrameLib lanes).
///      Descriptors are validated where they are written (catalog, registry); decoding is unchecked.
///
///      Stats: the species' base stats with the facet's delta folded in, exactly as the registry's
///      legacy getTeams folds it (Facets._computeFacetDelta + GachaTeamRegistry._applyFacetToStats).
///      The fold is precomputed per (species, facet) by processing/cleanroom/generateRoster.py into
///      RosterData.staticS (a branch-tree lookup is cheaper than the arithmetic on chain);
///      test/cleanroom/TeamDescLib.t.sol checks every pair against the registry. Level has no stat
///      effect.
library TeamDescLib {
    uint256 internal constant MON_BITS = 32;
    uint256 internal constant MON_MASK = 0xFFFFFFFF;
    uint256 internal constant SPECIES_MASK = 0xFF;
    uint256 internal constant FACET_SHIFT = 8;
    uint256 internal constant PICKS_SHIFT = 12;
    uint256 internal constant PICK_EMPTY = 0xF;
    /// @dev The default loadout: pool positions 0-3 in order.
    uint256 internal constant DEFAULT_PICKS = 0x3210;
    uint256 internal constant MAX_FACET = 12;
    uint256 internal constant POOL_SLOTS = 8;

    /// @custom:solar-inline always
    function packMon(uint256 species, uint256 facet, uint256 picks) internal pure returns (uint256) {
        unchecked {
            return species | (facet << FACET_SHIFT) | (picks << PICKS_SHIFT);
        }
    }

    /// @notice Lane l's mon descriptor in a match word.
    /// @custom:solar-inline always
    function monAt(uint256 match_, uint256 l) internal pure returns (uint256) {
        unchecked {
            return (match_ >> (l << 5)) & MON_MASK;
        }
    }

    /// @notice Both STATIC words of a mon descriptor.
    function decode(uint256 d) internal pure returns (uint256 s, uint256 m) {
        uint256 id = d & SPECIES_MASK;
        s = RosterData.staticS(id, (d >> FACET_SHIFT) & 0xF);
        (uint256 p0, uint256 p1) = RosterData.poolWords(id);
        m = movesOf(p0, p1, (d >> PICKS_SHIFT) & 0xFFFF);
    }

    /// @notice The STATIC_S word of a mon descriptor.
    function decodeS(uint256 d) internal pure returns (uint256) {
        return RosterData.staticS(d & SPECIES_MASK, (d >> FACET_SHIFT) & 0xF);
    }

    /// @notice The STATIC_M word of a mon descriptor.
    function decodeM(uint256 d) internal pure returns (uint256) {
        (uint256 p0, uint256 p1) = RosterData.poolWords(d & SPECIES_MASK);
        return movesOf(p0, p1, (d >> PICKS_SHIFT) & 0xFFFF);
    }

    /// @notice A match word's sixteen STATIC words [p0 S x4 | p0 M x4 | p1 S x4 | p1 M x4].
    function decodeMatch(uint256 match_) internal pure returns (uint256[16] memory w) {
        unchecked {
            for (uint256 l; l < 8; ++l) {
                uint256 at = ((l >> 2) << 3) | (l & 3);
                (w[at], w[at + 4]) = decode(monAt(match_, l));
            }
        }
    }

    /// @notice CORE at battle start: every lane at its species' base stamina, both sides to act (the
    ///         descriptor twin of FrameLib.initialCore).
    function initialCore(uint256 match_) internal pure returns (uint256 c) {
        unchecked {
            c = FrameLib.FLAG_BOTH_ACT << FrameLib.FLAG_SHIFT;
            for (uint256 l; l < 8; ++l) {
                uint256 st = (RosterData.BASE_STAMINA >> ((monAt(match_, l) & SPECIES_MASK) << 2)) & 0xF;
                c |= st << (FrameLib.laneShift(l) + FrameLib.STAMINA_SHIFT);
            }
        }
    }

    /// @notice A STATIC_M word: the picked pool records in slot order, empty picks as KIND_EMPTY.
    /// @dev Pick p reads record p & 3 of p0 (p < 4) or p1; PICK_EMPTY reads KIND_EMPTY (2).
    function movesOf(uint256 p0, uint256 p1, uint256 picks) internal pure returns (uint256 m) {
        assembly ("memory-safe") {
            let x := xor(p0, p1)
            let p := and(picks, 0xF)
            let r := and(shr(shl(6, and(p, 3)), xor(p0, mul(gt(p, 3), x))), 0xFFFFFFFFFFFFFFFF)
            m := xor(r, mul(eq(p, 0xF), xor(r, 2)))
            p := and(shr(4, picks), 0xF)
            r := and(shr(shl(6, and(p, 3)), xor(p0, mul(gt(p, 3), x))), 0xFFFFFFFFFFFFFFFF)
            m := or(m, shl(64, xor(r, mul(eq(p, 0xF), xor(r, 2)))))
            p := and(shr(8, picks), 0xF)
            r := and(shr(shl(6, and(p, 3)), xor(p0, mul(gt(p, 3), x))), 0xFFFFFFFFFFFFFFFF)
            m := or(m, shl(128, xor(r, mul(eq(p, 0xF), xor(r, 2)))))
            p := shr(12, picks)
            r := and(shr(shl(6, and(p, 3)), xor(p0, mul(gt(p, 3), x))), 0xFFFFFFFFFFFFFFFF)
            m := or(m, shl(192, xor(r, mul(eq(p, 0xF), xor(r, 2)))))
        }
    }

    // =========================================================================================
    // Writers: validation and the registry's move-selection rule
    // =========================================================================================

    /// @notice Whether a mon descriptor names a species in the table, a facet in range, and only
    ///         non-empty pool positions (picks may repeat no position; empty picks are allowed).
    function isValidMon(uint256 d) internal pure returns (bool) {
        unchecked {
            uint256 id = d & SPECIES_MASK;
            if (id >= RosterData.SPECIES || d >> 28 != 0 || (d >> FACET_SHIFT) & 0xF > MAX_FACET) {
                return false;
            }
            (uint256 base, uint256 p0, uint256 p1) = RosterData.species(id);
            if (base == 0) {
                return false;
            }
            uint256 seen;
            for (uint256 k; k < 4; ++k) {
                uint256 p = (d >> (PICKS_SHIFT + (k << 2))) & 0xF;
                if (p == PICK_EMPTY) {
                    continue;
                }
                if (p >= POOL_SLOTS || (seen >> p) & 1 != 0) {
                    return false;
                }
                seen |= uint256(1) << p;
                if (((p < 4 ? p0 : p1) >> ((p & 3) << 6)) & FrameLib.REC_MASK == 0) {
                    return false;
                }
            }
            return true;
        }
    }

    /// @notice The picks a registry move-selection bitmap selects, with the registry's rule
    ///         (_resolveCatalogMoves / _cleanroomMoves): the selected non-empty pool positions in
    ///         position order, at most four; bitmap 0 = the first four non-empty positions.
    function picksFromBitmap(uint256 id, uint256 bitmap) internal pure returns (uint256 picks) {
        unchecked {
            (, uint256 p0, uint256 p1) = RosterData.species(id);
            uint256 n;
            for (uint256 l; l < POOL_SLOTS && n < 4; ++l) {
                if (bitmap != 0 && (bitmap >> l) & 1 == 0) {
                    continue;
                }
                if (((l < 4 ? p0 : p1) >> ((l & 3) << 6)) & FrameLib.REC_MASK != 0) {
                    picks |= l << (n << 2);
                    ++n;
                }
            }
            for (; n < 4; ++n) {
                picks |= PICK_EMPTY << (n << 2);
            }
        }
    }
}
