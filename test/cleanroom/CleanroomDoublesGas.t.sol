// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import "../../src/Constants.sol";
import {IEngineHook} from "../../src/IEngineHook.sol";
import {CleanroomDoublesEngine} from "../../src/cleanroom/CleanroomDoublesEngine.sol";
import {MockOnBattleEndHook} from "../mocks/MockOnBattleEndHook.sol";
import {CleanroomDoublesBase} from "./CleanroomDoublesBase.sol";
import {console} from "forge-std/console.sol";

/// @notice Doubles PvE shape, end to end on both engines over the replay teams: the legacy Engine's
///         startBattleWithMode(DOUBLES) tx plus one executeBatchedSlotTurns tx (storage key reused, as
///         the singles benchmark does) against the clean-room doubles shell's single stateless tx.
///         The turn script is generated once from legal random picks on the legacy engine (fixed seed)
///         and played until game over.
contract CleanroomDoublesGasTest is CleanroomDoublesBase {
    uint256 constant SCRIPT_SEED = 7;
    uint256 constant PVP_REGION = 6;

    /// @dev The seed-7 script (turn t's rng is `_rand(7, t)`); it must reach game over.
    function _script() internal returns (uint256[] memory entries) {
        bool finished;
        (entries, finished) = _generateDoubles(SCRIPT_SEED, 0);
        require(finished, "script must finish");
    }

    function test_doublesEndToEnd() public {
        uint256[] memory entries = _script();
        uint256 turns = entries.length / 2;
        (bytes32 key,) = legacy.computeBattleKey(p0, p1); // the next battle's key (nonce-derived)

        // ---- legacy: start tx + one batched tx on the reused key ----
        uint256 lStart = _tx(
            address(this),
            address(legacy),
            abi.encodeCall(legacy.startBattleWithMode, (_doublesBattle(), BATTLE_MODE_DOUBLES))
        );
        uint256 lStartMega = lastMega;
        uint256 lBatch =
            _tx(address(this), address(legacy), abi.encodeCall(legacy.executeBatchedSlotTurns, (key, entries)));
        uint256 lBatchMega = lastMega;
        uint256 legacyWinner = legacy.getBattleContext(key).winnerIndex;

        // ---- clean room: one stateless tx ----
        uint256 cr1 = _tx(p0, address(dce), abi.encodeCall(dce.playDoublesRaw, (cpu, 0, entries)));
        uint256 cr1Mega = lastMega;
        vm.prank(p0);
        uint256 crWinner = dce.playDoublesRaw(cpu, 0, entries);

        console.log("=== Doubles PvE, replay teams, legal random script (seed 7) ===");
        console.log("  turns                                  :", turns);
        console.log("  legacy start tx           std / mega   :", lStart, lStartMega);
        console.log("  legacy batch tx           std / mega   :", lBatch, lBatchMega);
        console.log("  legacy total              std / mega   :", lStart + lBatch, lStartMega + lBatchMega);
        console.log("  clean-room one tx         std / mega   :", cr1, cr1Mega);
        console.log(
            "  reduction (bps)           std / mega   :",
            10000 - cr1 * 10000 / (lStart + lBatch),
            10000 - cr1Mega * 10000 / (lStartMega + lBatchMega)
        );
        console.log("  winner legacy / clean-room (side, side+1):", legacyWinner, crWinner);
    }

    // ---------------------------------------------------------------------------------------------
    // Doubles PvP: signed start + one dual-signed submit-and-execute per turn on both engines
    // ---------------------------------------------------------------------------------------------

    /// @dev Committer side word, revealer side word and the revealer's slot-reveal signature.
    function _signSlotTurn(string memory name, address target, bytes32 key, uint256 turnId, uint256 a, uint256 b)
        internal
        view
        returns (uint256 committer, uint256 revealer, bytes32 r, bytes32 vs)
    {
        return
            _buildSlotTurnSubmissionForDomain(
                _domainSeparatorFor(name, target), key, uint64(turnId), a, b, P0_PK, P1_PK
            );
    }

    function _crPvpStartCd(MockOnBattleEndHook h) internal view returns (bytes memory) {
        CleanroomDoublesEngine.PvpOffer memory o = CleanroomDoublesEngine.PvpOffer({
            p0: p0, p1: p1, p0Team: 0, p1Team: 0, endHook: address(h), nonce: uint64(dce.offerNonces(p0))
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

    function _crPvpGame(MockOnBattleEndHook h, uint256[] memory e)
        internal
        returns (uint256 cStart, uint256 cStartMega, uint256 cTurns, uint256 cTurnsMega, uint256 m, uint256 handle)
    {
        cStart = _tx(p1, address(dce), _crPvpStartCd(h));
        cStartMega = lastMega;
        handle = (PVP_REGION << 16) | dce.offerNonces(p0);
        vm.warp(vm.getBlockTimestamp() + 1);
        for (uint256 i; i * 2 < e.length && dce.winnerOf(handle) == 0; i++) {
            (uint256 c, uint256 rv, bytes32 r, bytes32 vs) =
                _signSlotTurn("CleanroomDoublesEngine", address(dce), _signKey(address(dce), handle), i, e[2 * i], e[2 * i + 1]);
            cTurns += _tx(
                i % 2 == 0 ? p0 : p1, address(dce), abi.encodeCall(dce.submitSlotTurnAndExecute, (handle, c, rv, r, vs))
            );
            cTurnsMega += lastMega;
            m++;
        }
        if (dce.winnerOf(handle) == 0) {
            vm.prank(p0);
            dce.forfeitPvp(handle, p1); // a script the clean room has not finished still frees the region
        }
    }

    function test_doublesPvpEndToEnd() public {
        uint256[] memory e = _script();
        MockOnBattleEndHook h = new MockOnBattleEndHook();
        _approveMatchmaker(address(legacyMaker));

        // ---- legacy ----
        (bytes32 key,) = legacy.computeBattleKey(p0, p1);
        IEngineHook[] memory hooks = new IEngineHook[](1);
        hooks[0] = h;
        bytes memory cd = _legacyStartCd(BUILTIN_DUAL_SIGNED_MANAGER, hooks, BATTLE_MODE_DOUBLES);
        uint256 lStart = _tx(p1, address(legacyMaker), cd);
        uint256 lStartMega = lastMega;
        vm.warp(vm.getBlockTimestamp() + 1);
        uint256 lTurns;
        uint256 lTurnsMega;
        uint256 n;
        for (uint256 i; i * 2 < e.length && legacy.getBattleContext(key).winnerIndex == 2; i++) {
            (uint256 c, uint256 rv, bytes32 r, bytes32 vs) =
                _signSlotTurn("ChompEngine", address(legacy), key, i, e[2 * i], e[2 * i + 1]);
            lTurns += _tx(
                i % 2 == 0 ? p0 : p1,
                address(legacy),
                abi.encodeCall(legacy.submitSlotTurnMovesAndExecute, (key, c, rv, r, vs))
            );
            lTurnsMega += lastMega;
            n++;
        }
        uint256 lWinner = legacy.getBattleContext(key).winnerIndex;

        // ---- clean room: one unmeasured game recycles the region (legacy reuses its storage key too) ----
        _crPvpGame(h, e);
        (uint256 cStart, uint256 cStartMega, uint256 cTurns, uint256 cTurnsMega, uint256 m, uint256 handle) =
            _crPvpGame(h, e);
        uint256 cWinner = dce.winnerOf(handle);

        console.log("=== Doubles PvP, signed start + dual-signed slot turns (seed 7 script) ===");
        console.log("  turns legacy / clean-room              :", n, m);
        console.log("  start tx      legacy / clean-room std  :", lStart, cStart);
        console.log("  start tx      legacy / clean-room mega :", lStartMega, cStartMega);
        console.log("  per turn      legacy / clean-room std  :", lTurns / n, cTurns / m);
        console.log("  per turn      legacy / clean-room mega :", lTurnsMega / n, cTurnsMega / m);
        console.log("  whole game    legacy / clean-room std  :", lStart + lTurns, cStart + cTurns);
        console.log("  whole game    legacy / clean-room mega :", lStartMega + lTurnsMega, cStartMega + cTurnsMega);
        console.log(
            "  reduction (bps)             std / mega  :",
            10000 - (cStart + cTurns) * 10000 / (lStart + lTurns),
            10000 - (cStartMega + cTurnsMega) * 10000 / (lStartMega + lTurnsMega)
        );
        console.log("  winner legacy / clean-room (side, side+1):", lWinner, cWinner);
    }
}
