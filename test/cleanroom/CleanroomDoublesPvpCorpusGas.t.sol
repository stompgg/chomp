// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import "../../src/Constants.sol";
import {IEngineHook} from "../../src/IEngineHook.sol";
import {CleanroomDoublesEngine} from "../../src/cleanroom/CleanroomDoublesEngine.sol";
import {CleanroomDoublesBase} from "./CleanroomDoublesBase.sol";
import {console} from "forge-std/console.sol";

/// @notice Doubles PvP twin of CleanroomPvpCorpusGasTest: the doubles corpus games (CORPUS_GAMES, default
///         24; the seeds, teams and scripts of CleanroomDoublesCorpusGasTest) each played as a production
///         PvP battle, one signed transaction per turn, on both engines. Legacy: SignedMatchmaker.startGame
///         (p0-signed, built-in dual-signed manager), then submitSlotTurnMovesAndExecute per turn. Clean
///         room: startDoublesPvpSigned, then the compact submitSlotTurnCompact per turn. The committer alternates by
///         turn parity and the revealer signs, as in production. Both run on recycled storage (one
///         unmeasured warm-up game each). Reports per turn, per start and per game, std and Mega, and
///         checks both engines agree on every winner and breaks the per-turn cost down by turn kind
///         (opening, forced switch, move, switch, rest). `Policy` and `FirstUse` twins measure the policy
///         corpus (CleanroomGasBase.policyPct) and games in never-used regions. Self-contained: other
///         suites may measure on it.
///         Default profile: `forge test --match-path test/cleanroom/CleanroomDoublesPvpCorpusGas.t.sol -vv`.
contract CleanroomDoublesPvpCorpusGasTest is CleanroomDoublesBase {
    uint256 constant PVP_REGION = 7;
    /// @dev First-use games run in region FRESH_REGION + g: no other test or game touches them.
    uint256 constant FRESH_REGION = 100;

    struct Totals {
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

    /// @dev Books turn `i` of the latest generated game (genKinds) under its kind.
    function _kind(Totals memory t, uint256 i, uint256 std, uint256 mega) internal view {
        if (genKinds.length == 0) {
            return;
        }
        uint256 k = uint8(genKinds[i]);
        t.kindN[k]++;
        t.kindStd[k] += std;
        t.kindMega[k] += mega;
    }

    function _add(Totals memory into, Totals memory from) internal pure {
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
    function _logKinds(Totals memory l, Totals memory c) internal pure {
        string[5] memory names = ["opening turn   ", "forced switch  ", "all moves      ", "switch turn    ", "rest turn      "];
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

    function _cooled() internal view override returns (address[] memory) {
        return _set(address(catalog), address(legacyRegistry), address(legacyMaker));
    }

    function _crStartCd(uint256 region) internal view returns (bytes memory) {
        CleanroomDoublesEngine.PvpOffer memory o = CleanroomDoublesEngine.PvpOffer({
            p0: p0, p1: p1, p0Team: 0, p1Team: 0, endHook: address(0), nonce: uint64(dce.offerNonces(p0))
        });
        bytes32 structHash = keccak256(
            abi.encode(
                keccak256(
                    "DoublesOffer(address p0,address p1,uint16 p0Team,uint16 p1Team,address endHook,uint64 nonce)"
                ),
                o.p0,
                o.p1,
                o.p0Team,
                o.p1Team,
                o.endHook,
                o.nonce
            )
        );
        (bytes32 r, bytes32 vs) =
            _signTypedCompact(P0_PK, _domainSeparatorFor("CleanroomDoublesEngine", address(dce)), structHash);
        return abi.encodeCall(dce.startDoublesPvpSigned, (region, o, r, vs));
    }

    /// @dev Committer side word, revealer side word and the revealer's slot-reveal signature.
    function _sign(string memory name, address target, bytes32 key, uint256 turnId, uint256 a, uint256 b)
        internal
        view
        returns (uint256 committer, uint256 revealer, bytes32 r, bytes32 vs)
    {
        return
            _buildSlotTurnSubmissionForDomain(
                _domainSeparatorFor(name, target), key, uint64(turnId), a, b, P0_PK, P1_PK
            );
    }

    /// @dev One legacy signed doubles game over `e`; returns the winner (0 / 1).
    function _legacyGame(uint256[] memory e, Totals memory t) internal returns (uint256) {
        (bytes32 key,) = legacy.computeBattleKey(p0, p1);
        bytes memory cd = _legacyStartCd(BUILTIN_DUAL_SIGNED_MANAGER, new IEngineHook[](0), BATTLE_MODE_DOUBLES);
        t.start += _tx(p1, address(legacyMaker), cd);
        t.startMega += lastMega;
        for (uint256 i; i * 2 < e.length && legacy.getBattleContext(key).winnerIndex == 2; i++) {
            uint256 before = t.turns;
            (uint256 c, uint256 rv, bytes32 r, bytes32 vs) =
                _sign("ChompEngine", address(legacy), key, i, e[2 * i], e[2 * i + 1]);
            t.turns += _tx(
                i % 2 == 0 ? p0 : p1,
                address(legacy),
                abi.encodeCall(legacy.submitSlotTurnMovesAndExecute, (key, c, rv, r, vs))
            );
            t.turnsMega += lastMega;
            t.n++;
            _kind(t, i, t.turns - before, lastMega);
        }
        if (legacy.getBattleContext(key).winnerIndex == 2) {
            vm.prank(p0);
            legacy.forfeit(key); // a game capped at DOUBLES_MAX_TURNS, forfeited by p0 as the generator did
        }
        return legacy.getBattleContext(key).winnerIndex;
    }

    /// @dev One clean-room signed doubles game over `e` in `region`; returns the winner (0 / 1).
    function _crGame(uint256[] memory e, Totals memory t, uint256 region) internal returns (uint256) {
        t.start += _tx(p1, address(dce), _crStartCd(region));
        t.startMega += lastMega;
        uint256 handle = lastRet; // startDoublesPvpSigned returns the handle
        for (uint256 i; i * 2 < e.length && dce.winnerOf(handle) == 0; i++) {
            uint256 before = t.turns;
            (uint256 c, uint256 rv, bytes32 r, bytes32 vs) =
                _sign("CleanroomDoublesEngine", address(dce), bytes32(handle), i, e[2 * i], e[2 * i + 1]);
            t.turns += _tx(i % 2 == 0 ? p0 : p1, address(dce), _compactSlotTurnCd(region, c, rv, r, vs));
            t.turnsMega += lastMega;
            t.n++;
            _kind(t, i, t.turns - before, lastMega);
        }
        if (dce.winnerOf(handle) == 0) {
            vm.prank(p0);
            dce.forfeitPvp(handle, p1);
        }
        return dce.winnerOf(handle) - 1;
    }

    /// @dev Doubles corpus game `g` (the doubles CPU corpus's).
    function _game(uint256 g, Totals memory l, Totals memory c, uint256 region) internal returns (uint256 turns) {
        uint256 seed = _corpusGame(0xD0B1E5, g);
        vm.warp(vm.getBlockTimestamp() + 1);
        (uint256[] memory e,) = _generateDoubles(seed, 1000);
        uint256 lw = _legacyGame(e, l);
        uint256 cw = _crGame(e, c, region);
        assertEq(cw, lw, string.concat("seed ", vm.toString(seed), " winner"));
        return e.length / 2;
    }

    function test_doublesPvpCorpusGas() public {
        _doublesPvpCorpus("");
    }

    /// @notice test_doublesPvpCorpusGas over the policy corpus.
    function test_doublesPvpCorpusGasPolicy() public {
        policyPct = POLICY_PCT;
        _doublesPvpCorpus(" [policy corpus]");
    }

    /// @notice The suite with every clean-room game in a fresh region (no warm-up game, no region reuse);
    ///         legacy's game 0 runs on a fresh key. The first-use cost the steady lines leave out.
    function test_doublesPvpCorpusGasFirstUse() public {
        _approveMatchmaker(address(legacyMaker));
        uint256 games = vm.envOr("CORPUS_GAMES", uint256(24));
        Totals memory lFirst;
        Totals memory cFirst;
        Totals memory c;
        uint256 mark = _memMark();
        for (uint256 g; g < games; g++) {
            _memRelease(mark);
            Totals memory lt;
            Totals memory ct;
            _game(g, lt, ct, FRESH_REGION + g);
            if (g == 0) {
                _add(lFirst, lt);
                _add(cFirst, ct);
            }
            _add(c, ct);
        }
        console.log("=== Doubles PvP corpus, FIRST USE (fresh region per game) ===");
        console.log("  clean room, every game in a fresh region (the same games as the steady suite):");
        console.log("    per turn   std / mega                :", c.turns / c.n, c.turnsMega / c.n);
        console.log("    start tx   std / mega                :", c.start / games, c.startMega / games);
        console.log("    per game   std / mega                :", (c.start + c.turns) / games, (c.startMega + c.turnsMega) / games);
        console.log("  game 0 alone, legacy on a fresh key / clean room in a fresh region:");
        console.log("    start tx   std legacy / clean-room   :", lFirst.start, cFirst.start);
        console.log("    start tx   mega legacy / clean-room  :", lFirst.startMega, cFirst.startMega);
        console.log("    per turn   std legacy / clean-room   :", lFirst.turns / lFirst.n, cFirst.turns / cFirst.n);
        console.log("    per turn   mega legacy / clean-room  :", lFirst.turnsMega / lFirst.n, cFirst.turnsMega / cFirst.n);
    }

    function _doublesPvpCorpus(string memory label) internal {
        _approveMatchmaker(address(legacyMaker));
        // Recycle the storage both engines measure on: one unmeasured game first.
        Totals memory warm;
        _game(0xFFFF, warm, warm, PVP_REGION);

        uint256 games = vm.envOr("CORPUS_GAMES", uint256(24));
        Totals memory l;
        Totals memory c;
        uint256 mark = _memMark(); // each game reuses the last one's memory
        for (uint256 g; g < games; g++) {
            _memRelease(mark);
            uint256 n = _game(g, l, c, PVP_REGION);
            if (vm.envOr("CORPUS_LOG", false)) {
                console.log("game / turns", g, n);
            }
        }
        _logCoverage("doubles PvP corpus (the doubles CPU corpus's games plus one warm-up)");
        console.log(
            string.concat("=== Doubles PvP corpus: the doubles corpus as one signed tx per turn, signed start", label, " ===")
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
        console.log(
            "  reduction per turn (bps)    std / mega :",
            10000 - c.turns * 10000 / l.turns,
            10000 - c.turnsMega * 10000 / l.turnsMega
        );
        _logKinds(l, c);
    }
}
