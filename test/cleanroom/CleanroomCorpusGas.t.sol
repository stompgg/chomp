// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import "../../src/Constants.sol";
import "../../src/Structs.sol";
import {console} from "forge-std/console.sol";
import {IEngineHook} from "../../src/IEngineHook.sol";
import {IRuleset} from "../../src/IRuleset.sol";
import {BattleOfferLib} from "../../src/matchmaker/BattleOfferLib.sol";
import {IRandomnessOracle} from "../../src/rng/IRandomnessOracle.sol";
import {GasMeasure} from "../abstract/GasMeasure.sol";
import {CleanroomReplayBase} from "./CleanroomReplayBase.sol";
import {ReplaySnapshot} from "./LegacyReplayBase.sol";
import {ReplayData} from "./ReplayData.sol";

/// @notice Gas over a corpus of games rather than one replay: CORPUS_GAMES seeded games (default 24),
///         each with random teams drawn from all 16 species (default move sets: the first four pool
///         moves, the catalog's selection) and legal random moves, generated on the legacy Engine
///         until game over (60-turn cap, then a forfeit). Each game is then measured in the PvE shape on
///         both engines: legacy start tx + one executeBatchedTurns tx on a recycled key, against the
///         clean-room stateless tx. Reports totals, per-game and per-turn averages, and the spread.
///         Default profile: `forge test --match-path test/cleanroom/CleanroomCorpusGas.t.sol -vv`.
contract CleanroomCorpusGasTest is CleanroomReplayBase, GasMeasure {
    uint256 constant MAX_TURNS = 60;
    uint256 lastMega;

    function setUp() public {
        _setUpLegacy();
        _setUpCleanroom();
        vm.warp(vm.getBlockTimestamp() + 1);
    }

    function _rand(uint256 seed, uint256 salt) internal pure returns (uint256) {
        return uint256(keccak256(abi.encode(seed, salt)));
    }

    function _tx(address from, address to, bytes memory cd) internal returns (uint256 g) {
        vm.cool(to);
        vm.cool(address(catalog));
        vm.cool(address(legacyRegistry));
        vm.cool(address(legacyMaker));
        vm.recordLogs();
        vm.prank(from);
        uint256 g0 = gasleft();
        (bool ok,) = to.call(cd);
        g = g0 - gasleft();
        require(ok, "measured tx reverted");
        lastMega = g + _megaEthExtra(cd, vm.getRecordedLogs());
        legacy.resetCallContext();
    }

    function _startCd() internal view returns (bytes memory) {
        (, bytes32 pairHash) = legacy.computeBattleKey(p0, p1);
        BattleOffer memory offer = BattleOffer({
            battle: Battle({
                p0: p0,
                p0TeamIndex: 0,
                p1: p1,
                p1TeamIndex: 0,
                p2: address(0),
                p2TeamIndex: 0,
                p3: address(0),
                p3TeamIndex: 0,
                teamRegistry: legacyRegistry,
                rngOracle: IRandomnessOracle(address(0)),
                ruleset: IRuleset(INLINE_STAMINA_REGEN_RULESET),
                moveManager: address(legacyMgr),
                matchmaker: legacyMaker,
                engineHooks: new IEngineHook[](0)
            }),
            pairHashNonce: legacy.pairHashNonces(pairHash),
            battleMode: BATTLE_MODE_SINGLES
        });
        bytes32 digest = legacyMaker.hashTypedData(BattleOfferLib.hashBattleOfferForSigning(offer, 0));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(P0_PK, digest);
        bytes[4] memory seatSigs;
        seatSigs[0] = abi.encodePacked(r, s, v);
        return abi.encodeCall(legacyMaker.startGame, (offer, 0, seatSigs));
    }

    /// @dev Random team of four species (repeats allowed) with their default move sets.
    function _team(uint256 seed, uint256 side, address player) internal {
        Mon[] memory legacyTeam = new Mon[](4);
        uint256[4] memory members;
        for (uint256 i; i < 4; i++) {
            uint256 monId = _rand(seed, 100 + side * 10 + i) % 16;
            (MonStats memory stats, uint256[] memory words, uint256[] memory abilities) = gachaReg.getMonData(monId);
            uint256[] memory moves = new uint256[](words.length < 4 ? words.length : 4);
            for (uint256 k; k < moves.length; k++) {
                moves[k] = words[k];
            }
            uint256 ability = abilities.length > 0 ? abilities[0] : 0;
            if (monId == ReplayData.EMBURSA_ID) {
                ability = ((ability >> 160) << 160) | uint256(uint160(ReplayData.MAINNET_TINDERCLAWS));
            }
            legacyTeam[i] = Mon({stats: stats, ability: ability, moves: moves});
            members[i] = _staticS(monId, stats);
        }
        legacyRegistry.setTeam(player, legacyTeam);
        catalog.setTeam(player, 0, members);
    }

    function _pick(uint256 r, ReplaySnapshot memory st, uint256 side, bool mustSwitch) internal pure returns (uint256) {
        uint256 roll = r % 100;
        if (mustSwitch || roll < 10) {
            uint256 target = (r >> 8) % 4;
            for (uint256 k; k < 4; k++) {
                uint256 t = (target + k) % 4;
                if (!st.ko[side * 4 + t] && (t != st.actives[side] || st.turnId == 0)) {
                    target = t;
                    break;
                }
            }
            return 125 | (target << 8);
        }
        if (roll < 20) {
            return 126;
        }
        return ((r >> 16) % 4) | (((r >> 24) % 4) << 8);
    }

    /// @dev Plays one game on legacy (one entry per call) and returns its wire entries.
    function _generate(uint256 seed) internal returns (uint256[] memory entries, bool finished) {
        bytes32 key = _legacyStart();
        uint256[] memory buf = new uint256[](MAX_TURNS);
        uint256 n;
        ReplaySnapshot memory st = _legacySnapshot(key);
        for (uint256 t; t < MAX_TURNS && st.winner == 2; t++) {
            uint256 r = _rand(seed, 1000 + t);
            bool turn0 = st.turnId == 0;
            uint256 m0 = _pick(r, st, 0, turn0 || st.flag == 0);
            uint256 m1 = _pick(r >> 128, st, 1, turn0 || st.flag == 1);
            uint256 entry = m0 | (uint256(uint104(r >> 40)) << 24) | (m1 << 128) | (uint256(uint104(r >> 144)) << 152);
            _legacyStep(key, entry);
            buf[n++] = entry;
            if (legacy.getBattleContext(key).winnerIndex != 2) {
                finished = true; // snapshot views read freed storage once the battle is over
                break;
            }
            st = _legacySnapshot(key);
        }
        if (!finished) {
            vm.prank(p0);
            legacy.forfeit(key);
        }
        entries = new uint256[](n);
        for (uint256 i; i < n; i++) {
            entries[i] = buf[i];
        }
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
            _team(seed, 0, p0);
            _team(seed, 1, p1);
            vm.warp(vm.getBlockTimestamp() + 1);
            (uint256[] memory e, bool finished) = _generate(seed);

            // Legacy: start + one batched tx on the recycled key (as the replay benchmark).
            (bytes32 key,) = legacy.computeBattleKey(p0, p1);
            uint256 ls = _tx(p1, address(legacyMaker), _startCd());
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
            finished;
            uint256 c = _tx(p0, address(cr), abi.encodeCall(cr.playCpuGameRaw, (cpu, 0, raw)));
            uint256 cMega = lastMega;

            lTotal += ls + lb;
            lTotalMega += lsMega + lbMega;
            cTotal += c;
            cTotalMega += cMega;
            turns += e.length;
            uint256 ratio = c * 10000 / (ls + lb);
            if (ratio < best) best = ratio;
            if (ratio > worst) worst = ratio;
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
        console.log("  reduction (bps)  std / mega         :", 10000 - cTotal * 10000 / lTotal, 10000 - cTotalMega * 10000 / lTotalMega);
        console.log("  clean-room / legacy per game (bps): best / worst", best, worst);
    }
}
