// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {Cmd} from "../Cmd.sol";
import {FrameLib} from "../FrameLib.sol";

/// @title KitBase
/// @notice Base for a mon kit: one contract per mon holding its moves, ability and private effects
///         behind a local-id dispatcher (ARCHITECTURE.md 3.1-3.2). Reached only by the kernel's
///         STATICCALL with raw calldata [CALL word | 69 frame words]; returns [header | commands].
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
        assembly ("memory-safe") {
            let w := mload(o) // the struct's single member: a pointer to the uint256[8]
            let h := mload(w)
            let n := add(and(h, 7), 1)
            mstore(add(w, shl(5, n)), cmd)
            mstore(w, or(and(h, not(7)), n))
        }
    }

    /// @custom:solar-inline always
    function _orHeader(Out memory o, uint256 bits) private pure {
        assembly ("memory-safe") {
            let w := mload(o)
            mstore(w, or(mload(w), bits))
        }
    }

    /// @custom:solar-inline always
    function _setData(Out memory o, uint256 data) internal pure {
        _orHeader(o, Cmd.hdrNewData(data));
    }

    /// @custom:solar-inline always
    function _removeSelf(Out memory o) internal pure {
        _orHeader(o, Cmd.HDR_REMOVE);
    }

    /// @custom:solar-inline always
    function _setInflight(Out memory o, uint256 v) internal pure {
        _orHeader(o, Cmd.hdrInflightValue(v));
    }

    /// @custom:solar-inline always
    function _setContinuation(Out memory o, uint256 cont) internal pure {
        _orHeader(o, Cmd.hdrContinue(cont));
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
            v := calldataload(add(0x20, 2208))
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

    /// @custom:solar-inline always
    function _twoSlot() internal pure returns (bool) {
        unchecked {
            return (_w(FrameLib.W_P0) >> FrameLib.MODE_SHIFT) & 3 != 0;
        }
    }

    /// @notice Active mon of an absolute slot (EMPTY_SLOT when vacant).
    /// @custom:solar-inline always
    function _activeAt(uint256 slot) internal pure returns (uint256) {
        unchecked {
            return (_w(FrameLib.W_P1) >> (FrameLib.ACTIVES_SHIFT + (slot << 2))) & 0xF;
        }
    }

    /// @notice The absolute slot `mon` of `side` is active in, NO_SLOT when benched (legacy
    ///         TargetLib.slotOfMon). Singles only has slot side * 2.
    function _slotOfMon(uint256 side, uint256 mon) internal pure returns (uint256) {
        unchecked {
            uint256 s0 = side << 1;
            if (_activeAt(s0) == mon) {
                return s0;
            }
            if (_twoSlot() && _activeAt(s0 | 1) == mon) {
                return s0 | 1;
            }
            return FrameLib.NO_SLOT;
        }
    }

    /// @notice Whether an absolute slot has acted (or is acting) this turn.
    /// @custom:solar-inline always
    function _slotActed(uint256 slot) internal pure returns (bool) {
        unchecked {
            return (_w(FrameLib.W_MOVES) >> ((slot << 6) + FrameLib.ACTED_BIT)) & 1 != 0;
        }
    }

    /// @notice The defender slot. Singles: the opposing active. 2-slot: the chosen target (lowest
    ///         set bit of the CALL target bits), else the legacy mirrorOpposingSlot ruling for
    ///         untargeted "opposing active" effects (the mirror slot, then its partner; NO_SLOT when
    ///         the owner is benched or the opposing side is vacant).
    function _oppSlot(uint256 selfLane) internal pure returns (uint256) {
        unchecked {
            uint256 side = selfLane >> 2;
            if (!_twoSlot()) {
                return (1 - side) << 1;
            }
            uint256 c;
            assembly ("memory-safe") {
                c := calldataload(0)
            }
            uint256 bits = Cmd.callTargetBits(c);
            if (bits != 0) {
                if (bits & 1 != 0) return 0;
                if (bits & 2 != 0) return 1;
                if (bits & 4 != 0) return 2;
                return 3;
            }
            uint256 hook = Cmd.callHook(c);
            if (hook == Cmd.HOOK_MOVE || hook == Cmd.HOOK_MOVE_ORDER || hook == Cmd.HOOK_MOVE_STAMINA) {
                return FrameLib.NO_SLOT; // a move without a chosen slot targets nothing (lowestSlot)
            }
            uint256 own = _slotOfMon(side, selfLane & 3);
            if (own == FrameLib.NO_SLOT) {
                return FrameLib.NO_SLOT;
            }
            uint256 mirror = own ^ 2;
            if (_activeAt(mirror) != FrameLib.EMPTY_SLOT) {
                return mirror;
            }
            if (_activeAt(mirror ^ 1) != FrameLib.EMPTY_SLOT) {
                return mirror ^ 1;
            }
            return FrameLib.NO_SLOT;
        }
    }

    uint256 internal constant NO_LANE = 15;

    /// @notice The defender's lane (see _oppSlot); in 2-slot modes an unresolvable defender yields
    ///         NO_LANE, which callers must treat as "no target" (never put it in a command).
    function _oppLane(uint256 selfLane) internal pure returns (uint256) {
        unchecked {
            uint256 slot = _oppSlot(selfLane);
            if (slot == FrameLib.NO_SLOT) {
                return NO_LANE;
            }
            uint256 mon = _activeAt(slot);
            if (mon == FrameLib.EMPTY_SLOT) {
                return NO_LANE;
            }
            return ((slot >> 1) << 2) | mon;
        }
    }

    /// @custom:solar-inline always
    function _mech(uint256 kitId, uint256 localId) internal pure returns (uint256) {
        unchecked {
            return (kitId << 6) | localId;
        }
    }
}
