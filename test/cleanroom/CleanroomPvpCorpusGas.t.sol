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
        if (cr.results(h) == 0) {
            vm.prank(p0);
            cr.forfeitPvp(h); // a game capped at SINGLES_MAX_TURNS, forfeited by p0 as on legacy
        }
        return (cr.results(h) & 0xFF) - 1;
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
        require(cr.results(_handle()) != 0, "warm-up game must finish");

        uint256 games = vm.envOr("CORPUS_GAMES", uint256(24));
        Totals memory c;
        uint256 turns;
        for (uint256 g; g < games; g++) {
            uint256 seed = _rand(0xC0FFEE, g);
            _randomTeam(seed, 0, p0);
            _randomTeam(seed, 1, p1);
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
        console.log("=== PvP corpus: the singles corpus as one tx per turn (unsigned turns, signed start) ===");
        console.log("  games / turns                          :", games, turns);
        console.log("  per turn  legacy / clean-room std      :", l.turns / turns, c.turns / turns);
        console.log("  per turn  legacy / clean-room mega     :", l.turnsMega / turns, c.turnsMega / turns);
        console.log("  start tx  legacy / clean-room std      :", l.start / games, c.start / games);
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
}
