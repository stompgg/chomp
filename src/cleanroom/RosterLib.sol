// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {FrameLib} from "./FrameLib.sol";
import {TeamDescLib} from "./TeamDescLib.sol";

/// @title RosterLib
/// @notice Builds roster rows sections and roster code (TeamDescLib layout) off the hot path: at publish time, in scripts and
///         in tests. Holds the clean room's one copy of the facet fold, so every roster precomputes
///         its rows' facet variants the same way; test/cleanroom/TeamDescLib.t.sol checks it against
///         the registry's legacy fold (Facets._computeFacetDelta + _applyFacetToStats).
library RosterLib {
    error PoolTooLong();
    error TooManyRows();

    /// @notice A roster's rows section: per row (stored last row first) its STATIC_S word for facets
    ///         0-12 and its pool, then the 2-byte row count (TeamDescLib layout). Publish it after the
    ///         version's kit code (CleanroomCatalog.publishRoster).
    /// @param baseS Per row, the facet-0 STATIC_S word (stats, base stamina, types, mon id, ability).
    /// @param pools Per row, its move records in pool-position order (at most 15).
    function encode(uint256[] memory baseS, uint256[][] memory pools) internal pure returns (bytes memory data) {
        uint256 n = baseS.length;
        if (n > TeamDescLib.ROW_MASK + 1) {
            revert TooManyRows();
        }
        uint256 rowBytes = TeamDescLib.ROW_BYTES;
        data = new bytes(n * rowBytes + TeamDescLib.TRAILER_BYTES);
        for (uint256 r; r < n; ++r) {
            uint256 at;
            assembly ("memory-safe") {
                at := add(add(data, 0x20), mul(sub(sub(n, 1), r), rowBytes))
            }
            for (uint256 f; f < TeamDescLib.FACETS; ++f) {
                uint256 s = applyFacet(baseS[r], f);
                assembly ("memory-safe") {
                    mstore(add(at, shl(5, f)), s)
                }
            }
            uint256[] memory pool = pools[r];
            if (pool.length >= TeamDescLib.POOL_SLOTS) {
                revert PoolTooLong();
            }
            uint256[4] memory words;
            for (uint256 k; k < pool.length; ++k) {
                words[k >> 2] |= (pool[k] & FrameLib.REC_MASK) << ((k & 3) << 6);
            }
            words[3] |= FrameLib.KIND_EMPTY << 192; // slot 15: what an empty pick reads
            uint256 poolAt = at + TeamDescLib.POOL_OFFSET;
            for (uint256 w; w < 4; ++w) {
                uint256 v = words[w];
                assembly ("memory-safe") {
                    mstore(add(poolAt, shl(5, w)), v)
                }
            }
        }
        data[n * rowBytes] = bytes1(uint8(n >> 8));
        data[n * rowBytes + 1] = bytes1(uint8(n));
    }

    /// @notice A roster version's code: its kit code (a KitBundle runtime; hex"00" for a data-only
    ///         roster) then its rows section (encode).
    function code(bytes memory kitCode, bytes memory rows) internal pure returns (bytes memory) {
        if (kitCode.length == 0) {
            kitCode = hex"00";
        }
        return bytes.concat(kitCode, rows);
    }

    /// @notice Init code returning `runtime` as runtime code (up to 2^24 - 1 bytes).
    function initcode(bytes memory runtime) internal pure returns (bytes memory) {
        return abi.encodePacked(hex"62", uint24(runtime.length), hex"80600d6000396000f3", runtime);
    }

    /// @notice A base STATIC_S word with facet `facet` (0 none, 1-12) folded into its stats, as the
    ///         registry folds it: facet f boosts group (f-1)/3 and nerfs group (f-1)%3 (skipping the
    ///         boost group) by truncated percentages of the base stat. Groups: 0 HP, 1 attack + spAtk,
    ///         2 defense + spDef, 3 speed. Boost / cost: 5% / 5%, but a speed boost costs 10%.
    /// @dev Groups as field shifts: 0 HP (0), 1 (14, 38), 2 (26, 50), 3 speed (64); a one-field group's
    ///      second shift is 96, a zero span of STATIC_S. HP is 14 bits wide, every other stat 12. A
    ///      boost stays inside its field and a cost never underflows it, so deltas apply to the word.
    function applyFacet(uint256 s, uint256 facet) internal pure returns (uint256 r) {
        r = s;
        assembly ("memory-safe") {
            if facet {
                function delta(w, sh, pct) -> d {
                    d := shl(sh, div(mul(and(shr(sh, w), or(0xFFF, mul(iszero(sh), 0x3000))), pct), 100))
                }
                let idx := sub(facet, 1)
                let boost := div(idx, 3)
                let off := mod(idx, 3)
                let nerf := add(off, iszero(lt(off, boost)))
                let table := shl(192, 0x00600e261a324060)
                let b0 := byte(shl(1, boost), table)
                let b1 := byte(add(shl(1, boost), 1), table)
                let n0 := byte(shl(1, nerf), table)
                let n1 := byte(add(shl(1, nerf), 1), table)
                let cost := add(5, mul(5, eq(boost, 3)))
                r := add(r, add(delta(s, b0, 5), delta(s, b1, 5)))
                r := sub(r, add(delta(s, n0, cost), delta(s, n1, cost)))
            }
        }
    }
}
