// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import "../../src/Constants.sol";
import {CleanroomDoublesBase} from "./CleanroomDoublesBase.sol";
import {PackedEncoder} from "./PackedEncoder.sol";
import {console} from "forge-std/console.sol";

/// @notice Doubles twin of CleanroomCorpusGasTest: CORPUS_GAMES seeded doubles games (default 24) with
///         random teams drawn from all 16 species (random facets and pool moves) and legal random slot moves aimed
///         at live opposing slots, generated on the legacy Engine (80-turn cap, then a forfeit), then
///         measured in the PvE shape: legacy startBattleWithMode(DOUBLES) + one executeBatchedSlotTurns
///         on a recycled key, against the clean-room doubles shell's single stateless tx. Checks both
///         engines reach the same winner in every finished game.
///         Default profile: `forge test --match-path test/cleanroom/CleanroomDoublesCorpusGas.t.sol -vv`.
contract CleanroomDoublesCorpusGasTest is CleanroomDoublesBase {
    function test_doublesCorpusGas() public {
        _doublesCorpusGas("");
    }

    /// @notice The policy corpus (see CleanroomCorpusGasTest.test_corpusGasPolicy), doubles: each acting slot
    ///         plays its strongest affordable damaging move at a live opposing slot on POLICY_PCT% of turns.
    function test_doublesCorpusGasPolicy() public {
        policyPct = POLICY_PCT;
        _doublesCorpusGas(" [policy corpus]");
    }

    function _doublesCorpusGas(string memory label) internal {
        uint256 games = vm.envOr("CORPUS_GAMES", uint256(24));
        uint256 lTotal;
        uint256 cTotal;
        uint256 lTotalMega;
        uint256 cTotalMega;
        uint256 turns;
        uint256 best = type(uint256).max;
        uint256 worst;
        uint256 mark = _memMark(); // each game reuses the last one's memory
        for (uint256 g; g < games; g++) {
            _memRelease(mark);
            uint256 seed = _corpusGame(0xD0B1E5, g);
            vm.warp(vm.getBlockTimestamp() + 1);
            (uint256[] memory e, bool finished) = _generateDoubles(seed, 1000);

            (bytes32 key,) = legacy.computeBattleKey(p0, p1);
            uint256 ls = _tx(
                address(this),
                address(legacy),
                abi.encodeCall(legacy.startBattleWithMode, (_doublesBattle(), BATTLE_MODE_DOUBLES))
            );
            uint256 lsMega = lastMega;
            uint256 lb = _tx(address(this), address(legacy), abi.encodeCall(legacy.executeBatchedSlotTurns, (key, e)));
            uint256 lbMega = lastMega;
            if (legacy.getBattleContext(key).winnerIndex == 2) {
                vm.prank(p0);
                legacy.forfeit(key);
            }

            uint256 c = _tx(p0, address(dce), abi.encodeCall(dce.playDoublesRaw, (cpu, 0, e)));
            uint256 cMega = lastMega;
            // A game capped at DOUBLES_MAX_TURNS ends unfinished on the clean room (no forfeit marker).
            assertEq(
                lastRet,
                finished ? legacy.getBattleContext(key).winnerIndex + 1 : 0,
                string.concat("game ", vm.toString(g), " winner")
            );

            lTotal += ls + lb;
            lTotalMega += lsMega + lbMega;
            cTotal += c;
            cTotalMega += cMega;
            turns += e.length / 2;
            uint256 ratio = c * 10000 / (ls + lb);
            if (ratio < best) {
                best = ratio;
            }
            if (ratio > worst) {
                worst = ratio;
            }
            if (vm.envOr("CORPUS_LOG", false)) {
                console.log("game / turns", g, e.length / 2);
                console.log("   legacy / clean-room", ls + lb, c);
            }
        }
        _logCoverage("doubles CPU corpus (random salts)");
        console.log(string.concat("=== Doubles corpus: random teams over all 16 species, legal random slot moves", label, " ==="));
        console.log("  games / turns                       :", games, turns);
        console.log("  legacy total     std / mega         :", lTotal, lTotalMega);
        console.log("  clean-room total std / mega         :", cTotal, cTotalMega);
        console.log("  per game  legacy / clean-room std   :", lTotal / games, cTotal / games);
        console.log("  per turn  legacy / clean-room std   :", lTotal / turns, cTotal / turns);
        console.log(
            "  reduction (bps)  std / mega         :",
            10000 - cTotal * 10000 / lTotal,
            10000 - cTotalMega * 10000 / lTotalMega
        );
        console.log("  clean-room / legacy per game (bps): best / worst", best, worst);
    }

    /// @dev Packed entries (PackedEntries) against the raw wire pairs, on a seeded-salt corpus: turn t's
    ///      side-0 salt is seed << 16 | (t + 1) and side 1's is 0, so legacy, raw and packed play the
    ///      same game (CleanroomPackedEntriesTest checks it). Its games differ from test_doublesCorpusGas.
    function test_doublesCorpusGasPacked() public {
        uint256 games = vm.envOr("CORPUS_GAMES", uint256(24));
        uint256[2] memory leg;
        uint256[2] memory raw;
        uint256[2] memory packed;
        uint256[2] memory rawCd;
        uint256[2] memory packedCd;
        uint256[2] memory randomSaltExtra;
        uint256 turns;
        uint256 packedBytes;
        uint256 mark = _memMark(); // each game reuses the last one's memory
        for (uint256 g; g < games; g++) {
            _memRelease(mark);
            uint256 seed = _corpusGame(0xD0B1E5, g);
            vm.warp(vm.getBlockTimestamp() + 1);
            saltSeed = uint64(_rand(seed, 0x5EED));
            (uint256[] memory e, bool finished) = _generateDoubles(seed, 1000);
            turns += e.length / 2;

            (bytes32 key,) = legacy.computeBattleKey(p0, p1);
            leg[
                0
            ] += _tx(
                address(this),
                address(legacy),
                abi.encodeCall(legacy.startBattleWithMode, (_doublesBattle(), BATTLE_MODE_DOUBLES))
            );
            leg[1] += lastMega;
            leg[0] += _tx(address(this), address(legacy), abi.encodeCall(legacy.executeBatchedSlotTurns, (key, e)));
            leg[1] += lastMega;
            if (legacy.getBattleContext(key).winnerIndex == 2) {
                vm.prank(p0);
                legacy.forfeit(key);
            }

            bytes memory cd = abi.encodeCall(dce.playDoublesRaw, (cpu, 0, e));
            raw[0] += _tx(p0, address(dce), cd);
            raw[1] += lastMega;
            uint256 w = finished ? legacy.getBattleContext(key).winnerIndex + 1 : 0;
            assertEq(lastRet, w, "raw winner");
            {
                (uint256 a, uint256 b) = _cdCost(cd);
                rawCd[0] += a;
                rawCd[1] += b;
                // The same pairs with random 80-bit salts on both sides, priced as calldata only.
                uint256[] memory er = new uint256[](e.length);
                for (uint256 i; i < e.length; i++) {
                    er[i] = (e[i] & ((uint256(1) << 48) - 1)) | (uint256(uint80(_rand(seed, i))) << 48);
                }
                (uint256 c, uint256 d) = _cdCost(abi.encodeCall(dce.playDoublesRaw, (cpu, 0, er)));
                randomSaltExtra[0] += c - a;
                randomSaltExtra[1] += d - b;
            }

            bytes memory pB = PackedEncoder.doubles(saltSeed, e);
            packedBytes += pB.length;
            cd = abi.encodeCall(dce.playDoublesPacked, (cpu, 0, pB));
            packed[0] += _tx(p0, address(dce), cd);
            packed[1] += lastMega;
            assertEq(lastRet, w, "packed winner");
            (uint256 ps, uint256 pm) = _cdCost(cd);
            packedCd[0] += ps;
            packedCd[1] += pm;
        }
        saltSeed = 0;
        console.log("=== Doubles corpus, seeded salts: packed entries against raw wire pairs ===");
        console.log("  games / turns                          :", games, turns);
        console.log("  legacy total std / mega                :", leg[0], leg[1]);
        console.log("  raw pairs total std / mega             :", raw[0], raw[1]);
        console.log("  raw pairs per game std / mega          :", raw[0] / games, raw[1] / games);
        console.log("    calldata per game std / mega         :", rawCd[0] / games, rawCd[1] / games);
        console.log(
            "    with random salts, per game std / mega:",
            (raw[0] + randomSaltExtra[0]) / games,
            (raw[1] + randomSaltExtra[1]) / games
        );
        console.log("  packed total std / mega                :", packed[0], packed[1]);
        console.log("  packed per game std / mega             :", packed[0] / games, packed[1] / games);
        console.log("    calldata per game std / mega         :", packedCd[0] / games, packedCd[1] / games);
        console.log("  entry bytes per turn x100: raw / packed:", 6400, (packedBytes - 8 * games) * 100 / turns);
        console.log("  packed vs raw, saved per game std / mega:");
        console.logInt((int256(raw[0]) - int256(packed[0])) / int256(games));
        console.logInt((int256(raw[1]) - int256(packed[1])) / int256(games));
        console.log("  packed vs raw with random salts, saved per game std / mega:");
        console.logInt((int256(raw[0] + randomSaltExtra[0]) - int256(packed[0])) / int256(games));
        console.logInt((int256(raw[1] + randomSaltExtra[1]) - int256(packed[1])) / int256(games));
    }
}
