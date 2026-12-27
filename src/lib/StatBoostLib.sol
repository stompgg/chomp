// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {MonStateIndexName, StatBoostType} from "../Enums.sol";
import {StatBoostToApply} from "../Structs.sol";

/**
 * @notice Pure math + packing helpers for the Engine's inlined stat-boost system. This is the
 *         former StatBoosts effect contract's stateless core, lifted into a library so the Engine
 *         can apply boosts natively (no external call round-trips). The packed per-source data
 *         layout and multiplicative aggregation/clamp semantics are identical to the legacy effect.
 *
 *  Per-source packed boost data (bytes32):
 *  [8 bits isPerm | 160 bits source address | 8 unused | 80 bits stat data]
 *  stat data = 5 stats × 16 bits: [8 boostPercent | 7 boostCount | 1 isMultiply]
 *
 *  The legacy aggregated globalKV snapshot is gone: the Engine telescopes off the live monState
 *  stat deltas instead (it is the sole writer of those fields), so no separate snapshot is stored.
 */
library StatBoostLib {
    uint256 internal constant DENOM = 100;
    // Per-instance boost count is stored in a 7-bit field. Cap merge increments here so the packed
    // write can't bleed into the boostPercent field above it, and the in-memory uint8 can't revert.
    uint8 internal constant MAX_BOOST_COUNT_PER_INSTANCE = 127;
    // Apply-time clamp on the boosted stat: keeps the int32 cast safe and gives downstream damage
    // math headroom against uint32 overflow.
    uint32 internal constant MAX_BOOSTED_STAT = uint32(type(int32).max);

    uint256 private constant PERM_FLAG_OFFSET = 248; // 256 - 8
    uint256 private constant SOURCE_OFFSET = 88; // 80 bits of stat data, then 8 unused

    function isPerm(bytes32 data) internal pure returns (bool) {
        return uint8(uint256(data) >> PERM_FLAG_OFFSET) != 0;
    }

    /// @dev Lane k of a packed source word: (pct, count, isMul). count == 0 means "no boost".
    /// @custom:solar-inline always
    function laneAt(bytes32 data, uint256 k) internal pure returns (uint256 pct, uint256 cnt, bool mul) {
        uint256 inst = (uint256(data) >> (k * 16)) & 0xFFFF;
        pct = inst >> 8;
        cnt = (inst >> 1) & 0x7F;
        mul = (inst & 0x1) == 1;
    }

    /// @dev Stacks of a source word that raise a stat: the most on any one lane, as one use boosts several.
    function raisedStacks(bytes32 data) internal pure returns (uint256 stacks) {
        for (uint256 k; k < 5; ++k) {
            (, uint256 cnt, bool mul) = laneAt(data, k);
            if (mul && cnt > stacks) {
                stacks = cnt;
            }
        }
    }

    /// @dev Scaling factor for one boost application, as a numerator over DENOM. A Divide can never
    ///      drive this to 0: a reduction of DENOM% or more saturates at the smallest representable
    ///      factor rather than reverting (a revert here would wedge the battle — note
    ///      `DENOM - boostPercent` underflows for the uint8 range above 100). Every live move uses
    ///      15-50%, so this is defensive only.
    /// @custom:solar-inline always
    function boostFactor(uint256 boostPercent, bool isMul) internal pure returns (uint256) {
        if (isMul) {
            return DENOM + boostPercent;
        }
        return boostPercent >= DENOM ? 1 : DENOM - boostPercent;
    }

    // ---------------------------------------------------------------------------------------------
    // Per-lane aggregation. A stat's value depends only on its own lane across the sources, so a
    // change recomputes just the lanes it touched. The product is unchecked: a lane numerator that
    // overflows wraps, and finalizeLane clamps the result.
    // ---------------------------------------------------------------------------------------------

    /// @dev Bit k is set when the 16-bit stat lane k of `lanes` is nonzero.
    function laneMask(uint256 lanes) internal pure returns (uint256 mask) {
        for (uint256 k; k < 5; ++k) {
            if ((lanes >> (k * 16)) & 0xFFFF != 0) {
                mask |= 1 << k;
            }
        }
    }

    /// @dev Folds source `word`'s lane k into a running (numerator, count), seeded with (base, 0).
    /// @custom:solar-inline always
    function foldLane(uint256 num, uint256 total, bytes32 word, uint256 k) internal pure returns (uint256, uint256) {
        (uint256 pct, uint256 cnt, bool mul) = laneAt(word, k);
        if (cnt == 0) {
            return (num, total);
        }
        unchecked {
            return (num * (boostFactor(pct, mul) ** cnt), total + cnt);
        }
    }

    /// @dev Boosted stat for a folded lane: base when nothing boosts it, else clamped to [1, max].
    /// @custom:solar-inline always
    function finalizeLane(uint256 num, uint256 total, uint32 base) internal pure returns (uint32) {
        if (total == 0) {
            return base;
        }
        uint256 raw = num / denomPower(total);
        if (raw > MAX_BOOSTED_STAT) {
            return MAX_BOOSTED_STAT;
        }
        return raw == 0 ? 1 : uint32(raw);
    }

    /// @dev A source word from its 80 bits of stat data.
    function packWord(address source, bool perm, uint256 statData) internal pure returns (bytes32) {
        return bytes32(
            (perm ? (uint256(1) << PERM_FLAG_OFFSET) : 0) | (uint256(uint160(source)) << SOURCE_OFFSET)
                | uint256(uint80(statData))
        );
    }

    /// @dev Packs a fresh source word (count 1 per boosted lane) straight from calldata.
    function packFreshWord(address source, bool perm, StatBoostToApply[] calldata boosts)
        internal
        pure
        returns (bytes32)
    {
        uint256 packed;
        for (uint256 i; i < boosts.length; ++i) {
            uint256 boostInstance = (uint256(boosts[i].boostPercent) << 8) | 2
                | (boosts[i].boostType == StatBoostType.Multiply ? 1 : 0);
            packed |= boostInstance << (monStateIndexToStatBoostIndex(boosts[i].stat) * 16);
        }
        return packWord(source, perm, packed);
    }

    /// @dev Merges boosts into an existing source word in place: a boosted lane gains a stack, up to
    ///      the instance cap, and an unboosted lane takes the new boost.
    function mergeIntoWord(bytes32 word, StatBoostToApply[] calldata boosts) internal pure returns (bytes32) {
        uint256 packed = uint256(word);
        for (uint256 i; i < boosts.length; ++i) {
            uint256 shift = monStateIndexToStatBoostIndex(boosts[i].stat) * 16;
            uint256 lane = (packed >> shift) & 0xFFFF;
            if (lane >> 8 != 0) {
                if ((lane >> 1) & 0x7F < MAX_BOOST_COUNT_PER_INSTANCE) {
                    lane += 2;
                }
            } else {
                lane = (uint256(boosts[i].boostPercent) << 8) | 2
                    | (boosts[i].boostType == StatBoostType.Multiply ? 1 : 0);
            }
            packed = (packed & ~(uint256(0xFFFF) << shift)) | (lane << shift);
        }
        return bytes32(packed);
    }

    function unpackBoostHeader(bytes32 data) internal pure returns (bool perm, address source) {
        uint256 packed = uint256(data);
        perm = uint8(packed >> PERM_FLAG_OFFSET) != 0;
        source = address(uint160(packed >> SOURCE_OFFSET));
    }

    function denomPower(uint256 exp) internal pure returns (uint256) {
        if (exp == 0) {
            return 1;
        }
        if (exp == 1) {
            return 100;
        }
        if (exp == 2) {
            return 10000;
        }
        if (exp == 3) {
            return 1000000;
        }
        if (exp == 4) {
            return 100000000;
        }
        if (exp == 5) {
            return 10000000000;
        }
        if (exp == 6) {
            return 1000000000000;
        }
        if (exp == 7) {
            return 100000000000000;
        }
        // Fallback for larger exponents — unchecked so high total stack counts don't revert. 100 =
        // 2^2 * 25, so 100^exp wraps to 0 mod 2^256 once exp >= 128; substitute 1 so the apply-time
        // division can't divide by zero — the resulting raw value is garbage but the clamp contains it.
        unchecked {
            uint256 result = DENOM ** exp;
            return result == 0 ? 1 : result;
        }
    }

    // Attack(3)->0, Defense(4)->1, SpecialAttack(5)->2, SpecialDefense(6)->3, Speed(2)->4.
    // WARNING: assumes MonStateIndexName ordering Hp(0), Stamina(1), Speed(2), Attack(3)...
    function monStateIndexToStatBoostIndex(MonStateIndexName statIndex) internal pure returns (uint256) {
        uint256 idx = uint256(statIndex);
        if (idx == 2) {
            return 4; // Speed
        }
        return idx - 3;
    }

    function statBoostIndexToMonStateIndex(uint256 statBoostIndex) internal pure returns (MonStateIndexName) {
        if (statBoostIndex == 4) {
            return MonStateIndexName.Speed;
        }
        return MonStateIndexName(statBoostIndex + 3);
    }
}
