// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import "../../src/Constants.sol";
import {IEngineHook} from "../../src/IEngineHook.sol";
import {CleanroomGasBase} from "./CleanroomGasBase.sol";
import {console} from "forge-std/console.sol";

/// @notice Gas over a corpus of games rather than one replay: CORPUS_GAMES seeded games (default 24),
///         each with random teams drawn from all 16 species (default move sets: the first four pool
///         moves, the catalog's selection) and legal random moves, generated on the legacy Engine
///         until game over (60-turn cap, then a forfeit). Each game is then measured in the PvE shape on
///         both engines: legacy start tx + one executeBatchedTurns tx on a recycled key, against the
///         clean-room stateless tx. Reports totals, per-game and per-turn averages, and the spread.
///         Default profile: `forge test --match-path test/cleanroom/CleanroomCorpusGas.t.sol -vv`.
contract CleanroomCorpusGasTest is CleanroomGasBase {
    function _cooled() internal view override returns (address[] memory) {
        return _set(address(catalog), address(legacyRegistry), address(legacyMaker));
    }

    function test_corpusGas() public {
        uint256 games = vm.envOr("CORPUS_GAMES", uint256(24));
        uint256 lTotal;
        uint256 cTotal;
        uint256 lTotalMega;
        uint256 cTotalMega;
        uint256 turns;
        uint256 best = type(uint256).max;
        uint256 worst;
        for (uint256 g; g < games; g++) {
            uint256 seed = _rand(0xC0FFEE, g);
            _randomTeam(seed, 0, p0);
            _randomTeam(seed, 1, p1);
            vm.warp(vm.getBlockTimestamp() + 1);
            (uint256[] memory e,) = _generateSingles(seed);

            // Legacy: start + one batched tx on the recycled key (as the replay benchmark).
            (bytes32 key,) = legacy.computeBattleKey(p0, p1);
            uint256 ls = _tx(
                p1, address(legacyMaker), _legacyStartCd(address(legacyMgr), new IEngineHook[](0), BATTLE_MODE_SINGLES)
            );
            uint256 lsMega = lastMega;
            uint256 lb = _tx(address(legacyMgr), address(legacy), abi.encodeCall(legacy.executeBatchedTurns, (key, e)));
            uint256 lbMega = lastMega;
            if (legacy.getBattleContext(key).winnerIndex == 2) {
                vm.prank(p0);
                legacy.forfeit(key);
            }

            // Clean room: one stateless tx. A trailing forfeit marker ends a game the entries leave
            // unfinished; a finished game stops before reaching it.
            bytes memory raw = abi.encodePacked(_rawEntries(e), uint8(0xFF), new bytes(18));
            uint256 c = _tx(p0, address(cr), abi.encodeCall(cr.playCpuGameRaw, (cpu, 0, raw)));
            uint256 cMega = lastMega;

            lTotal += ls + lb;
            lTotalMega += lsMega + lbMega;
            cTotal += c;
            cTotalMega += cMega;
            turns += e.length;
            uint256 ratio = c * 10000 / (ls + lb);
            if (ratio < best) {
                best = ratio;
            }
            if (ratio > worst) {
                worst = ratio;
            }
            if (vm.envOr("CORPUS_LOG", false)) {
                console.log("game / turns / legacy / clean-room", g, e.length);
                console.log("   ", ls + lb, c);
            }
        }
        console.log("=== Corpus: random teams over all 16 species, legal random moves ===");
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
