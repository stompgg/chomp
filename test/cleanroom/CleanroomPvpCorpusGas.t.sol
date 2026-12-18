// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import "../../src/Constants.sol";
import {IEngineHook} from "../../src/IEngineHook.sol";
import {CleanroomGasBase} from "./CleanroomGasBase.sol";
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
///         Default profile: `forge test --match-path test/cleanroom/CleanroomPvpCorpusGas.t.sol -vv`.
contract CleanroomPvpCorpusGasTest is CleanroomGasBase {
    uint256 constant PVP_REGION = 4;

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

    /// @dev One clean-room PvP game over `e`; returns the winner (0 / 1).
    function _crGame(uint256[] memory e, Totals memory t) internal returns (uint256) {
        t.start += _tx(p1, address(cr), _crPvpStartCd(PVP_REGION, address(0)));
        t.startMega += lastMega;
        uint256 h = _handle();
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
            assertEq(_crGame(e, c), legacyWinner, string.concat("game ", vm.toString(g), " winner"));
            if (vm.envOr("CORPUS_LOG", false)) {
                console.log("game / turns", g, e.length);
            }
        }
        Totals memory l = legacyTotals;
        _logCoverage("singles PvP corpus");
        console.log("=== PvP corpus: the singles corpus as one tx per turn (unsigned turns, signed start) ===");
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
            (uint256 packed, bytes32 r, bytes32 vs) = _signedTurn("ChompEngine", address(legacy), key, i, e[i]);
            t.turns += _tx(
                i % 2 == 0 ? p0 : p1,
                address(legacy),
                abi.encodeCall(legacy.submitTurnMovesAndExecute, (key, packed, r, vs))
            );
            t.turnsMega += lastMega;
            t.n++;
        }
        if (legacy.getWinner(key) == address(0)) {
            vm.prank(p0);
            legacy.forfeit(key);
        }
        return legacy.getBattleContext(key).winnerIndex;
    }

    function _crSignedGame(uint256[] memory e, Signed memory t) internal returns (uint256) {
        t.start += _tx(p1, address(cr), _crPvpStartCd(PVP_REGION, address(0)));
        t.startMega += lastMega;
        uint256 h = _handle();
        for (uint256 i; i < e.length && cr.winnerOf(h) == 0; i++) {
            (uint256 packed, bytes32 r, bytes32 vs) = _signedTurn("CleanroomEngine", address(cr), _signKey(address(cr), h), i, e[i]);
            t.turns += _tx(i % 2 == 0 ? p0 : p1, address(cr), _compactTurnCd(PVP_REGION, packed, r, vs));
            t.turnsMega += lastMega;
            t.n++;
        }
        if (cr.winnerOf(h) == 0) {
            vm.prank(p0);
            cr.forfeitPvp(h, p1);
        }
        return cr.winnerOf(h) - 1;
    }

    /// @notice The same corpus games as production PvP on both engines: signed start, then one signed
    ///         submit-and-execute per turn (legacy: built-in dual-signed manager; clean room: the compact
    ///         submitTurnCompact entry), so calldata, the turn record and signature recovery are in the
    ///         measure.
    function test_pvpCorpusGasSigned() public {
        _approveMatchmaker(address(legacyMaker));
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
            assertEq(_crSignedGame(e, ct), lw, string.concat("game ", vm.toString(g), " winner"));
            if (g != 0) {
                (l.start, l.startMega, l.turns, l.turnsMega, l.n) =
                    (l.start + lt.start, l.startMega + lt.startMega, l.turns + lt.turns, l.turnsMega + lt.turnsMega, l.n + lt.n);
                (c.start, c.startMega, c.turns, c.turnsMega, c.n) =
                    (c.start + ct.start, c.startMega + ct.startMega, c.turns + ct.turns, c.turnsMega + ct.turnsMega, c.n + ct.n);
            }
        }
        _logCoverage("singles PvP corpus, signed (the unsigned suite's games plus one warm-up)");
        console.log("=== PvP corpus, production-signed: signed start, one signed submit-and-execute per turn ===");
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
    }
}
