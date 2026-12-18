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
///         checks both engines agree on every winner. Self-contained: other suites may measure on it.
///         Default profile: `forge test --match-path test/cleanroom/CleanroomDoublesPvpCorpusGas.t.sol -vv`.
contract CleanroomDoublesPvpCorpusGasTest is CleanroomDoublesBase {
    uint256 constant PVP_REGION = 7;

    struct Totals {
        uint256 start;
        uint256 startMega;
        uint256 turns;
        uint256 turnsMega;
        uint256 n;
    }

    function _cooled() internal view override returns (address[] memory) {
        return _set(address(catalog), address(legacyRegistry), address(legacyMaker));
    }

    function _crStartCd() internal view returns (bytes memory) {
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
        return abi.encodeCall(dce.startDoublesPvpSigned, (PVP_REGION, o, r, vs));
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
            (uint256 c, uint256 rv, bytes32 r, bytes32 vs) =
                _sign("ChompEngine", address(legacy), key, i, e[2 * i], e[2 * i + 1]);
            t.turns += _tx(
                i % 2 == 0 ? p0 : p1,
                address(legacy),
                abi.encodeCall(legacy.submitSlotTurnMovesAndExecute, (key, c, rv, r, vs))
            );
            t.turnsMega += lastMega;
            t.n++;
        }
        if (legacy.getBattleContext(key).winnerIndex == 2) {
            vm.prank(p0);
            legacy.forfeit(key); // a game capped at DOUBLES_MAX_TURNS, forfeited by p0 as the generator did
        }
        return legacy.getBattleContext(key).winnerIndex;
    }

    /// @dev One clean-room signed doubles game over `e`; returns the winner (0 / 1).
    function _crGame(uint256[] memory e, Totals memory t) internal returns (uint256) {
        t.start += _tx(p1, address(dce), _crStartCd());
        t.startMega += lastMega;
        uint256 handle = (PVP_REGION << 16) | dce.offerNonces(p0);
        for (uint256 i; i * 2 < e.length && dce.winnerOf(handle) == 0; i++) {
            (uint256 c, uint256 rv, bytes32 r, bytes32 vs) =
                _sign("CleanroomDoublesEngine", address(dce), _signKey(address(dce), handle), i, e[2 * i], e[2 * i + 1]);
            t.turns += _tx(i % 2 == 0 ? p0 : p1, address(dce), _compactSlotTurnCd(PVP_REGION, c, rv, r, vs));
            t.turnsMega += lastMega;
            t.n++;
        }
        if (dce.winnerOf(handle) == 0) {
            vm.prank(p0);
            dce.forfeitPvp(handle, p1);
        }
        return dce.winnerOf(handle) - 1;
    }

    /// @dev Doubles corpus game `g` (the doubles CPU corpus's).
    function _game(uint256 g, Totals memory l, Totals memory c) internal returns (uint256 turns) {
        uint256 seed = _corpusGame(0xD0B1E5, g);
        vm.warp(vm.getBlockTimestamp() + 1);
        (uint256[] memory e,) = _generateDoubles(seed, 1000);
        uint256 lw = _legacyGame(e, l);
        uint256 cw = _crGame(e, c);
        assertEq(cw, lw, string.concat("seed ", vm.toString(seed), " winner"));
        return e.length / 2;
    }

    function test_doublesPvpCorpusGas() public {
        _approveMatchmaker(address(legacyMaker));
        // Recycle the storage both engines measure on: one unmeasured game first.
        Totals memory warm;
        _game(0xFFFF, warm, warm);

        uint256 games = vm.envOr("CORPUS_GAMES", uint256(24));
        Totals memory l;
        Totals memory c;
        uint256 mark = _memMark(); // each game reuses the last one's memory
        for (uint256 g; g < games; g++) {
            _memRelease(mark);
            uint256 n = _game(g, l, c);
            if (vm.envOr("CORPUS_LOG", false)) {
                console.log("game / turns", g, n);
            }
        }
        _logCoverage("doubles PvP corpus (the doubles CPU corpus's games plus one warm-up)");
        console.log("=== Doubles PvP corpus: the doubles corpus as one signed tx per turn, signed start ===");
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
    }
}
