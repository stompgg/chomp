// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {StatBoostType} from "../../src/Enums.sol";
import {StatBoostToApply} from "../../src/Structs.sol";
import {StatBoostLib} from "../../src/lib/StatBoostLib.sol";

/// @notice Array-form reference model of the Engine's stat-boost source words, moved out of
///         StatBoostLib once the Engine stopped calling it. It unpacks each word into 5-lane arrays,
///         merges and accumulates over those, and repacks — an independent implementation that the
///         parity fuzz tests (StatBoostLaneParity, StatBoostSequenceFuzz) hold the Engine's packed
///         word helpers (packFreshWord, mergeIntoWord, foldLane, finalizeLane) against.
///         Word layout: [8 bits isPerm | 168 bits key | 80 bits stat data], stat data = 5 lanes of
///         [8 boostPercent | 7 boostCount | 1 isMultiply].
library StatBoostReference {
    uint256 private constant PERM_FLAG_OFFSET = 248; // 256 - 8
    uint256 private constant KEY_OFFSET = 80;
    uint256 private constant KEY_MASK = (1 << 168) - 1;

    // Pack a fresh boost instance from the caller-supplied boosts.
    function packBoostData(uint168 key, bool perm, StatBoostToApply[] memory statBoostsToApply)
        internal
        pure
        returns (bytes32)
    {
        uint256 packed = perm ? (uint256(1) << PERM_FLAG_OFFSET) : 0;
        packed |= uint256(key) << KEY_OFFSET;
        for (uint256 i = 0; i < statBoostsToApply.length; i++) {
            uint256 statIndex = StatBoostLib.monStateIndexToStatBoostIndex(statBoostsToApply[i].stat);
            uint256 offset = statIndex * 16;
            bool isMul = statBoostsToApply[i].boostType == StatBoostType.Multiply;
            uint256 boostInstance = (uint256(statBoostsToApply[i].boostPercent) << 8) | (1 << 1) | (isMul ? 1 : 0);
            packed |= boostInstance << offset;
        }
        return bytes32(packed);
    }

    function unpackBoostData(bytes32 data)
        internal
        pure
        returns (
            bool perm,
            uint168 key,
            uint8[5] memory boostPercents,
            uint8[5] memory boostCounts,
            bool[5] memory isMul
        )
    {
        uint256 packed = uint256(data);
        perm = uint8(packed >> PERM_FLAG_OFFSET) != 0;
        key = uint168((packed >> KEY_OFFSET) & KEY_MASK);
        for (uint256 i = 0; i < 5; i++) {
            uint256 offset = i * 16;
            uint256 boostInstance = (packed >> offset) & 0xFFFF;
            boostPercents[i] = uint8(boostInstance >> 8);
            boostCounts[i] = uint8((boostInstance >> 1) & 0x7F);
            isMul[i] = (boostInstance & 0x1) == 1;
        }
    }

    function packBoostDataWithArrays(
        uint168 key,
        bool perm,
        uint8[5] memory boostPercents,
        uint8[5] memory boostCounts,
        bool[5] memory isMul
    ) internal pure returns (bytes32) {
        uint256 packed = perm ? (uint256(1) << PERM_FLAG_OFFSET) : 0;
        packed |= uint256(key) << KEY_OFFSET;
        for (uint256 i = 0; i < 5; i++) {
            uint256 offset = i * 16;
            uint256 boostInstance =
                (uint256(boostPercents[i]) << 8) | (uint256(boostCounts[i]) << 1) | (isMul[i] ? 1 : 0);
            packed |= boostInstance << offset;
        }
        return bytes32(packed);
    }

    // Accumulate boost contributions into running totals (modifies arrays in place). Multiplication
    // is unchecked: high stack counts wrap mod 2^256 instead of reverting; the apply step clamps the
    // final boosted stat to int32, so the wrap is observable as a weird stat value but never a revert.
    function accumulateBoosts(
        uint32[5] memory baseStats,
        uint8[5] memory boostPercents,
        uint8[5] memory boostCounts,
        bool[5] memory isMul,
        uint32[5] memory numBoostsPerStat,
        uint256[5] memory accumulatedNumeratorPerStat
    ) internal pure {
        for (uint256 k = 0; k < 5; k++) {
            if (boostCounts[k] == 0) {
                continue;
            }
            _accumulateOne(
                k, boostPercents[k], boostCounts[k], isMul[k], baseStats, numBoostsPerStat, accumulatedNumeratorPerStat
            );
        }
    }

    /// @dev Shared accumulation core for one stat lane (see accumulateBoosts for the unchecked
    ///      rationale).
    function _accumulateOne(
        uint256 k,
        uint256 boostPercent,
        uint256 boostCount,
        bool isMul,
        uint32[5] memory baseStats,
        uint32[5] memory numBoostsPerStat,
        uint256[5] memory accumulatedNumeratorPerStat
    ) private pure {
        // Seed off the boost COUNT, not the numerator (as foldLane does): an unchecked product can
        // wrap to 0, which is a zeroed stat, not an empty lane.
        uint256 existingStatValue = (numBoostsPerStat[k] == 0) ? baseStats[k] : accumulatedNumeratorPerStat[k];
        uint256 scalingFactor = StatBoostLib.boostFactor(boostPercent, isMul);
        unchecked {
            accumulatedNumeratorPerStat[k] = existingStatValue * (scalingFactor ** boostCount);
            numBoostsPerStat[k] += uint32(boostCount);
        }
    }

    // Compute final boosted stats from aggregated numerators, clamping each to [1, MAX_BOOSTED_STAT]
    // as finalizeLane does. Stats with no boosts fall back to baseStats.
    function finalizeBoostedStats(
        uint32[5] memory baseStats,
        uint32[5] memory numBoostsPerStat,
        uint256[5] memory accumulatedNumeratorPerStat
    ) internal pure returns (uint32[5] memory newBoostedStats) {
        for (uint256 i = 0; i < 5; i++) {
            if (numBoostsPerStat[i] > 0) {
                uint256 raw = accumulatedNumeratorPerStat[i] / StatBoostLib.denomPower(numBoostsPerStat[i]);
                if (raw > StatBoostLib.MAX_BOOSTED_STAT) {
                    newBoostedStats[i] = StatBoostLib.MAX_BOOSTED_STAT;
                } else if (raw == 0) {
                    newBoostedStats[i] = 1;
                } else {
                    newBoostedStats[i] = uint32(raw);
                }
            } else {
                newBoostedStats[i] = baseStats[i];
            }
        }
    }

    function mergeExistingAndNewBoosts(
        uint8[5] memory existingBoostPercents,
        uint8[5] memory existingBoostCounts,
        bool[5] memory existingIsMul,
        StatBoostToApply[] memory newBoostsToApply
    )
        internal
        pure
        returns (uint8[5] memory mergedBoostPercents, uint8[5] memory mergedBoostCounts, bool[5] memory mergedIsMul)
    {
        mergedBoostPercents = existingBoostPercents;
        mergedBoostCounts = existingBoostCounts;
        mergedIsMul = existingIsMul;
        for (uint256 i; i < newBoostsToApply.length; i++) {
            uint256 statIndex = StatBoostLib.monStateIndexToStatBoostIndex(newBoostsToApply[i].stat);
            if (existingBoostPercents[statIndex] != 0) {
                if (mergedBoostCounts[statIndex] < StatBoostLib.MAX_BOOST_COUNT_PER_INSTANCE) {
                    mergedBoostCounts[statIndex]++;
                }
            } else {
                mergedBoostPercents[statIndex] = newBoostsToApply[i].boostPercent;
                mergedBoostCounts[statIndex] = 1;
                mergedIsMul[statIndex] = newBoostsToApply[i].boostType == StatBoostType.Multiply;
            }
        }
    }
}
