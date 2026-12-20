// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

/// @notice Byte-packed whole-game move streams. Side 1's salt is always 0, so it is not sent.
library MoveStreamLib {
    uint256 internal constant SINGLES_TURN_BYTES = 19;
    uint256 internal constant SLOT_TURN_BYTES = 25;

    /// @dev Turn i of a singles stream, [p0Move 1 | p0Extra 2 | p0Salt 13 | p1Move 1 | p1Extra 2], as an
    ///      engine turn entry: [p0Move 8 | p0Extra 16 | p0Salt 104 | p1Move 8 | p1Extra 16 | 0].
    function singlesEntry(bytes calldata moves, uint256 i) internal pure returns (uint256) {
        uint256 off = i * SINGLES_TURN_BYTES;
        uint256 word = uint256(uint152(bytes19(moves[off:off + SINGLES_TURN_BYTES])));
        return (word >> 144) | (((word >> 128) & 0xFFFF) << 8) | (((word >> 24) & type(uint104).max) << 24)
            | (((word >> 16) & 0xFF) << 128) | ((word & 0xFFFF) << 136);
    }

    /// @dev Turn i of a 2-slot stream as its side words: each slice is the big-endian tail of its word.
    function slotEntry(bytes calldata moves, uint256 i) internal pure returns (uint256 side0, uint256 side1) {
        uint256 off = i * SLOT_TURN_BYTES;
        side0 = uint256(uint152(bytes19(moves[off:off + 19])));
        side1 = uint256(uint48(bytes6(moves[off + 19:off + SLOT_TURN_BYTES])));
    }
}
