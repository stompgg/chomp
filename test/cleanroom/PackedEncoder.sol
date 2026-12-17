// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

/// @notice Reference encoder for the packed CPU entry formats (src/cleanroom/PackedEntries.sol), from
///         legacy wire words. Singles words: p0 limb (move 8 | extra 16) in bits 0-23, p1 limb at 128; a
///         p0 move of 0xFF is the forfeit marker. Doubles pairs: per side [m0 8 | e0 16 | m1 8 | e1 16 | ..].
///         The off-chain client needs the same mapping; it keeps no game state.
library PackedEncoder {
    struct Writer {
        bytes buf;
        uint256 bits;
    }

    uint256 internal constant SWITCH = 125;
    uint256 internal constant REST = 126;

    function _writer(uint256 seed) private pure returns (Writer memory w) {
        w.buf = new bytes(8 + 4096);
        for (uint256 i; i < 8; i++) {
            w.buf[i] = bytes1(uint8(seed >> (56 - 8 * i)));
        }
        w.bits = 64;
    }

    function _put(Writer memory w, uint256 v, uint256 k) private pure {
        for (uint256 i; i < k; i++) {
            if ((v >> (k - 1 - i)) & 1 != 0) {
                uint256 b = w.bits + i;
                w.buf[b >> 3] = bytes1(uint8(w.buf[b >> 3]) | uint8(0x80 >> (b & 7)));
            }
        }
        w.bits += k;
    }

    /// @dev Pads with 1 bits to a whole byte and trims the buffer.
    function _finish(Writer memory w) private pure returns (bytes memory out) {
        uint256 pad = (8 - (w.bits & 7)) & 7;
        _put(w, (uint256(1) << pad) - 1, pad);
        out = w.buf;
        uint256 len = w.bits >> 3;
        assembly ("memory-safe") {
            mstore(out, len)
        }
    }

    /// @dev limb -> big-endian escape payload (move 8 | extra 16).
    function _raw(uint256 limb) private pure returns (uint256) {
        return ((limb & 0xFF) << 16) | ((limb >> 8) & 0xFFFF);
    }

    // ---- singles fixed: 5-bit side codes ----

    /// @return code The 5-bit code; `escape` when the 24 raw bits must follow.
    function fixedCode(uint256 limb) internal pure returns (uint256 code, bool escape) {
        uint256 m = limb & 0xFF;
        uint256 e = (limb >> 8) & 0xFFFF;
        if (e < 4) {
            if (m < 4) {
                return ((m << 2) | e, false);
            }
            if (m == SWITCH) {
                return ((4 << 2) | e, false);
            }
            if (m == REST) {
                return ((5 << 2) | e, false);
            }
        }
        return (7 << 2, true);
    }

    function singlesFixed(uint256 seed, uint256[] memory e) internal pure returns (bytes memory) {
        Writer memory w = _writer(seed);
        for (uint256 i; i < e.length; i++) {
            uint256 l0 = e[i] & 0xFFFFFF;
            uint256 l1 = (e[i] >> 128) & 0xFFFFFF;
            if (l0 & 0xFF == 0xFF) {
                _put(w, (6 << 7) | 31, 10); // forfeit, p1 filler
                break;
            }
            (uint256 c0, bool x0) = fixedCode(l0);
            (uint256 c1, bool x1) = fixedCode(l1);
            _put(w, (c0 << 5) | c1, 10);
            if (x0) {
                _put(w, _raw(l0), 24);
            }
            if (x1) {
                _put(w, _raw(l1), 24);
            }
        }
        return _finish(w);
    }

    // ---- singles prefix codes ----

    function _prefix(Writer memory w, uint256 limb) private pure {
        uint256 m = limb & 0xFF;
        uint256 e = (limb >> 8) & 0xFFFF;
        if (m < 4 && e == 0) {
            _put(w, m, 3); // 0mm
        } else if (m == SWITCH && e < 4) {
            _put(w, 8 | e, 4); // 10tt
        } else if (m == REST && e == 0) {
            _put(w, 6, 3); // 110
        } else if (m < 4 && e < 4) {
            _put(w, (14 << 4) | (m << 2) | e, 8); // 1110mmpp
        } else {
            _put(w, 31, 5); // 11111 + raw
            _put(w, _raw(limb), 24);
        }
    }

    function singlesPrefix(uint256 seed, uint256[] memory e) internal pure returns (bytes memory) {
        Writer memory w = _writer(seed);
        for (uint256 i; i < e.length; i++) {
            uint256 l0 = e[i] & 0xFFFFFF;
            if (l0 & 0xFF == 0xFF) {
                _put(w, 30, 5); // 11110 forfeit
                break;
            }
            _prefix(w, l0);
            _prefix(w, (e[i] >> 128) & 0xFFFFFF);
        }
        return _finish(w);
    }

    /// @notice Bits a singles prefix stream would take if every regular move's extraData were 0 (what a
    ///         client sends for a move that takes no input). Size estimate only: the game would differ.
    function singlesPrefixBitsNoPayload(uint256[] memory e) internal pure returns (uint256 bits) {
        for (uint256 i; i < e.length; i++) {
            for (uint256 s; s < 2; s++) {
                uint256 limb = (e[i] >> (s * 128)) & 0xFFFFFF;
                uint256 m = limb & 0xFF;
                uint256 x = (limb >> 8) & 0xFFFF;
                if (m < 4 && x < 4) {
                    bits += 3;
                } else if (m == SWITCH && x < 4) {
                    bits += 4;
                } else if (m == REST && x == 0) {
                    bits += 3;
                } else {
                    bits += 29;
                }
            }
        }
    }

    // ---- doubles fixed: 7-bit slot codes ----

    function doublesCode(uint256 limb) internal pure returns (uint256 code, bool escape) {
        uint256 m = limb & 0xFF;
        uint256 e = (limb >> 8) & 0xFFFF;
        uint256 nib = e >> 12;
        uint256 pay = e & 0xFFF;
        if (m < 4 && pay < 4) {
            if (nib == 0) {
                return ((6 << 4) | (m << 2) | pay, false);
            }
            for (uint256 ss; ss < 4; ss++) {
                if (nib == 1 << ss) {
                    return ((m << 4) | (ss << 2) | pay, false);
                }
            }
        }
        if (m == SWITCH && e < 16) {
            return ((4 << 4) | e, false);
        }
        if (m == REST && e < 16) {
            return ((5 << 4) | e, false);
        }
        return (7 << 4, true);
    }

    function doubles(uint256 seed, uint256[] memory pairs) internal pure returns (bytes memory) {
        Writer memory w = _writer(seed);
        for (uint256 i; i + 1 < pairs.length; i += 2) {
            uint256[4] memory limbs = [
                pairs[i] & 0xFFFFFF,
                (pairs[i] >> 24) & 0xFFFFFF,
                pairs[i + 1] & 0xFFFFFF,
                (pairs[i + 1] >> 24) & 0xFFFFFF
            ];
            uint256 codes;
            bool[4] memory x;
            for (uint256 s; s < 4; s++) {
                (uint256 c, bool esc) = doublesCode(limbs[s]);
                codes = (codes << 7) | c;
                x[s] = esc;
            }
            _put(w, codes, 28);
            for (uint256 s; s < 4; s++) {
                if (x[s]) {
                    _put(w, _raw(limbs[s]), 24);
                }
            }
        }
        return _finish(w);
    }

    // ---- the existing seeded 8-byte format with salts 1, 2, 3, ... ----

    function singlesSeeded(uint256[] memory e) internal pure returns (bytes memory out) {
        for (uint256 i; i < e.length; i++) {
            uint256 w = e[i];
            out = abi.encodePacked(out, uint8(w), uint16(w >> 8), uint16(i + 1), uint8(w >> 128), uint16(w >> 136));
        }
    }
}
