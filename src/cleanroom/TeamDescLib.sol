// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {FrameLib} from "./FrameLib.sol";

/// @title TeamDescLib
/// @notice Compact team descriptors over versioned rosters. A roster version is one contract: the kit
///         code of every kit its records name (a KitBundle, which the kernel STATICCALLs for every kit
///         mechanic; kits/KitBundle.sol) followed by its rows, read with EXTCODECOPY. A row is a mon: its
///         STATIC_S word for every facet (precomputed, so no facet arithmetic on chain) and its move
///         pool. A mon descriptor names a row, a facet and four pool picks in 32 bits, so a whole match
///         (both teams, 8 mons) is one word. The PvP shell stores that word plus the roster version, and
///         decodes a lane's STATIC words in memory when a turn first needs them. Rows are arbitrary (any
///         stats, types, ability and move records), so a roster can hold historical mons, variants or
///         upgraded kits.
/// @dev Mon descriptor (32 bits): row 12 @0 | facet 4 @12 | picks 16 @16.
///      picks: four 4-bit pool positions, move slot k at bits 4k; PICK_EMPTY (15) leaves the slot
///      empty. A team is four mon descriptors (mon i at 32i); a match word is p0's team in the low
///      128 bits and p1's in the high (lane l at 32l, as FrameLib lanes). Descriptors are validated
///      where they are written (catalog, registry); decoding is unchecked.
///
///      Roster code: [kit code | row n-1 | ... | row 1 | row 0 | row count, 2 bytes]. The kit code is
///      any length (a KitBundle runtime, or one STOP byte for a data-only roster), so rows are found
///      from the end: row 0 starts at row0 = code size - 2 - ROW_BYTES and row r at row0 - r * ROW_BYTES.
///      A roster handle (open) is the address with row0 in bits 160+; EXTCODECOPY, EXTCODESIZE and
///      STATICCALL take their address operand mod 2^160, so a handle is used as the address directly.
///      A row is
///        words 0-12   STATIC_S with facet 0..12 folded in (RosterLib.applyFacet)
///        words 13-16  the pool: 16 move records, four per word; slot 15 always holds KIND_EMPTY, so
///                     an empty pick reads an empty record with no branch. Unused slots are zero.
///      Limits: 4096 rows per roster, 15 pool moves per row, facets 0-12.
///      Rosters are published CREATE3-style from (publisher, version), so a battle stores only its
///      16-bit version and derives the address with two hashes.
library TeamDescLib {
    uint256 internal constant MON_MASK = 0xFFFFFFFF;
    uint256 internal constant ROW_MASK = 0xFFF;
    uint256 internal constant FACET_SHIFT = 12;
    uint256 internal constant PICKS_SHIFT = 16;
    uint256 internal constant PICK_EMPTY = 0xF;
    /// @dev The default loadout: pool positions 0-3 in order.
    uint256 internal constant DEFAULT_PICKS = 0x3210;
    uint256 internal constant MAX_FACET = 12;
    uint256 internal constant FACETS = 13;
    uint256 internal constant POOL_SLOTS = 16;
    uint256 internal constant POOL_OFFSET = FACETS * 32;
    uint256 internal constant ROW_BYTES = (FACETS + POOL_SLOTS / 4) * 32;
    uint256 internal constant MAX_VERSION = 0xFFFF;
    /// @dev The row-count trailer after the last row.
    uint256 internal constant TRAILER_BYTES = 2;
    uint256 internal constant ROW0_SHIFT = 160;
    /// @dev keccak256 of the CREATE3 proxy init code (SinglesKernel.PROXY_INITCODE_HASH).
    bytes32 internal constant PROXY_INITCODE_HASH = 0x21c35dbe1b344a2488cf3321d6ce542f8e9f305544ff09e4993a62319a497c1f;

    /// @custom:solar-inline always
    function packMon(uint256 row, uint256 facet, uint256 picks) internal pure returns (uint256) {
        unchecked {
            return row | (facet << FACET_SHIFT) | (picks << PICKS_SHIFT);
        }
    }

    /// @notice Lane l's mon descriptor in a match word.
    /// @custom:solar-inline always
    function monAt(uint256 match_, uint256 l) internal pure returns (uint256) {
        unchecked {
            return (match_ >> (l << 5)) & MON_MASK;
        }
    }

    /// @notice The address of roster `version` published by `publisher` (CREATE3: a CREATE2 proxy at
    ///         salt `version`, which CREATEs the roster at its nonce 1).
    function rosterAddress(address publisher, uint256 version) internal pure returns (address a) {
        assembly ("memory-safe") {
            let m := mload(0x40)
            mstore(0x00, publisher)
            mstore8(0x0b, 0xff)
            mstore(0x20, version)
            mstore(0x40, PROXY_INITCODE_HASH)
            mstore(0x14, keccak256(0x0b, 0x55))
            mstore(0x40, m)
            mstore(0x00, 0xd694)
            mstore8(0x34, 0x01)
            a := and(keccak256(0x1e, 0x17), 0xffffffffffffffffffffffffffffffffffffffff)
        }
    }

    /// @notice A roster's handle: its address with row 0's code offset (code size - TRAILER_BYTES -
    ///         ROW_BYTES) in bits 160+. 0 if no roster with a row is deployed at `roster`.
    function open(address roster) internal view returns (uint256 h) {
        assembly ("memory-safe") {
            let size := extcodesize(roster)
            if gt(size, add(TRAILER_BYTES, ROW_BYTES)) {
                h := or(roster, shl(ROW0_SHIFT, sub(size, add(TRAILER_BYTES, ROW_BYTES))))
            }
        }
    }

    /// @notice A handle's roster address.
    /// @custom:solar-inline always
    function addressOf(uint256 h) internal pure returns (address) {
        return address(uint160(h));
    }

    /// @notice Rows in a roster (0 for a zero handle).
    function rowCount(uint256 h) internal view returns (uint256 n) {
        if (h == 0) {
            return 0;
        }
        assembly ("memory-safe") {
            extcodecopy(h, 0x00, add(shr(ROW0_SHIFT, h), ROW_BYTES), 32)
            n := shr(240, mload(0x00))
        }
    }

    /// @dev The code offset of row `row`'s first byte.
    /// @custom:solar-inline always
    function _rowAt(uint256 h, uint256 row) private pure returns (uint256) {
        unchecked {
            return (h >> ROW0_SHIFT) - row * ROW_BYTES;
        }
    }

    /// @notice Both STATIC words of a mon descriptor.
    function decode(uint256 h, uint256 d) internal view returns (uint256 s, uint256 m) {
        return (decodeS(h, d), decodeM(h, d));
    }

    /// @notice The STATIC_S word of a mon descriptor: one 32-byte copy.
    function decodeS(uint256 h, uint256 d) internal view returns (uint256 s) {
        assembly ("memory-safe") {
            let p := mload(0x40)
            // row start (row0 - row * ROW_BYTES) + facet * 32
            let off :=
                add(sub(shr(ROW0_SHIFT, h), mul(and(d, ROW_MASK), ROW_BYTES)), shl(5, and(shr(FACET_SHIFT, d), 0xF)))
            extcodecopy(h, p, off, 32)
            s := mload(p)
        }
    }

    /// @notice The STATIC_M word of a mon descriptor: the picked pool records in slot order (one
    ///         128-byte copy of the pool; an empty pick reads slot 15's KIND_EMPTY).
    function decodeM(uint256 h, uint256 d) internal view returns (uint256 m) {
        assembly ("memory-safe") {
            let p := mload(0x40)
            // row start + POOL_OFFSET
            let off := add(sub(shr(ROW0_SHIFT, h), mul(and(d, ROW_MASK), ROW_BYTES)), POOL_OFFSET)
            extcodecopy(h, p, off, 128)
            let picks := shr(PICKS_SHIFT, d)
            let q := and(picks, 0xF)
            m := and(shr(shl(6, and(q, 3)), mload(add(p, shl(5, shr(2, q))))), 0xFFFFFFFFFFFFFFFF)
            q := and(shr(4, picks), 0xF)
            m := or(m, shl(64, and(shr(shl(6, and(q, 3)), mload(add(p, shl(5, shr(2, q))))), 0xFFFFFFFFFFFFFFFF)))
            q := and(shr(8, picks), 0xF)
            m := or(m, shl(128, and(shr(shl(6, and(q, 3)), mload(add(p, shl(5, shr(2, q))))), 0xFFFFFFFFFFFFFFFF)))
            q := and(shr(12, picks), 0xF)
            m := or(m, shl(192, and(shr(shl(6, and(q, 3)), mload(add(p, shl(5, shr(2, q))))), 0xFFFFFFFFFFFFFFFF)))
        }
    }

    /// @notice A match word's sixteen STATIC words [p0 S x4 | p0 M x4 | p1 S x4 | p1 M x4].
    function decodeMatch(uint256 h, uint256 match_) internal view returns (uint256[16] memory w) {
        unchecked {
            for (uint256 l; l < 8; ++l) {
                uint256 at = ((l >> 2) << 3) | (l & 3);
                uint256 d = monAt(match_, l);
                w[at] = decodeS(h, d);
                w[at + 4] = decodeM(h, d);
            }
        }
    }

    /// @notice CORE at battle start: every lane at its row's base stamina, both sides to act (the
    ///         descriptor twin of FrameLib.initialCore).
    function initialCore(uint256 h, uint256 match_) internal view returns (uint256 c) {
        unchecked {
            c = FrameLib.FLAG_BOTH_ACT << FrameLib.FLAG_SHIFT;
            for (uint256 l; l < 8; ++l) {
                uint256 st = FrameLib.baseStaminaOf(decodeS(h, monAt(match_, l)));
                c |= st << (FrameLib.laneShift(l) + FrameLib.STAMINA_SHIFT);
            }
        }
    }

    /// @dev Pool record `slot` of `row`.
    function _record(uint256 h, uint256 row, uint256 slot) private view returns (uint256 r) {
        uint256 off = _rowAt(h, row) + POOL_OFFSET + ((slot >> 2) << 5);
        assembly ("memory-safe") {
            extcodecopy(h, 0x00, off, 32)
            r := and(shr(shl(6, and(slot, 3)), mload(0x00)), 0xFFFFFFFFFFFFFFFF)
        }
    }

    // =========================================================================================
    // Writers: validation and the registry's move-selection rule
    // =========================================================================================

    /// @notice Whether a mon descriptor names a row of roster `h`, a facet in range, and only non-empty
    ///         pool positions, none twice (empty picks are allowed).
    function isValidMon(uint256 h, uint256 d) internal view returns (bool) {
        unchecked {
            uint256 row = d & ROW_MASK;
            if (row >= rowCount(h) || d >> 32 != 0 || (d >> FACET_SHIFT) & 0xF > MAX_FACET) {
                return false;
            }
            uint256 seen;
            for (uint256 k; k < 4; ++k) {
                uint256 p = (d >> (PICKS_SHIFT + (k << 2))) & 0xF;
                if (p == PICK_EMPTY) {
                    continue;
                }
                if ((seen >> p) & 1 != 0 || _record(h, row, p) == 0) {
                    return false;
                }
                seen |= uint256(1) << p;
            }
            return true;
        }
    }

    /// @notice The picks a registry move-selection bitmap selects, with the registry's rule
    ///         (_resolveCatalogMoves): the selected non-empty pool positions in position order, at
    ///         most four; bitmap 0 = the first four non-empty positions. Positions 0-7 (the registry's
    ///         catalog lanes).
    function picksFromBitmap(uint256 h, uint256 row, uint256 bitmap) internal view returns (uint256 picks) {
        unchecked {
            uint256 lanes; // pool slots 0-7: one 64-byte copy
            uint256 off = _rowAt(h, row) + POOL_OFFSET;
            assembly ("memory-safe") {
                extcodecopy(h, 0x00, off, 0x40)
                lanes := mload(0x00)
            }
            uint256 hi;
            assembly ("memory-safe") {
                hi := mload(0x20)
            }
            uint256 n;
            for (uint256 l; l < 8 && n < 4; ++l) {
                if (bitmap != 0 && (bitmap >> l) & 1 == 0) {
                    continue;
                }
                if (((l < 4 ? lanes : hi) >> ((l & 3) << 6)) & FrameLib.REC_MASK != 0) {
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
