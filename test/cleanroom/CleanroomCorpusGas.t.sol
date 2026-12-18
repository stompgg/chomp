// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import "../../src/Constants.sol";
import {IEngineHook} from "../../src/IEngineHook.sol";
import {CleanroomGasBase} from "./CleanroomGasBase.sol";
import {PackedEncoder} from "./PackedEncoder.sol";
import {console} from "forge-std/console.sol";

/// @notice Gas over a corpus of games rather than one replay: CORPUS_GAMES seeded games (default 24),
///         each with random teams over all 16 species (species dealt from a shuffled deck so each gets an
///         equal share of team slots; each mon a random facet and four random pool moves in a random
///         order: _corpusGame) and legal random moves (status moves weighted up, unaffordable moves
///         skipped: _weightedSlot), generated on the legacy Engine
///         until game over (60-turn cap, then a forfeit). Each game is then measured in the PvE shape on
///         both engines: legacy start tx + one executeBatchedTurns tx on a recycled key, against the
///         clean-room stateless tx. Reports totals, per-game and per-turn averages, and the spread, and
///         checks both engines reach the same winner in every game and format.
///         Default profile: `forge test --match-path test/cleanroom/CleanroomCorpusGas.t.sol -vv`.
contract CleanroomCorpusGasTest is CleanroomGasBase {
    function _cooled() internal view override returns (address[] memory) {
        return _set(address(catalog), address(legacyRegistry), address(legacyMaker));
    }

    function test_corpusGas() public {
        _corpusGas("");
    }

    /// @notice The same measurement over the policy corpus: each side plays its strongest affordable
    ///         damaging move against the opponent's active on POLICY_PCT% of its turns (_bestSlot) and the
    ///         random mix otherwise. Same seeds and teams as test_corpusGas; the games differ.
    function test_corpusGasPolicy() public {
        policyPct = POLICY_PCT;
        _corpusGas(" [policy corpus]");
    }

    function _corpusGas(string memory label) internal {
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
            uint256 seed = _corpusGame(0xC0FFEE, g);
            vm.warp(vm.getBlockTimestamp() + 1);
            // Seeded salts (p1 salt 0) so legacy's keccak(p0Salt, p1Salt) equals the CPU shell's
            // keccak(p0Salt, 0): both engines play the same game. Random p1 salts made them diverge.
            saltSeed = uint64(_rand(seed, 0x5EED));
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
            assertEq(lastRet, legacy.getBattleContext(key).winnerIndex + 1, string.concat("game ", vm.toString(g), " winner"));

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
        saltSeed = 0;
        _logCoverage("singles CPU corpus (seeded salts)");
        console.log(string.concat("=== Corpus: random teams over all 16 species, legal random moves", label, " ==="));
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

    // ---------------------------------------------------------------------------------------------
    // Packed entries (PackedEntries) against the existing formats, on a seeded-salt corpus: turn t's
    // p0 salt is seed << 16 | (t + 1) and the CPU salt 0, so legacy, raw, seeded and packed all play
    // the same game (CleanroomPackedEntriesTest checks it). The corpus moves are the same generator's,
    // but the rng differs from test_corpusGas, so its games and numbers differ too.
    // ---------------------------------------------------------------------------------------------

    struct Line {
        uint256 std;
        uint256 mega;
        uint256 cdStd;
        uint256 cdMega;
        uint256 entryBytes;
    }

    function _add(Line memory l, uint256 g, uint256 m, bytes memory cd, uint256 entryBytes) internal pure {
        (uint256 cs, uint256 cm) = _cdCost(cd);
        l.std += g;
        l.mega += m;
        l.cdStd += cs;
        l.cdMega += cm;
        l.entryBytes += entryBytes;
    }

    /// @dev One CPU-shell format: total and per game (std / mega), calldata gas, the rest (execution,
    ///      intrinsic and logs), and entry bytes per turn x100.
    function _log(string memory name, Line memory l, uint256 games, uint256 turns) internal pure {
        console.log(name);
        console.log("    total std / mega                 :", l.std, l.mega);
        console.log("    per game std / mega              :", l.std / games, l.mega / games);
        console.log("    calldata per game std / mega     :", l.cdStd / games, l.cdMega / games);
        console.log("    non-calldata per game std        :", (l.std - l.cdStd) / games);
        console.log("    entry bytes per turn (x100)      :", l.entryBytes * 100 / turns);
    }

    /// @dev `raw` (19-byte entries) with each 13-byte salt replaced by a random one, priced as calldata
    ///      only: what a client sending random salts pays for the same game.
    function _randomSalts(bytes memory raw, uint256 seed) internal pure returns (bytes memory out) {
        out = bytes.concat(raw);
        for (uint256 i; i + 19 <= out.length; i += 19) {
            if (uint8(out[i]) == 0xFF) {
                break;
            }
            uint256 r = _rand(seed, i);
            for (uint256 k; k < 13; k++) {
                out[i + 3 + k] = bytes1(uint8(r >> (8 * k)));
            }
        }
    }

    function _logSaved(string memory name, Line memory a, Line memory b, uint256 games) internal pure {
        console.log(name);
        console.logInt((int256(a.std) - int256(b.std)) / int256(games));
        console.logInt((int256(a.mega) - int256(b.mega)) / int256(games));
    }

    function test_corpusGasPacked() public {
        uint256 games = vm.envOr("CORPUS_GAMES", uint256(24));
        Line memory leg;
        Line memory raw;
        Line memory seeded;
        Line memory fixedL;
        Line memory prefix;
        Line memory compact;
        uint256 turns;
        uint256 rawRandomCdStd;
        uint256 rawRandomCdMega;
        uint256 prefixNoPayloadBits;
        uint256 fixedBits;
        uint256 mark = _memMark(); // each game reuses the last one's memory
        for (uint256 g; g < games; g++) {
            _memRelease(mark);
            uint256 seed = _corpusGame(0xC0FFEE, g);
            vm.warp(vm.getBlockTimestamp() + 1);
            saltSeed = uint64(_rand(seed, 0x5EED));
            (uint256[] memory e,) = _generateSingles(seed);
            uint256[] memory ef = _withForfeit(e);
            turns += e.length;

            (bytes32 key,) = legacy.computeBattleKey(p0, p1);
            bytes memory cd = _legacyStartCd(address(legacyMgr), new IEngineHook[](0), BATTLE_MODE_SINGLES);
            uint256 ls = _tx(p1, address(legacyMaker), cd);
            uint256 lsMega = lastMega;
            bytes memory bcd = abi.encodeCall(legacy.executeBatchedTurns, (key, e));
            uint256 lb = _tx(address(legacyMgr), address(legacy), bcd);
            _add(leg, ls + lb, lsMega + lastMega, bytes.concat(cd, bcd), 32 * e.length);
            if (legacy.getBattleContext(key).winnerIndex == 2) {
                vm.prank(p0);
                legacy.forfeit(key);
            }
            uint256 w = legacy.getBattleContext(key).winnerIndex + 1;

            bytes memory rawB = abi.encodePacked(_rawEntries(e), uint8(0xFF), new bytes(18));
            cd = abi.encodeCall(cr.playCpuGameRaw, (cpu, 0, rawB));
            _add(raw, _tx(p0, address(cr), cd), lastMega, cd, rawB.length);
            assertEq(lastRet, w, "winner");
            {
                (uint256 a, uint256 b) = _cdCost(abi.encodeCall(cr.playCpuGameRaw, (cpu, 0, _randomSalts(rawB, seed))));
                (uint256 c, uint256 d) = _cdCost(cd);
                rawRandomCdStd += a - c;
                rawRandomCdMega += b - d;
            }

            bytes memory sB = PackedEncoder.singlesSeeded(ef);
            cd = abi.encodeCall(cr.playCpuGame, (cpu, 0, bytes16(uint128(saltSeed)), sB));
            _add(seeded, _tx(p0, address(cr), cd), lastMega, cd, sB.length);
            assertEq(lastRet, w, "winner");

            bytes memory fB = PackedEncoder.singlesFixed(saltSeed, ef);
            cd = abi.encodeCall(cr.playCpuGamePacked, (cpu, 0, fB));
            _add(fixedL, _tx(p0, address(cr), cd), lastMega, cd, fB.length);
            assertEq(lastRet, w, "winner");
            fixedBits += fB.length * 8 - 64;

            cd = abi.encodePacked(cr.playCpuGamePackedCompact.selector, cpu, uint32(0), fB);
            _add(compact, _tx(p0, address(cr), cd), lastMega, cd, fB.length);
            assertEq(lastRet, w, "winner");

            bytes memory pB = PackedEncoder.singlesPrefix(saltSeed, ef);
            cd = abi.encodeCall(cr.playCpuGamePackedPrefix, (cpu, 0, pB));
            _add(prefix, _tx(p0, address(cr), cd), lastMega, cd, pB.length);
            assertEq(lastRet, w, "winner");
            prefixNoPayloadBits += PackedEncoder.singlesPrefixBitsNoPayload(e);
        }
        saltSeed = 0;
        console.log("=== Corpus, seeded salts: packed CPU entries against the existing formats ===");
        console.log("  games / turns                        :", games, turns);
        _log("  legacy (start + executeBatchedTurns)", leg, games, turns);
        _log("  raw 19B entries (playCpuGameRaw)", raw, games, turns);
        console.log(
            "    with random 13B salts, per game std / mega:",
            (raw.std + rawRandomCdStd) / games,
            (raw.mega + rawRandomCdMega) / games
        );
        _log("  seeded 8B entries (playCpuGame)", seeded, games, turns);
        _log("  packed fixed 5-bit sides (playCpuGamePacked)", fixedL, games, turns);
        _log("  packed prefix codes (playCpuGamePackedPrefix)", prefix, games, turns);
        _log("  packed fixed, no ABI words (playCpuGamePackedCompact)", compact, games, turns);
        console.log(
            "  stream bits per turn x100: fixed / prefix with zero payloads",
            fixedBits * 100 / turns,
            prefixNoPayloadBits * 100 / turns
        );
        _logSaved("  packed fixed vs seeded, saved per game std / mega :", seeded, fixedL, games);
        _logSaved("  packed prefix vs seeded, saved per game std / mega:", seeded, prefix, games);
        _logSaved("  packed fixed vs raw, saved per game std / mega    :", raw, fixedL, games);
        _logSaved("  compact vs seeded, saved per game std / mega      :", seeded, compact, games);
    }
}
