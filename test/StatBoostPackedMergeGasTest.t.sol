// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;
import {MonStateIndexName, StatBoostType} from "../src/Enums.sol";
import {StatBoostToApply} from "../src/Structs.sol";
import {StatBoostLib} from "../src/lib/StatBoostLib.sol";
import {Test} from "forge-std/Test.sol";
import {console} from "forge-std/console.sol";

contract BoostMergeAuditHarness {
    function legacy(bytes32 old, StatBoostToApply[] memory boosts) external pure returns (bytes32) {
        (bool perm, uint168 key, uint8[5] memory p, uint8[5] memory c, bool[5] memory m) =
            StatBoostLib.unpackBoostData(old);
        (p, c, m) = StatBoostLib.mergeExistingAndNewBoosts(p, c, m, boosts);
        return StatBoostLib.packBoostDataWithArrays(key, perm, p, c, m);
    }

    function aggregateAll(bytes32[] memory words, uint32[5] memory bases)
        external
        pure
        returns (uint32[5] memory result)
    {
        uint256 acc;
        bool ok = true;
        for (uint256 i; i < words.length && ok; ++i) {
            (acc, ok) = StatBoostLib.applyWordToAcc(acc, words[i], bases, true);
        }
        if (ok) {
            return StatBoostLib.finalizeAccStats(acc, bases);
        }
        uint32[5] memory counts;
        uint256[5] memory numerators;
        for (uint256 i; i < words.length; ++i) {
            (,, uint8[5] memory p, uint8[5] memory c, bool[5] memory m) = StatBoostLib.unpackBoostData(words[i]);
            StatBoostLib.accumulateBoosts(bases, p, c, m, counts, numerators);
        }
        return StatBoostLib.finalizeBoostedStats(bases, counts, numerators);
    }

    function aggregateLane(bytes32[] memory words, uint32 base, uint256 lane) external pure returns (uint32) {
        uint256 num = base;
        uint256 count;
        for (uint256 i; i < words.length; ++i) {
            (uint256 pct, uint256 n, bool mul) = StatBoostLib.laneAt(words[i], lane);
            if (n == 0) {
                continue;
            }
            unchecked {
                num *= StatBoostLib.boostFactor(pct, mul) ** n;
                count += n;
            }
        }
        if (count == 0) {
            return base;
        }
        uint256 raw = num / StatBoostLib.denomPower(count);
        if (raw > uint32(type(int32).max)) {
            return uint32(type(int32).max);
        }
        return raw == 0 ? 1 : uint32(raw);
    }

    function packed(bytes32 old, StatBoostToApply[] memory boosts) external pure returns (bytes32) {
        // Match legacy header canonicalization (nonzero permanence byte becomes 1).
        uint256 word = uint256(old) & ((uint256(1) << 248) - 1);
        if (uint256(old) >> 248 != 0) {
            word |= uint256(1) << 248;
        }
        for (uint256 i; i < boosts.length; ++i) {
            uint256 shift = StatBoostLib.monStateIndexToStatBoostIndex(boosts[i].stat) * 16;
            uint256 lane = (word >> shift) & 0xffff;
            if (lane >> 8 != 0) {
                if (((lane >> 1) & 127) < 127) {
                    lane += 2;
                }
            } else {
                lane = (uint256(boosts[i].boostPercent) << 8) | 2
                    | (boosts[i].boostType == StatBoostType.Multiply ? 1 : 0);
            }
            word = (word & ~(uint256(0xffff) << shift)) | (lane << shift);
        }
        return bytes32(word);
    }
}

/// @notice Isolated research prototypes. Engine and StatBoostLib do not use these implementations.
contract StatBoostPackedMergeGasTest is Test {
    BoostMergeAuditHarness h = new BoostMergeAuditHarness();

    function testFuzz_merge(bytes32 old, uint8 pct, uint8 stat, uint8 kind, uint8 repeats) public view {
        uint256 n = uint256(repeats) % 8;
        StatBoostToApply[] memory boosts = new StatBoostToApply[](n);
        for (uint256 i; i < n; ++i) {
            boosts[i] = StatBoostToApply(MonStateIndexName(2 + ((uint256(stat) + i) % 5)), pct, StatBoostType(kind % 2));
        }
        assertEq(h.legacy(old, boosts), h.packed(old, boosts));
    }

    function testFuzz_aggregateLane(bytes32 seed, uint32 base, uint8 rawLane, uint8 n) public view {
        uint256 lane = uint256(rawLane) % 5;
        bytes32[] memory words = new bytes32[](uint256(n) % 16);
        for (uint256 i; i < words.length; ++i) {
            words[i] = keccak256(abi.encode(seed, i));
        }
        uint32[5] memory bases = [base, base, base, base, base];
        uint32[5] memory all = h.aggregateAll(words, bases);
        assertEq(all[lane], h.aggregateLane(words, base, lane));
    }

    function test_laneGas() public view {
        bytes32[] memory words = new bytes32[](1);
        uint32[5] memory bases = [uint32(100), 100, 100, 100, 100];
        uint256[4] memory counts = [uint256(1), 4, 8, 32];
        for (uint256 i; i < counts.length; ++i) {
            words[0] = bytes32(uint256(10 << 8) | (counts[i] << 1) | 1);
            h.aggregateAll(words, bases);
            h.aggregateLane(words, 100, 0);
            uint256 g = gasleft();
            uint32[5] memory all = h.aggregateAll(words, bases);
            uint256 oldGas = g - gasleft();
            g = gasleft();
            uint32 lane = h.aggregateLane(words, 100, 0);
            uint256 newGas = g - gasleft();
            assertEq(all[0], lane);
            console.log("Stack count / all stats / one lane", counts[i], oldGas, newGas);
        }
    }

    function test_mergeGas() public view {
        StatBoostToApply[] memory boosts = new StatBoostToApply[](1);
        boosts[0] = StatBoostToApply(MonStateIndexName.Attack, 10, StatBoostType.Multiply);
        bytes32 old = bytes32((uint256(1) << 248) | (uint256(0x1234) << 80) | 0x0a03);
        h.legacy(old, boosts);
        h.packed(old, boosts);
        uint256 g = gasleft();
        bytes32 a = h.legacy(old, boosts);
        uint256 legacyGas = g - gasleft();
        g = gasleft();
        bytes32 b = h.packed(old, boosts);
        uint256 packedGas = g - gasleft();
        assertEq(a, b);
        console.log("Existing merge", legacyGas);
        console.log("Packed merge", packedGas);
    }
}
