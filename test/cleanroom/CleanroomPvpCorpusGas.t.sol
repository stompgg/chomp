// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import "../../src/Constants.sol";
import {IEngineHook} from "../../src/IEngineHook.sol";
import {CleanroomGasBase} from "./CleanroomGasBase.sol";
import {RecordedGames} from "./RecordedGames.sol";
import {ReplayData} from "./ReplayData.sol";
import {console} from "forge-std/console.sol";

/// @notice PvP twin of CleanroomCorpusGasTest: the same CORPUS_GAMES seeded singles games (default 24; same
///         seeds, teams and entries), each played as a PvP battle with one transaction per turn. Legacy
///         (measured as the generator plays it): SignedMatchmaker.startGame (p0-signed, the
///         SignedCommitManager as move manager), then one executeBatchedTurns tx per turn from the manager
///         (no turn signatures). Clean room: startPvpSigned, then one CleanroomHarness.executePvpTurn tx
///         per turn (the production submitTurnAndExecute minus the signature check, as in the
///         differential). Both run on recycled storage (the legacy key and the clean-room region each
///         finish the replay game first). Reports per-turn and per-game averages and checks both engines
///         agree on every winner.
///         Each measurement has a `Policy` twin over the policy corpus (strongest-damage moves on 80% of
///         turns; CleanroomGasBase.policyPct) and a `FirstUse` twin that plays every game in a region that
///         has never held a battle (the first game on a fresh legacy key for legacy) instead of the recycled
///         storage the steady lines measure. The signed suite also breaks the per-turn cost down by turn
///         kind (opening, forced switch, move vs move, switch, rest).
///         Default profile: `forge test --match-path test/cleanroom/CleanroomPvpCorpusGas.t.sol -vv`.
contract CleanroomPvpCorpusGasTest is CleanroomGasBase {
    uint256 constant PVP_REGION = 4;
    /// @dev First-use games run in region FRESH_REGION + g: no other test or game touches them.
    uint256 constant FRESH_REGION = 100;

    struct Totals {
        uint256 start;
        uint256 startMega;
        uint256 turns;
        uint256 turnsMega;
    }

    Totals legacyTotals; // filled by the measured generator hooks
    bytes32 gameKey; // the generator's latest battle

    function _cooled() internal view override returns (address[] memory) {
        return _set(address(catalog), address(legacyRegistry), address(legacyMaker));
    }

    function _corpusStart() internal override returns (bytes32 key) {
        (key,) = legacy.computeBattleKey(p0, p1);
        gameKey = key;
        legacyTotals.start += _tx(
            p1, address(legacyMaker), _legacyStartCd(address(legacyMgr), new IEngineHook[](0), BATTLE_MODE_SINGLES)
        );
        legacyTotals.startMega += lastMega;
    }

    function _corpusStep(bytes32 key, uint256 entry) internal override {
        uint256[] memory one = new uint256[](1);
        one[0] = entry;
        legacyTotals.turns += _tx(
            address(legacyMgr), address(legacy), abi.encodeCall(legacy.executeBatchedTurns, (key, one))
        );
        legacyTotals.turnsMega += lastMega;
    }

    /// @dev The region's handle after the latest signed start (its generation counts p0's starts there).
    function _handle() internal view returns (uint256) {
        return (PVP_REGION << 16) | cr.offerNonces(p0);
    }

    /// @dev One clean-room PvP game over `e` in `region`; returns the winner (0 / 1).
    function _crGame(uint256[] memory e, Totals memory t, uint256 region) internal returns (uint256) {
        t.start += _tx(p1, address(cr), _crPvpStartCd(region, address(0)));
        t.startMega += lastMega;
        uint256 h = lastRet; // startPvpSigned returns the handle
        for (uint256 i; i < e.length; i++) {
            t.turns += _tx(p0, address(cr), abi.encodeCall(cr.executePvpTurn, (h, e[i])));
            t.turnsMega += lastMega;
        }
        if (cr.winnerOf(h) == 0) {
            vm.prank(p0);
            cr.forfeitPvp(h, p1); // a game capped at SINGLES_MAX_TURNS, forfeited by p0 as on legacy
        }
        return cr.winnerOf(h) - 1;
    }

    function test_pvpCorpusGas() public {
        _unsignedCorpus("");
    }

    /// @notice test_pvpCorpusGas over the policy corpus.
    function test_pvpCorpusGasPolicy() public {
        policyPct = POLICY_PCT;
        _unsignedCorpus(" [policy corpus]");
    }

    function _unsignedCorpus(string memory label) internal {
        // Recycle the storage both engines measure on: the replay game on the legacy key and in the region.
        uint256[] memory replay = ReplayData.entries();
        bytes32 key = _legacyStart();
        vm.prank(address(legacyMgr));
        legacy.executeBatchedTurns(key, replay);
        legacy.resetCallContext();
        bytes memory warm = _crPvpStartCd(PVP_REGION, address(0));
        vm.prank(p1);
        _callOrBubble(address(cr), warm);
        for (uint256 i; i < replay.length; i++) {
            cr.executePvpTurn(_handle(), replay[i]);
        }
        require(cr.winnerOf(_handle()) != 0, "warm-up game must finish");

        uint256 games = vm.envOr("CORPUS_GAMES", uint256(24));
        Totals memory c;
        uint256 turns;
        uint256 mark = _memMark(); // each game reuses the last one's memory
        for (uint256 g; g < games; g++) {
            _memRelease(mark);
            uint256 seed = _corpusGame(0xC0FFEE, g);
            vm.warp(vm.getBlockTimestamp() + 1);
            (uint256[] memory e,) = _generateSingles(seed);
            uint256 legacyWinner = legacy.getBattleContext(gameKey).winnerIndex;
            turns += e.length;
            assertEq(_crGame(e, c, PVP_REGION), legacyWinner, string.concat("game ", vm.toString(g), " winner"));
            if (vm.envOr("CORPUS_LOG", false)) {
                console.log("game / turns", g, e.length);
            }
        }
        Totals memory l = legacyTotals;
        _logCoverage("singles PvP corpus");
        console.log(
            string.concat("=== PvP corpus: the singles corpus as one tx per turn (unsigned turns, signed start)", label, " ===")
        );
        console.log("  games / turns                          :", games, turns);
        console.log("  per turn  legacy / clean-room std      :", l.turns / turns, c.turns / turns);
        console.log("  per turn  legacy / clean-room mega     :", l.turnsMega / turns, c.turnsMega / turns);
        console.log("  start tx  legacy / clean-room std      :", l.start / games, c.start / games);
        console.log("  start tx  legacy / clean-room mega     :", l.startMega / games, c.startMega / games);
        console.log(
            "  per game  legacy / clean-room std      :", (l.start + l.turns) / games, (c.start + c.turns) / games
        );
        console.log(
            "  per game  legacy / clean-room mega     :",
            (l.startMega + l.turnsMega) / games,
            (c.startMega + c.turnsMega) / games
        );
        console.log(
            "  reduction per turn (bps)    std / mega :",
            10000 - c.turns * 10000 / l.turns,
            10000 - c.turnsMega * 10000 / l.turnsMega
        );
    }

    // ---- production-signed variant: the same games, signed turns on both engines ----

    struct Signed {
        uint256 start;
        uint256 startMega;
        uint256 turns;
        uint256 turnsMega;
        uint256 n;
        // Per turn kind (KIND_*): turns, std gas, Mega gas.
        uint256[5] kindN;
        uint256[5] kindStd;
        uint256[5] kindMega;
    }

    function _signedTurn(string memory name, address target, bytes32 key, uint256 turnId, uint256 entry)
        internal
        view
        returns (uint256 packedMoves, bytes32 r, bytes32 vs)
    {
        return
            _buildTurnSubmissionForDomain(_domainSeparatorFor(name, target), key, uint64(turnId), entry, P0_PK, P1_PK);
    }

    function _legacySignedGame(uint256[] memory e, Signed memory t) internal returns (uint256) {
        (bytes32 key,) = legacy.computeBattleKey(p0, p1);
        bytes memory cd = _legacyStartCd(BUILTIN_DUAL_SIGNED_MANAGER, new IEngineHook[](0), BATTLE_MODE_SINGLES);
        t.start += _tx(p1, address(legacyMaker), cd);
        t.startMega += lastMega;
        for (uint256 i; i < e.length && legacy.getWinner(key) == address(0); i++) {
            uint256 before = t.turns;
            (uint256 packed, bytes32 r, bytes32 vs) = _signedTurn("ChompEngine", address(legacy), key, i, e[i]);
            t.turns += _tx(
                i % 2 == 0 ? p0 : p1,
                address(legacy),
                abi.encodeCall(legacy.submitTurnMovesAndExecute, (key, packed, r, vs))
            );
            t.turnsMega += lastMega;
            t.n++;
            _kind(t, i, t.turns - before, lastMega);
        }
        if (legacy.getWinner(key) == address(0)) {
            vm.prank(p0);
            legacy.forfeit(key);
        }
        return legacy.getBattleContext(key).winnerIndex;
    }

    function _crSignedGame(uint256[] memory e, Signed memory t, uint256 region) internal returns (uint256) {
        t.start += _tx(p1, address(cr), _crPvpStartCd(region, address(0)));
        t.startMega += lastMega;
        uint256 h = lastRet; // startPvpSigned returns the handle
        for (uint256 i; i < e.length && cr.winnerOf(h) == 0; i++) {
            uint256 before = t.turns;
            (uint256 packed, bytes32 r, bytes32 vs) = _signedTurn("CleanroomEngine", address(cr), _signKey(address(cr), h), i, e[i]);
            t.turns += _tx(i % 2 == 0 ? p0 : p1, address(cr), _compactTurnCd(region, packed, r, vs));
            t.turnsMega += lastMega;
            t.n++;
            _kind(t, i, t.turns - before, lastMega);
        }
        if (cr.winnerOf(h) == 0) {
            vm.prank(p0);
            cr.forfeitPvp(h, p1);
        }
        return cr.winnerOf(h) - 1;
    }

    /// @dev Books turn `i` of the latest generated game (genKinds) under its kind.
    function _kind(Signed memory t, uint256 i, uint256 std, uint256 mega) internal view {
        if (genKinds.length == 0) {
            return; // a game that was not generated here (the recorded games): no kinds
        }
        uint256 k = uint8(genKinds[i]);
        t.kindN[k]++;
        t.kindStd[k] += std;
        t.kindMega[k] += mega;
    }

    function _add(Signed memory into, Signed memory from) internal pure {
        into.start += from.start;
        into.startMega += from.startMega;
        into.turns += from.turns;
        into.turnsMega += from.turnsMega;
        into.n += from.n;
        for (uint256 k; k < KINDS; k++) {
            into.kindN[k] += from.kindN[k];
            into.kindStd[k] += from.kindStd[k];
            into.kindMega[k] += from.kindMega[k];
        }
    }

    /// @dev Per turn kind: how many turns, and legacy / clean-room gas per turn, std then Mega.
    function _logKinds(Signed memory l, Signed memory c) internal pure {
        string[5] memory names = ["opening turn   ", "forced switch  ", "move vs move   ", "switch turn    ", "rest turn      "];
        console.log("  per turn kind: turns | legacy / clean-room std | legacy / clean-room mega");
        for (uint256 k; k < KINDS; k++) {
            if (c.kindN[k] == 0) {
                continue;
            }
            console.log(
                string.concat(
                    "    ",
                    names[k],
                    vm.toString(c.kindN[k]),
                    " | ",
                    vm.toString(l.kindStd[k] / l.kindN[k]),
                    " / ",
                    vm.toString(c.kindStd[k] / c.kindN[k]),
                    " | ",
                    vm.toString(l.kindMega[k] / l.kindN[k]),
                    " / ",
                    vm.toString(c.kindMega[k] / c.kindN[k])
                )
            );
        }
    }

    /// @notice The same corpus games as production PvP on both engines: signed start, then one signed
    ///         submit-and-execute per turn (legacy: built-in dual-signed manager; clean room: the compact
    ///         submitTurnCompact entry), so calldata, the turn record and signature recovery are in the
    ///         measure.
    function test_pvpCorpusGasSigned() public {
        _approveMatchmaker(address(legacyMaker));
        _signedCorpus("");
    }

    /// @notice test_pvpCorpusGasSigned over the policy corpus.
    function test_pvpCorpusGasSignedPolicy() public {
        _approveMatchmaker(address(legacyMaker));
        policyPct = POLICY_PCT;
        _signedCorpus(" [policy corpus]");
    }

    function _signedCorpus(string memory label) internal {
        uint256 games = vm.envOr("CORPUS_GAMES", uint256(24));
        Signed memory l;
        Signed memory c;
        uint256 mark = _memMark(); // each game reuses the last one's memory
        for (uint256 g; g <= games; g++) {
            _memRelease(mark);
            // Game index `games` first, unmeasured: it recycles the legacy key and the region.
            uint256 seed = _corpusGame(0xC0FFEE, g == 0 ? 0xFFFF : g - 1);
            vm.warp(vm.getBlockTimestamp() + 1);
            (uint256[] memory e,) = _generateSingles(seed);
            Signed memory lt;
            Signed memory ct;
            uint256 lw = _legacySignedGame(e, lt);
            assertEq(_crSignedGame(e, ct, PVP_REGION), lw, string.concat("game ", vm.toString(g), " winner"));
            if (g != 0) {
                _add(l, lt);
                _add(c, ct);
            }
        }
        _logCoverage("singles PvP corpus, signed (the unsigned suite's games plus one warm-up)");
        console.log(
            string.concat("=== PvP corpus, production-signed: signed start, one signed submit-and-execute per turn", label, " ===")
        );
        console.log("  games / turns legacy / clean-room      :", games, l.n, c.n);
        console.log("  per turn  legacy / clean-room std      :", l.turns / l.n, c.turns / c.n);
        console.log("  per turn  legacy / clean-room mega     :", l.turnsMega / l.n, c.turnsMega / c.n);
        console.log("  start tx  legacy / clean-room std      :", l.start / games, c.start / games);
        console.log("  start tx  legacy / clean-room mega     :", l.startMega / games, c.startMega / games);
        console.log(
            "  per game  legacy / clean-room std      :", (l.start + l.turns) / games, (c.start + c.turns) / games
        );
        console.log(
            "  per game  legacy / clean-room mega     :",
            (l.startMega + l.turnsMega) / games,
            (c.startMega + c.turnsMega) / games
        );
        _logKinds(l, c);
    }

    // ---- first use: every game in a region that has never held a battle ----

    /// @dev Reports a first-use run: the clean room's games, each started in a never-used region, against the
    ///      steady-state lines of the matching recycled suite (same corpus games), and the legacy engine's
    ///      first game on a fresh key (legacy has one key per player pair, so only its first game is first use).
    function _logFirstUse(
        string memory name,
        uint256 games,
        uint256 turns,
        Signed memory lFirst,
        Signed memory cFirst,
        Signed memory c
    ) internal pure {
        console.log(name);
        console.log("  clean room, every game in a fresh region (the same games as the steady suite):");
        console.log("    per turn   std / mega                :", c.turns / turns, c.turnsMega / turns);
        console.log("    start tx   std / mega                :", c.start / games, c.startMega / games);
        console.log("    per game   std / mega                :", (c.start + c.turns) / games, (c.startMega + c.turnsMega) / games);
        console.log("  game 0 alone, legacy on a fresh key / clean room in a fresh region:");
        console.log("    start tx   std legacy / clean-room   :", lFirst.start, cFirst.start);
        console.log("    start tx   mega legacy / clean-room  :", lFirst.startMega, cFirst.startMega);
        console.log("    per turn   std legacy / clean-room   :", lFirst.turns / lFirst.n, cFirst.turns / cFirst.n);
        console.log("    per turn   mega legacy / clean-room  :", lFirst.turnsMega / lFirst.n, cFirst.turnsMega / cFirst.n);
    }

    /// @notice The signed suite with every clean-room game in a fresh region (no warm-up game, no region
    ///         reuse): the first-use cost the steady lines leave out. Legacy's game 0 runs on a fresh key; its
    ///         later games are recycled and not reported here.
    function test_pvpCorpusGasSignedFirstUse() public {
        _approveMatchmaker(address(legacyMaker));
        uint256 games = vm.envOr("CORPUS_GAMES", uint256(24));
        Signed memory lFirst;
        Signed memory cFirst;
        Signed memory c;
        uint256 turns;
        uint256 mark = _memMark();
        for (uint256 g; g < games; g++) {
            _memRelease(mark);
            uint256 seed = _corpusGame(0xC0FFEE, g);
            vm.warp(vm.getBlockTimestamp() + 1);
            (uint256[] memory e,) = _generateSingles(seed);
            Signed memory lt;
            Signed memory ct;
            uint256 lw = _legacySignedGame(e, lt);
            assertEq(_crSignedGame(e, ct, FRESH_REGION + g), lw, string.concat("game ", vm.toString(g), " winner"));
            if (g == 0) {
                _add(lFirst, lt);
                _add(cFirst, ct);
                game0 = e;
            }
            _add(c, ct);
            turns += ct.n;
        }
        _logFirstUse("=== PvP corpus, production-signed, FIRST USE (fresh region per game) ===", games, turns, lFirst, cFirst, c);
        // Game 0 again on the storage it just used (legacy's key, the region): the best case of reuse, the
        // other end from the fresh storage above, same game on both.
        delete genKinds; // the kinds are the last generated game's, not game 0's
        Signed memory lAgain;
        Signed memory cAgain;
        _legacySignedGame(game0, lAgain);
        _crSignedGame(game0, cAgain, FRESH_REGION);
        console.log("  game 0 replayed on the storage it just used (best case reuse), legacy / clean room:");
        console.log("    start tx   std                       :", lAgain.start, cAgain.start);
        console.log("    per turn   std                       :", lAgain.turns / lAgain.n, cAgain.turns / cAgain.n);
        console.log("    start tx   mega                      :", lAgain.startMega, cAgain.startMega);
        console.log("    per turn   mega                      :", lAgain.turnsMega / lAgain.n, cAgain.turnsMega / cAgain.n);
    }

    /// @dev Game 0's entries, kept past the per-game memory release.
    uint256[] game0;

    /// @notice The unsigned suite with every clean-room game in a fresh region (legacy: game 0 on a fresh key).
    function test_pvpCorpusGasFirstUse() public {
        _approveMatchmaker(address(legacyMaker));
        uint256 games = vm.envOr("CORPUS_GAMES", uint256(24));
        Signed memory lFirst;
        Signed memory cFirst;
        Signed memory c;
        uint256 turns;
        uint256 mark = _memMark();
        for (uint256 g; g < games; g++) {
            _memRelease(mark);
            uint256 seed = _corpusGame(0xC0FFEE, g);
            vm.warp(vm.getBlockTimestamp() + 1);
            Totals memory before = legacyTotals;
            (uint256[] memory e,) = _generateSingles(seed);
            uint256 lw = legacy.getBattleContext(gameKey).winnerIndex;
            Totals memory ct;
            assertEq(_crGame(e, ct, FRESH_REGION + g), lw, string.concat("game ", vm.toString(g), " winner"));
            Signed memory cs = Signed(ct.start, ct.startMega, ct.turns, ct.turnsMega, e.length, _z(), _z(), _z());
            if (g == 0) {
                Totals memory after_ = legacyTotals;
                lFirst = Signed(
                    after_.start - before.start,
                    after_.startMega - before.startMega,
                    after_.turns - before.turns,
                    after_.turnsMega - before.turnsMega,
                    e.length,
                    _z(),
                    _z(),
                    _z()
                );
                _add(cFirst, cs);
            }
            _add(c, cs);
            turns += e.length;
        }
        _logFirstUse("=== PvP corpus, unsigned turns, FIRST USE (fresh region per game) ===", games, turns, lFirst, cFirst, c);
    }

    /// @notice Every real game record in the repo (test/fixtures/desync_reports, via RecordedGames) as the
    ///         production signed flow on both engines, on recycled storage (one unmeasured corpus game first,
    ///         as the steady suites). Only a handful of games, so read them as spot checks next to the corpora,
    ///         not as a score; their equivalence is CleanroomRecordedGamesTest's.
    function test_pvpRecordedGames() public {
        _approveMatchmaker(address(legacyMaker));
        uint256 seed = _corpusGame(0xC0FFEE, 0xFFFF);
        vm.warp(vm.getBlockTimestamp() + 1);
        (uint256[] memory warm,) = _generateSingles(seed);
        Signed memory sink;
        _legacySignedGame(warm, sink);
        _crSignedGame(warm, sink, PVP_REGION);
        delete genKinds;
        console.log("=== PvP recorded real games, production-signed (spot checks, not a score) ===");
        for (uint256 g; g < RecordedGames.COUNT; g++) {
            uint256[] memory e = _loadRecorded(g);
            Signed memory l;
            Signed memory c;
            uint256 lw = _legacySignedGame(e, l);
            assertEq(_crSignedGame(e, c, PVP_REGION), lw, "recorded game winner");
            console.log(RecordedGames.game(g).name);
            console.log("  turns                              :", l.n, c.n);
            console.log("  per turn  legacy / clean-room std  :", l.turns / l.n, c.turns / c.n);
            console.log("  per turn  legacy / clean-room mega :", l.turnsMega / l.n, c.turnsMega / c.n);
            console.log("  start tx  legacy / clean-room std  :", l.start, c.start);
            console.log("  start tx  legacy / clean-room mega :", l.startMega, c.startMega);
            console.log("  per game  legacy / clean-room std  :", l.start + l.turns, c.start + c.turns);
            console.log("  per game  legacy / clean-room mega :", l.startMega + l.turnsMega, c.startMega + c.turnsMega);
        }
    }

    function _z() private pure returns (uint256[5] memory) {}
}
