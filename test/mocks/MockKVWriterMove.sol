// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import "../../src/Constants.sol";
import "../../src/Enums.sol";

import {IEngine} from "../../src/IEngine.sol";

import {MockMove} from "./MockMove.sol";

/// @notice Test-only move that writes a single, caller-chosen (key, value) pair to globalKV.
/// @dev extraData layout (16 bits total): bits 0..9 = key (≤1023), bits 10..15 = value (≤63).
///      A 0-value input writes 1 by default so tests can quickly assert "something was written"
///      without encoding a non-zero value every time. Tests that need wider key/value ranges
///      should use a different mock.
contract MockKVWriterMove is MockMove(Type.None, MoveClass.Self, 0, DEFAULT_PRIORITY) {
    function move(
        IEngine engine,
        bytes32,
        uint256,
        uint256,
        uint256 targetBits,
        uint256 activesPacked,
        uint16 extraData,
        uint256
    ) external {
        uint64 key = uint64(extraData) & 0x3F; // 6 bits (12-bit payload budget)
        uint192 value = uint192(uint256(extraData) >> 6); // 6 bits
        if (value == 0) {
            value = 1;
        }
        engine.setGlobalKV(key, value);
    }
}
