// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {DEFAULT_CRIT_RATE, DEFAULT_VOL} from "../../Constants.sol";
import {Cmd} from "../Cmd.sol";
import {FrameLib} from "../FrameLib.sol";

/// @title KitBase
/// @notice Base for a mon kit: one abstract contract per mon holding its moves, ability and private
///         effects behind a local-id dispatcher (`_resolve<Mon>`; ARCHITECTURE.md 3.1-3.2). Kits are
///         composed into a roster version's bundle (KitBundle, generated), which overrides `_resolve`
///         to dispatch on the CALL word's kit id. Reached only by the kernel's STATICCALL to the
///         battle's roster with raw calldata [CALL word | 69 frame words]; returns [header | commands].
/// @dev Resolvers are pure functions of the frame. They never call the engine. Names a kit declares
///      share one namespace with every other kit in a bundle: keep private constants and helpers
///      distinct (prefix them with the mon where a generic name would collide).
abstract contract KitBase {
    error UnknownMechanic(uint256 localId, uint256 hook);

    /// @dev Output buffer: out[0] header, out[1..7] commands.
    struct Out {
        uint256[8] w;
    }

    /// @dev Payable only to drop the compiler's CALLVALUE check (15 gas a call): the kernel reaches a
    ///      bundle by STATICCALL, which carries no value.
    fallback() external payable {
        uint256 c;
        assembly ("memory-safe") {
            c := calldataload(0)
        }
        Out memory o;
        _resolve(c, o);
        uint256[8] memory w = o.w;
        assembly ("memory-safe") {
            return(w, shl(5, add(1, and(mload(w), 7))))
        }
    }

    /// @dev Implemented by the bundle: dispatch on Cmd.callKit(c) to a kit's `_resolve<Mon>(c, o)`, which
    ///      dispatches on Cmd.callLocalId(c) and Cmd.callHook(c) and writes its header and commands into
    ///      `o` (allocated once, here: a resolver allocates no output of its own).
    function _resolve(uint256 c, Out memory o) internal view virtual;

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

    /// @notice The move index an absolute slot submitted (SWITCH_MOVE_INDEX, NO_OP_MOVE_INDEX or a
    ///         regular move's 0-3).
    /// @custom:solar-inline always
    function _moveIndex(uint256 slot) internal pure returns (uint256) {
        unchecked {
            return _moveLimb(slot) & 0xFF;
        }
    }

    /// @notice A lane's max HP (0 when its STATIC_S word is not loaded; see PORTING.md).
    /// @custom:solar-inline always
    function _maxHp(uint256 l) internal pure returns (uint256) {
        unchecked {
            return FrameLib.maxHpOf(_staticS(l));
        }
    }

    /// @notice A lane's signed HP delta from max HP (overheal is positive).
    /// @custom:solar-inline always
    function _hpDelta(uint256 l) internal pure returns (int256) {
        unchecked {
            return FrameLib.hpDeltaOf(_lane(l));
        }
    }

    /// @notice Legacy getMonCurrentValue(Hp): max HP plus the signed delta, floored at 0 (a live mon's
    ///         is always positive).
    /// @custom:solar-inline always
    function _currentHp(uint256 l) internal pure returns (uint256) {
        unchecked {
            int256 cur = int256(_maxHp(l)) + _hpDelta(l);
            return cur > 0 ? uint256(cur) : 0;
        }
    }

    /// @notice The legacy heal cap: `amount`, lowered so `delta + heal` does not go above zero (an
    ///         overhealed mon gets a negative "heal" back to zero, as in the legacy contracts). Whether
    ///         a zero or negative result is still applied is the caller's legacy rule.
    /// @custom:solar-inline always
    function _capHeal(int256 delta, int256 amount) internal pure returns (int256) {
        unchecked {
            return delta + amount > 0 ? -delta : amount;
        }
    }

    /// @notice `_capHeal` over a lane's current HP delta.
    /// @custom:solar-inline always
    function _cappedHeal(uint256 l, int256 amount) internal pure returns (int256) {
        unchecked {
            return _capHeal(_hpDelta(l), amount);
        }
    }

    /// @notice A hook's prior result as a signed value (Cmd.callPrior: damage dealt, in-flight damage,
    ///         the value added).
    /// @custom:solar-inline always
    function _prior(uint256 c) internal pure returns (int256) {
        unchecked {
            return int32(uint32(Cmd.callPrior(c)));
        }
    }

    /// @dev The extra calldata word after the frame (the order word for OnComputeOrder hooks).
    function _extra() internal pure returns (uint256 v) {
        return _w(FrameLib.FRAME_WORDS); // calldata offset 32 + FrameLib.EXTRA_OFFSET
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
        uint256 key = FrameLib.INST_KEY_MASK;
        assembly ("memory-safe") {
            let ones := 0x0000000000000001000000000000000100000000000000010000000000000001
            let low := 0x7fffffffffffffff7fffffffffffffff7fffffffffffffff7fffffffffffffff
            let high := not(low)
            let mrep := mul(key, ones)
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

    /// @dev Whether the global bucket holds a live global instance of `id` whose data matches
    ///      `dataValue` under `dataMask` (for ids with one instance per caster, where _findEffect's first
    ///      match is not enough).
    function _hasGlobalWhere(uint256 id, uint256 dataMask, uint256 dataValue) internal pure returns (bool) {
        unchecked {
            uint256 n = FrameLib.bucketWordsOf(_w(FrameLib.W_P1), FrameLib.GLOBAL_BUCKET);
            uint256 want = id | (FrameLib.TARGET_GLOBAL << 28);
            for (uint256 k; k < n; ++k) {
                uint256 w = _w(FrameLib.W_EFFECT + 3 * FrameLib.GLOBAL_BUCKET + k);
                for (uint256 j; j < 4; ++j) {
                    uint256 inst = w >> (j << 6);
                    if (inst & FrameLib.INST_KEY_MASK == want && FrameLib.instData(inst) & dataMask == dataValue) {
                        return true;
                    }
                }
            }
            return false;
        }
    }

    // ---- rng hashes ----
    // Each reproduces a legacy `keccak256(abi.encode(...))` byte for byte. A string tag is dynamic:
    // after the static head words come its offset (the head size), its length and its bytes,
    // left-aligned and zero-padded to one word (every tag fits in 32 bytes). Pass the literal as
    // `tag` and its byte length as `len`.

    /// @dev keccak256(abi.encode(a)).
    /// @custom:solar-inline always
    function _hash1(uint256 a) internal pure returns (uint256 h) {
        assembly ("memory-safe") {
            mstore(0x00, a)
            h := keccak256(0x00, 0x20)
        }
    }

    /// @dev keccak256(abi.encode(a, b)).
    /// @custom:solar-inline always
    function _hash2(uint256 a, uint256 b) internal pure returns (uint256 h) {
        assembly ("memory-safe") {
            mstore(0x00, a)
            mstore(0x20, b)
            h := keccak256(0x00, 0x40)
        }
    }

    /// @dev keccak256(abi.encode(a, b, c)).
    /// @custom:solar-inline always
    function _hash3(uint256 a, uint256 b, uint256 c) internal pure returns (uint256 h) {
        assembly ("memory-safe") {
            let p := mload(0x40)
            mstore(p, a)
            mstore(add(p, 0x20), b)
            mstore(add(p, 0x40), c)
            h := keccak256(p, 0x60)
        }
    }

    /// @dev keccak256(abi.encode(a, b, c, d)).
    /// @custom:solar-inline always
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

    /// @dev keccak256(abi.encode(a, tag)) for a `len`-byte string tag.
    /// @custom:solar-inline always
    function _hashTag1(uint256 a, bytes32 tag, uint256 len) internal pure returns (uint256 h) {
        assembly ("memory-safe") {
            let p := mload(0x40)
            mstore(p, a)
            mstore(add(p, 0x20), 0x40)
            mstore(add(p, 0x40), len)
            mstore(add(p, 0x60), tag)
            h := keccak256(p, 0x80)
        }
    }

    /// @dev keccak256(abi.encode(a, b, tag)) for a `len`-byte string tag.
    /// @custom:solar-inline always
    function _hashTag2(uint256 a, uint256 b, bytes32 tag, uint256 len) internal pure returns (uint256 h) {
        assembly ("memory-safe") {
            let p := mload(0x40)
            mstore(p, a)
            mstore(add(p, 0x20), b)
            mstore(add(p, 0x40), 0x60)
            mstore(add(p, 0x60), len)
            mstore(add(p, 0x80), tag)
            h := keccak256(p, 0xa0)
        }
    }

    /// @dev keccak256(abi.encode(a, b, c, tag)) for a `len`-byte string tag.
    /// @custom:solar-inline always
    function _hashTag3(uint256 a, uint256 b, uint256 c, bytes32 tag, uint256 len) internal pure returns (uint256 h) {
        assembly ("memory-safe") {
            let p := mload(0x40)
            mstore(p, a)
            mstore(add(p, 0x20), b)
            mstore(add(p, 0x40), c)
            mstore(add(p, 0x60), 0x80)
            mstore(add(p, 0x80), len)
            mstore(add(p, 0xa0), tag)
            h := keccak256(p, 0xc0)
        }
    }

    /// @dev keccak256(abi.encode(a, b, c, d, tag)) for a `len`-byte string tag.
    /// @custom:solar-inline always
    function _hashTag4(uint256 a, uint256 b, uint256 c, uint256 d, bytes32 tag, uint256 len)
        internal
        pure
        returns (uint256 h)
    {
        assembly ("memory-safe") {
            let p := mload(0x40)
            mstore(p, a)
            mstore(add(p, 0x20), b)
            mstore(add(p, 0x40), c)
            mstore(add(p, 0x60), d)
            mstore(add(p, 0x80), 0xa0)
            mstore(add(p, 0xa0), len)
            mstore(add(p, 0xc0), tag)
            h := keccak256(p, 0xe0)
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
    ///         TargetLib.slotOfMon). An empty slot (singles' slot 1 for good) never matches.
    function _slotOfMon(uint256 side, uint256 mon) internal pure returns (uint256) {
        unchecked {
            uint256 s0 = side << 1;
            if (_activeAt(s0) == mon) {
                return s0;
            }
            if (_activeAt(s0 | 1) == mon) {
                return s0 | 1;
            }
            return FrameLib.NO_SLOT;
        }
    }

    /// @notice The absolute slot a lane's mon is active in, NO_SLOT when benched.
    /// @custom:solar-inline always
    function _ownSlot(uint256 l) internal pure returns (uint256) {
        unchecked {
            return _slotOfMon(l >> 2, l & 3);
        }
    }

    /// @notice The mon in an absolute slot's partner slot (EMPTY_SLOT when vacant, and always in
    ///         singles).
    /// @custom:solar-inline always
    function _allyAt(uint256 slot) internal pure returns (uint256) {
        unchecked {
            return _activeAt(slot ^ 1);
        }
    }

    /// @notice Legacy TargetLib.lowestSlot: the lowest absolute slot set in a 4-bit target mask (3 when
    ///         none of slots 0-2 is set).
    /// @custom:solar-inline always
    function _lowestSlot(uint256 bits) internal pure returns (uint256) {
        unchecked {
            if (bits & 1 != 0) {
                return 0;
            }
            if (bits & 2 != 0) {
                return 1;
            }
            if (bits & 4 != 0) {
                return 2;
            }
            return 3;
        }
    }

    /// @notice Legacy SwitchTargetLib.findRandomNonKOed over a side's four mons: walking from offset
    ///         keccak256(abi.encode(rng, side)), the first mon that is not `exclude`, not `ally` and not
    ///         KO'd. `found` is false when there is none.
    function _randomNonKo(uint256 side, uint256 exclude, uint256 ally) internal pure returns (uint256 mon, bool found) {
        unchecked {
            uint256 offset = _hash2(_rng(), side);
            for (uint256 i; i < 4; ++i) {
                mon = (i + offset) % 4;
                if (mon != exclude && mon != ally && !FrameLib.isKo(_lane((side << 2) | mon))) {
                    return (mon, true);
                }
            }
            return (0, false);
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
                return _lowestSlot(bits);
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

    // ---- attacks ----

    /// @notice The record's standard attack (legacy dispatchStandardAttack): its power, accuracy, type
    ///         and class, default volatility and crit rate, with an optional status rider.
    /// @custom:solar-inline always
    function _recAttack(uint256 self, uint256 slot, uint256 rec, uint256 effectId, uint256 chance)
        internal
        pure
        returns (uint256)
    {
        unchecked {
            return _recAttackCrit(self, slot, rec, DEFAULT_CRIT_RATE, effectId, chance);
        }
    }

    /// @notice `_recAttack` at a given crit rate.
    /// @custom:solar-inline always
    function _recAttackCrit(uint256 self, uint256 slot, uint256 rec, uint256 crit, uint256 effectId, uint256 chance)
        internal
        pure
        returns (uint256)
    {
        unchecked {
            return Cmd.attack(
                self,
                slot,
                FrameLib.recPower(rec),
                FrameLib.recAccuracy(rec),
                DEFAULT_VOL,
                FrameLib.recType(rec),
                FrameLib.recClass(rec),
                crit,
                effectId,
                chance
            );
        }
    }
}
