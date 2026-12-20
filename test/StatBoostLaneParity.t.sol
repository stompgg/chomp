// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import "../lib/forge-std/src/Test.sol";

import {MonStateIndexName, StatBoostType} from "../src/Enums.sol";
import {StatBoostToApply} from "../src/Structs.sol";
import {StatBoostLib} from "../src/lib/StatBoostLib.sol";
import {StatBoostReference} from "./abstract/StatBoostReference.sol";

/// @notice Parity of the Engine's stat-boost helpers against the array-form reference: the per-lane
///         fold vs the full recompute, and the calldata word packers vs the array packers.
contract StatBoostLaneParity is Test {
    function _referenceStats(bytes32[] memory words, uint32[5] memory baseStats)
        internal
        pure
        returns (uint32[5] memory)
    {
        uint32[5] memory numBoosts;
        uint256[5] memory accNum;
        for (uint256 i; i < words.length; ++i) {
            (,, uint8[5] memory bp, uint8[5] memory bc, bool[5] memory im) =
                StatBoostReference.unpackBoostData(words[i]);
            StatBoostReference.accumulateBoosts(baseStats, bp, bc, im, numBoosts, accNum);
        }
        return StatBoostReference.finalizeBoostedStats(baseStats, numBoosts, accNum);
    }

    /// boostPercent is a uint8, so a Divide can be handed anything up to 255. `DENOM - pct` would
    /// underflow and revert (wedging the battle mid-move), and a factor of 0 would zero the numerator
    /// into a state the (numerator, count) aggregation cannot represent. Both saturate.
    function test_divideSaturatesInsteadOfRevertingOrZeroing() public pure {
        assertEq(StatBoostLib.boostFactor(50, false), 50, "ordinary divide");
        assertEq(StatBoostLib.boostFactor(99, false), 1, "max representable reduction");
        assertEq(StatBoostLib.boostFactor(100, false), 1, "100% divide floors, not zeroes");
        assertEq(StatBoostLib.boostFactor(255, false), 1, "uint8 max divide floors, not underflows");
        assertEq(StatBoostLib.boostFactor(50, true), 150, "multiply unaffected");

        // End to end: a 255% Divide folds in and matches the full recompute.
        uint32[5] memory baseStats = [uint32(100), 100, 100, 100, 100];
        StatBoostToApply[] memory boosts = new StatBoostToApply[](1);
        boosts[0] = StatBoostToApply({stat: MonStateIndexName(2), boostPercent: 255, boostType: StatBoostType.Divide});
        bytes32[] memory words = new bytes32[](1);
        words[0] = StatBoostReference.packBoostData(uint168(1), true, boosts);

        uint32[5] memory ref = _referenceStats(words, baseStats);
        for (uint256 k; k < 5; ++k) {
            (uint256 num, uint256 total) = StatBoostLib.foldLane(baseStats[k], 0, words[0], k);
            assertEq(StatBoostLib.finalizeLane(num, total, baseStats[k]), ref[k], "extreme divide parity");
        }
    }

    function packFreshWord(address source, bool perm, StatBoostToApply[] calldata boosts) external pure returns (bytes32) {
        return StatBoostLib.packFreshWord(source, perm, boosts);
    }

    function mergeIntoWord(bytes32 word, StatBoostToApply[] calldata boosts) external pure returns (bytes32) {
        return StatBoostLib.mergeIntoWord(word, boosts);
    }

    function _mkBoosts(uint256 seed, uint256 n) internal pure returns (StatBoostToApply[] memory boosts) {
        boosts = new StatBoostToApply[](n);
        for (uint256 i; i < n; ++i) {
            uint256 s = uint256(keccak256(abi.encode(seed, "b", i)));
            boosts[i] = StatBoostToApply({
                stat: MonStateIndexName(uint8(2 + (s & 0xFF) % 5)),
                boostPercent: uint8(s >> 8),
                boostType: (s >> 16) & 1 == 0 ? StatBoostType.Multiply : StatBoostType.Divide
            });
        }
    }

    /// The per-lane fold must equal the full recompute for arbitrary source words, including stack
    /// counts and products that overflow (both wrap identically, then clamp).
    function testFuzz_laneFoldMatchesFullAggregate(bytes32 seed, uint8 nRaw, uint32 base) public pure {
        vm.assume(base != 0 && base <= uint32(type(int32).max));
        uint32[5] memory baseStats = [base, base, base, base, base];
        bytes32[] memory words = new bytes32[](nRaw % 16);
        for (uint256 i; i < words.length; ++i) {
            words[i] = keccak256(abi.encode(seed, i));
        }
        uint32[5] memory full = _referenceStats(words, baseStats);
        for (uint256 k; k < 5; ++k) {
            uint256 num = base;
            uint256 total;
            for (uint256 i; i < words.length; ++i) {
                (num, total) = StatBoostLib.foldLane(num, total, words[i], k);
            }
            assertEq(StatBoostLib.finalizeLane(num, total, base), full[k], "lane parity");
        }
    }

    function testFuzz_packFreshWordMatchesPackBoostData(address source, bool perm, uint256 seed, uint8 nRaw) public view {
        StatBoostToApply[] memory boosts = _mkBoosts(seed, nRaw % 8);
        uint168 key = uint168(uint160(source)) << 8;
        assertEq(this.packFreshWord(source, perm, boosts), StatBoostReference.packBoostData(key, perm, boosts));
    }

    function testFuzz_mergeIntoWordMatchesArrayMerge(bytes32 lanes, uint168 key, bool perm, uint256 seed, uint8 nRaw)
        public
        view
    {
        bytes32 word = StatBoostReference.packBoostData(key, perm, new StatBoostToApply[](0));
        word = word | (lanes & bytes32((uint256(1) << 80) - 1));
        StatBoostToApply[] memory boosts = _mkBoosts(seed, nRaw % 8);
        (,, uint8[5] memory p, uint8[5] memory c, bool[5] memory m) = StatBoostReference.unpackBoostData(word);
        (p, c, m) = StatBoostReference.mergeExistingAndNewBoosts(p, c, m, boosts);
        assertEq(this.mergeIntoWord(word, boosts), StatBoostReference.packBoostDataWithArrays(key, perm, p, c, m));
    }

    function test_laneMask() public pure {
        assertEq(StatBoostLib.laneMask(0), 0);
        assertEq(StatBoostLib.laneMask(1), 1);
        assertEq(StatBoostLib.laneMask(uint256(0x8000) << 64), 16);
        assertEq(StatBoostLib.laneMask((uint256(1) << 80) - 1), 31);
        assertEq(StatBoostLib.laneMask(uint256(1) << 80), 0, "header bits are not lanes");
    }
}
