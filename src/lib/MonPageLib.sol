// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

/// @notice The mon catalog published as one contract's code, so battles can read it without copying it to storage.
/// @dev Byte 0 is STOP, then one row per mon id: [stats word with a non-empty-lane mask in bits 248-255 | ability |
///      8 move lanes]. The catalog's stats fill the low 248 bits, in MonStats field order.
library MonPageLib {
    error MonPageDeployFailed();

    uint256 internal constant ROW_WORDS = 10;
    uint256 internal constant STATS = 0;
    uint256 internal constant ABILITY = 1;
    uint256 internal constant FIRST_LANE = 2;
    uint256 internal constant LANE_MASK_SHIFT = 248;

    function deploy(uint256[] memory rows) internal returns (address page) {
        uint256 size = rows.length * 32 + 1;
        if (size > type(uint16).max) {
            revert MonPageDeployFailed();
        }
        // The leading bytes return everything after them as the deployed code.
        bytes memory init = abi.encodePacked(hex"61", uint16(size), hex"80600a3d393df300", abi.encodePacked(rows));
        assembly ("memory-safe") {
            page := create(0, add(init, 32), mload(init))
        }
        if (page == address(0)) {
            revert MonPageDeployFailed();
        }
    }

    function word(address page, uint256 monId, uint256 index) internal view returns (uint256 value) {
        uint256 offset = 1 + (monId * ROW_WORDS + index) * 32;
        assembly ("memory-safe") {
            extcodecopy(page, 0, offset, 32)
            value := mload(0)
        }
    }

    /// @dev The ability of a roster entry's mon.
    function ability(address page, uint256 entry) internal view returns (uint256) {
        return word(page, entry & 0xFF, ABILITY);
    }

    /// @dev Battle move `slot` (0-3) of a roster entry's mon, 0 when empty.
    function move(address page, uint256 entry, uint256 slot) internal view returns (uint256) {
        uint256 lane = (entry >> (12 + (slot << 2))) & 0xF;
        return lane == 0xF ? 0 : word(page, entry & 0xFF, FIRST_LANE + lane);
    }
}
