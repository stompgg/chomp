// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {MOVE_LANES_PER_MON} from "../Constants.sol";
import {Type} from "../Enums.sol";
import {MonStats} from "../Structs.sol";

/// @notice Calldata layouts of a self-play sub-game: the header word and the patch ops.
/// @dev Header: [rewards 160 | mode 8 | flags 8 | p0Size 8 | p1Size 8 | lateWords 16], low bits first. The
///      patch's last `lateWords` words are ops applied after the send-in instead of before it.
///      Op head: [op 8 | side 8 | lane 8 | payload 232], low bits first, followed by the op's extra words:
///        OP_SET_MON        + stats (MonStats' storage lanes), ability, 4 move words
///        OP_SET_STATE      payload [fields 8 | hpDelta 32 | staminaDelta 32]; fields is a STATE_* mask
///        OP_ADD_EFFECT     payload [effect 160], + extra data; side 2 = global
///        OP_CLEAR_STATUS
///        OP_ADD_STAT_BOOST payload [isPerm 8 | StatBoostLib stat data 80]
///        OP_SWAP_LANES     payload [other lane 8]
///      A lane a new mon takes, on either side, needs OP_SET_MON: mon words are never cleared.
library SubGameLib {
    error InvalidOp();

    uint256 internal constant FLAG_RESET = 0x1; // Start a new run
    uint256 internal constant FLAG_FINAL = 0x2; // Winning this sub-game finishes the run
    uint256 internal constant FLAG_REST_REGEN_ONLY = 0x4; // Round-end stamina belongs to a global effect

    uint256 internal constant OP_SET_MON = 1;
    uint256 internal constant OP_SET_STATE = 2;
    uint256 internal constant OP_ADD_EFFECT = 3;
    uint256 internal constant OP_CLEAR_STATUS = 4;
    uint256 internal constant OP_ADD_STAT_BOOST = 5;
    uint256 internal constant OP_SWAP_LANES = 6;

    uint256 internal constant STATE_HP = 0x1;
    uint256 internal constant STATE_STAMINA = 0x2;

    function rewardsOf(uint256 header) internal pure returns (address) {
        return address(uint160(header));
    }

    function modeOf(uint256 header) internal pure returns (uint8) {
        return uint8(header >> 160);
    }

    function hasFlag(uint256 header, uint256 flag) internal pure returns (bool) {
        return (header >> 168) & flag != 0;
    }

    function sizesOf(uint256 header) internal pure returns (uint256 p0Size, uint256 p1Size) {
        return (uint8(header >> 176), uint8(header >> 184));
    }

    /// @dev Index of the first late op in a patch of `length` words.
    function lateStart(uint256 header, uint256 length) internal pure returns (uint256) {
        return length - uint16(header >> 192);
    }

    /// @dev Number of words an op occupies, head included.
    function opWords(uint256 op) internal pure returns (uint256) {
        if (op == OP_SET_MON) {
            return 3 + MOVE_LANES_PER_MON;
        }
        if (op == OP_ADD_EFFECT) {
            return 2;
        }
        if (op == 0 || op > OP_SWAP_LANES) {
            revert InvalidOp();
        }
        return 1;
    }

    function decodeStats(uint256 word) internal pure returns (MonStats memory) {
        return MonStats({
            hp: uint32(word),
            stamina: uint32(word >> 32),
            speed: uint32(word >> 64),
            attack: uint32(word >> 96),
            defense: uint32(word >> 128),
            specialAttack: uint32(word >> 160),
            specialDefense: uint32(word >> 192),
            type1: Type(uint8(word >> 224)),
            type2: Type(uint8(word >> 232)),
            critBonus: uint8(word >> 240)
        });
    }
}
