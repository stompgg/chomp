// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import "../../src/Constants.sol";
import {CleanroomDoublesBase} from "./CleanroomDoublesBase.sol";
import {console} from "forge-std/console.sol";

/// @notice Doubles twin of CleanroomCorpusGasTest: CORPUS_GAMES seeded doubles games (default 24) with
///         random teams drawn from all 16 species (default move sets) and legal random slot moves aimed
///         at live opposing slots, generated on the legacy Engine (80-turn cap, then a forfeit), then
///         measured in the PvE shape: legacy startBattleWithMode(DOUBLES) + one executeBatchedSlotTurns
///         on a recycled key, against the clean-room doubles shell's single stateless tx.
///         Default profile: `forge test --match-path test/cleanroom/CleanroomDoublesCorpusGas.t.sol -vv`.
contract CleanroomDoublesCorpusGasTest is CleanroomDoublesBase {
    function test_doublesCorpusGas() public {
        uint256 games = vm.envOr("CORPUS_GAMES", uint256(24));
        uint256 lTotal;
        uint256 cTotal;
        uint256 lTotalMega;
        uint256 cTotalMega;
        uint256 turns;
        uint256 best = type(uint256).max;
        uint256 worst;
        for (uint256 g; g < games; g++) {
            uint256 seed = _rand(0xD0B1E5, g);
            _randomTeam(seed, 0, p0);
            _randomTeam(seed, 1, p1);
            vm.warp(vm.getBlockTimestamp() + 1);
            (uint256[] memory e,) = _generateDoubles(seed, 1000);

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
        console.log("=== Doubles corpus: random teams over all 16 species, legal random slot moves ===");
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
}
