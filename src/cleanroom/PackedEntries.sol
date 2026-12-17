// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

/// @title PackedEntries
/// @notice Bit-packed CPU turn entries for the stateless shells (prototype). A packed game is one
///         `bytes` argument:
///         `seed 8 bytes | bitstream`, the bitstream read MSB first, padded with 1 bits to a whole byte.
///         There is no per-turn salt: turn i (0-based entry index) takes
///         rng = keccak256(abi.encode((seed << 16) + i + 1, 0)): the seeded path's rng with salt i + 1, and
///         the legacy CPU rng keccak(p0Salt, 0) with p0Salt = seed << 16 | (i + 1) (80 bits, so the legacy
///         singles 104-bit and doubles 80-bit salts both carry it). Forced-switch turns take no rng.
///         (Past 65,535 turns the counter carries into the seed: harmless, the player picks the seed.)
///         Every turn carries every side (singles) or slot (doubles), so the encoder needs no game state.
///
///         A limb is the kernel's `move 8 | extraData 16 << 8`. Codes (MSB first):
///         - Singles fixed, 5 bits per side `ccc pp`: c 0-3 move c, 4 switch, 5 rest, each with extraData
///           pp; 6 forfeit (p0 concedes); 7 escape (24 raw bits follow the turn's two codes: move 8 |
///           extraData 16). A turn is both codes (10 bits), then p0's escape, then p1's.
///         - Singles prefix, per side: `0mm` move mm; `10tt` switch to tt; `110` rest; `1110mmpp` move mm
///           with extraData pp; `11110` forfeit; `11111` + 24 raw bits escape. p0's code then p1's.
///         - Doubles fixed, 7 bits per slot `ccc ss pp`, slots 0-3 in absolute order, then escapes in slot
///           order: c 0-3 move c, targetBits 1 << ss, payload pp; 4 switch, 5 rest, each with extraData
///           ss << 2 | pp; 6 move ss with no targetBits, payload pp; 7 escape (24 raw bits).
///         The stream ends when the next code does not fit in the remaining bits; 1-bit padding never
///         decodes as a code (an escape or forfeit prefix needs more bits than padding holds).
library PackedEntries {
    uint256 internal constant SEED_BYTES = 8;
    /// @dev Sentinel limb for a forfeit code (outside the 24-bit limb range).
    uint256 internal constant FORFEIT_LIMB = 1 << 24;

    error ShortPacked();

    /// @notice `packed`'s stream as absolute bit cursors (calldata byte offset * 8 + bit), and the salt
    ///         word of turn 0 (seed << 16 | 1; turn i's is that plus i).
    function cursors(bytes calldata p) internal pure returns (uint256 salt, uint256 cur, uint256 end) {
        if (p.length < SEED_BYTES) {
            revert ShortPacked();
        }
        assembly ("memory-safe") {
            salt := or(shl(16, shr(192, calldataload(p.offset))), 1)
            cur := shl(3, add(p.offset, 8))
            end := shl(3, add(p.offset, p.length))
        }
    }

    /// @notice The 64-bit seed (cursors checks the length).
    function seedOf(bytes calldata p) internal pure returns (uint256 seed) {
        assembly ("memory-safe") {
            seed := shr(192, calldataload(p.offset))
        }
    }

    /// @notice `k` bits (k <= 249) at absolute bit cursor `cur`, MSB first.
    /// @custom:solar-inline always
    function readAt(uint256 cur, uint256 k) internal pure returns (uint256 v) {
        assembly ("memory-safe") {
            v := shr(sub(256, k), shl(and(cur, 7), calldataload(shr(3, cur))))
        }
    }

    /// @notice keccak256(abi.encode(salt, 0)): the rng of the turn whose salt word is `salt`.
    /// @custom:solar-inline always
    function saltRng(uint256 salt) internal pure returns (uint256 r) {
        assembly ("memory-safe") {
            mstore(0, salt)
            mstore(0x20, 0)
            r := keccak256(0, 0x40)
        }
    }

    /// @notice A 24-bit escape (move 8 | extraData 16, big-endian) as a limb.
    /// @custom:solar-inline always
    function escapeLimb(uint256 e) internal pure returns (uint256) {
        unchecked {
            return (e >> 16) | ((e & 0xFFFF) << 8);
        }
    }

    /// @dev Move byte per code group, at byte 26 + group: groups 0-3 moves, 4 switch, 5 rest.
    uint256 internal constant FIXED_MOVES = 0x000102037D7E;

    /// @notice Both limbs of a singles fixed turn word `v` (p0 code 5 | p1 code 5). `special` is nonzero
    ///         when either code is a forfeit or an escape; the limbs are then meaningless.
    /// @custom:solar-inline always
    function fixedPair(uint256 v) internal pure returns (uint256 l0, uint256 l1, uint256 special) {
        assembly ("memory-safe") {
            let c0 := shr(5, v)
            let c1 := and(v, 31)
            special := or(gt(c0, 23), gt(c1, 23))
            l0 := or(byte(add(26, shr(2, c0)), FIXED_MOVES), shl(8, and(c0, 3)))
            l1 := or(byte(add(26, shr(2, c1)), FIXED_MOVES), shl(8, and(c1, 3)))
        }
    }

    // Prefix tables, indexed by the code's top 5 bits w5 (byte w5 of each word): the code length, the
    // move byte and the extraData of the short codes (w5 < 28: 0mm, 10tt, 110).
    uint256 internal constant PREFIX_LEN = 0x0303030303030303030303030303030304040404040404040303030300000000;
    uint256 internal constant PREFIX_MOVE = 0x000000000101010102020202030303037D7D7D7D7D7D7D7D7E7E7E7E00000000;
    uint256 internal constant PREFIX_EXTRA = 0x0000000000000000000000000000000000000101020203030000000000000000;

    /// @notice One singles prefix code at absolute bit cursor `cur`: its limb (FORFEIT_LIMB for a
    ///         forfeit) and bit length.
    /// @custom:solar-inline always
    function prefixSide(uint256 cur) internal pure returns (uint256 limb, uint256 len) {
        uint256 w = readAt(cur, 8);
        uint256 w5 = w >> 3;
        if (w5 >= 28) {
            return _prefixLong(cur, w);
        }
        assembly ("memory-safe") {
            len := byte(w5, PREFIX_LEN)
            limb := or(byte(w5, PREFIX_MOVE), shl(8, byte(w5, PREFIX_EXTRA)))
        }
    }

    function _prefixLong(uint256 cur, uint256 w) private pure returns (uint256 limb, uint256 len) {
        unchecked {
            if (w < 0xF0) {
                return (((w >> 2) & 3) | ((w & 3) << 8), 8); // 1110mmpp
            }
            if (w < 0xF8) {
                return (FORFEIT_LIMB, 5); // 11110
            }
            return (escapeLimb(readAt(cur + 5, 24)), 29); // 11111 + raw
        }
    }

    // Doubles limb bytes 0-2 (without the pp << 8 bits every code carries), indexed by the code's top
    // five bits `ccc ss` (byte (code >> 2) of each word).
    uint256 internal constant DOUBLES_B0 = 0x000000000101010102020202030303037D7D7D7D7E7E7E7E0001020300000000;
    uint256 internal constant DOUBLES_B1 = 0x000000000000000000000000000000000004080C0004080C0000000000000000;
    uint256 internal constant DOUBLES_B2 = 0x1020408010204080102040801020408000000000000000000000000000000000;

    /// @notice A doubles fixed 7-bit code (c != 7) as a limb.
    /// @custom:solar-inline always
    function doublesLimb(uint256 code) internal pure returns (uint256 limb) {
        assembly ("memory-safe") {
            let i := shr(2, code)
            limb := or(
                or(byte(i, DOUBLES_B0), shl(8, or(byte(i, DOUBLES_B1), and(code, 3)))),
                shl(16, byte(i, DOUBLES_B2))
            )
        }
    }

    /// @dev Bit 4 of each of four 7-bit groups: a code is an escape iff its bits 6, 5 and 4 are set.
    uint256 internal constant DOUBLES_ESCAPE_SEL = (1 << 4) | (1 << 11) | (1 << 18) | (1 << 25);

    /// @notice The four limbs of a doubles turn word `v` (four 7-bit codes, slot 0 first) as the kernel's
    ///         moves word; `special` is nonzero when any code is an escape (the word is then meaningless).
    /// @custom:solar-inline always
    function doublesMoves(uint256 v) internal pure returns (uint256 moves, uint256 special) {
        special = v & (v >> 1) & (v >> 2) & DOUBLES_ESCAPE_SEL;
        moves = doublesLimb(v >> 21) | (doublesLimb((v >> 14) & 0x7F) << 64) | (doublesLimb((v >> 7) & 0x7F) << 128)
            | (doublesLimb(v & 0x7F) << 192);
    }
}
