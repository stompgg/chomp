// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {Cmd} from "../Cmd.sol";
import {FrameLib} from "../FrameLib.sol";

/// @title KitBase
/// @notice Base for a mon kit: one contract per mon holding its moves, ability and private effects
///         behind a local-id dispatcher (ARCHITECTURE.md 3.1-3.2). Reached only by the kernel's
///         STATICCALL with raw calldata [CALL word | 50 frame words]; returns [header | commands].
/// @dev Resolvers are pure functions of the frame. They never call the engine.
abstract contract KitBase {
    error UnknownMechanic(uint256 localId, uint256 hook);

    /// @dev Output buffer: out[0] header, out[1..7] commands.
    struct Out {
        uint256[8] w;
    }

    fallback() external {
        uint256 c;
        assembly ("memory-safe") {
            c := calldataload(0)
        }
        Out memory o = _resolve(c);
        uint256[8] memory w = o.w;
        assembly ("memory-safe") {
            return(w, shl(5, add(1, and(mload(w), 7))))
        }
    }

    /// @dev Implemented by each kit: dispatch on Cmd.callLocalId(c) and Cmd.callHook(c).
    function _resolve(uint256 c) internal view virtual returns (Out memory o);

    // ---- output helpers ----

    /// @custom:solar-inline always
    function _push(Out memory o, uint256 cmd) internal pure {
        unchecked {
            uint256 n = o.w[0] & 7;
            o.w[n + 1] = cmd;
            o.w[0] = (o.w[0] & ~uint256(7)) | (n + 1);
        }
    }

    /// @custom:solar-inline always
    function _setData(Out memory o, uint256 data) internal pure {
        unchecked {
            o.w[0] |= Cmd.hdrNewData(data);
        }
    }

    /// @custom:solar-inline always
    function _removeSelf(Out memory o) internal pure {
        unchecked {
            o.w[0] |= Cmd.HDR_REMOVE;
        }
    }

    /// @custom:solar-inline always
    function _setInflight(Out memory o, uint256 v) internal pure {
        unchecked {
            o.w[0] |= Cmd.hdrInflightValue(v);
        }
    }

    /// @custom:solar-inline always
    function _setContinuation(Out memory o, uint256 cont) internal pure {
        unchecked {
            o.w[0] |= Cmd.hdrContinue(cont);
        }
    }

    // ---- frame readers (calldata) ----

    /// @custom:solar-inline always
    function _w(uint256 i) internal pure returns (uint256 v) {
        unchecked {
            assembly ("memory-safe") {
                v := calldataload(add(0x20, shl(5, i)))
            }
        }
    }

    /// @custom:solar-inline always
    function _core() internal pure returns (uint256) {
        unchecked {
            return _w(FrameLib.W_CORE);
        }
    }

    /// @custom:solar-inline always
    function _lane(uint256 l) internal pure returns (uint256) {
        unchecked {
            return FrameLib.laneOf(_core(), l);
        }
    }

    /// @custom:solar-inline always
    function _active(uint256 side) internal pure returns (uint256) {
        unchecked {
            return FrameLib.activeOf(_w(FrameLib.W_P1), side);
        }
    }

    /// @custom:solar-inline always
    function _activeLane(uint256 side) internal pure returns (uint256) {
        unchecked {
            return (side << 2) | _active(side);
        }
    }

    /// @custom:solar-inline always
    function _rng() internal pure returns (uint256) {
        unchecked {
            return _w(FrameLib.W_RNG);
        }
    }

    /// @custom:solar-inline always
    function _staticS(uint256 l) internal pure returns (uint256) {
        unchecked {
            return _w(FrameLib.W_STATIC_S + l);
        }
    }

    /// @custom:solar-inline always
    function _moveLimb(uint256 slot) internal pure returns (uint256) {
        unchecked {
            return (_w(FrameLib.W_MOVES) >> (slot << 6)) & 0xFFFFFF;
        }
    }

    /// @dev The extra calldata word after the frame (the order word for OnComputeOrder hooks).
    function _extra() internal pure returns (uint256 v) {
        assembly ("memory-safe") {
            v := calldataload(add(0x20, 1952))
        }
    }

    /// @dev Returns `word` as the first output word (OnComputeOrder's transformed order).
    function _returnWord(Out memory o, uint256 word) internal pure {
        o.w[0] = (o.w[0] & ~uint256(7)) | 1;
        o.w[1] = word;
    }

    /// @dev (found, data) of the first live instance with this mechanic id and target in the target's
    ///      bucket. Same word-parallel match as the kernel's scan (id and target sit below bit 33 of a
    ///      lane; slots past the bucket's live length are tombstones with id 0).
    function _findEffect(uint256 id, uint256 target) internal pure returns (bool found, uint256 data) {
        uint256 b = FrameLib.bucketOf(target);
        uint256 n = FrameLib.bucketWordsOf(_w(FrameLib.W_P1), b);
        uint256 first = 0x20 + ((FrameLib.W_EFFECT + 3 * b) << 5);
        assembly ("memory-safe") {
            let ones := 0x0000000000000001000000000000000100000000000000010000000000000001
            let low := 0x7fffffffffffffff7fffffffffffffff7fffffffffffffff7fffffffffffffff
            let high := not(low)
            let mrep := mul(or(0xFFFF, shl(28, 0x1F)), ones)
            let wrep := mul(or(id, shl(28, target)), ones)
            for { let k := 0 } lt(k, n) { k := add(k, 1) } {
                let w := calldataload(add(first, shl(5, k)))
                let m := and(not(add(and(xor(w, wrep), mrep), low)), high)
                if m {
                    let bit := and(m, sub(0, m))
                    let lane := add(gt(bit, shl(63, 1)), add(gt(bit, shl(127, 1)), gt(bit, shl(191, 1))))
                    found := 1
                    data := and(shr(add(shl(6, lane), 34), w), 0x3FFFFFFF)
                    break
                }
            }
        }
    }

    /// @dev keccak256(abi.encode(a, b)) without allocating.
    function _hash2(uint256 a, uint256 b) internal pure returns (uint256 h) {
        assembly ("memory-safe") {
            mstore(0x00, a)
            mstore(0x20, b)
            h := keccak256(0x00, 0x40)
        }
    }

    /// @dev keccak256(abi.encode(a, b, c, d)) for four static words, without allocating.
    function _hash4(uint256 a, uint256 b, uint256 c, uint256 d) internal pure returns (uint256 h) {
        assembly ("memory-safe") {
            let p := mload(0x40)
            mstore(p, a)
            mstore(add(p, 0x20), b)
            mstore(add(p, 0x40), c)
            mstore(add(p, 0x60), d)
            h := keccak256(p, 0x80)
        }
    }

    /// @dev The opposing active's slot in singles (the implied target).
    /// @custom:solar-inline always
    function _oppSlot(uint256 selfLane) internal pure returns (uint256) {
        unchecked {
            return (1 - (selfLane >> 2)) << 1;
        }
    }

    /// @custom:solar-inline always
    function _oppLane(uint256 selfLane) internal pure returns (uint256) {
        unchecked {
            return _activeLane(1 - (selfLane >> 2));
        }
    }

    /// @custom:solar-inline always
    function _mech(uint256 kitId, uint256 localId) internal pure returns (uint256) {
        unchecked {
            return (kitId << 6) | localId;
        }
    }
}
