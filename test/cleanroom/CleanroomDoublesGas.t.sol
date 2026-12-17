// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import "../../src/Constants.sol";
import "../../src/Structs.sol";
import {Vm} from "forge-std/Vm.sol";
import {console} from "forge-std/console.sol";
import {IEngineHook} from "../../src/IEngineHook.sol";
import {IRuleset} from "../../src/IRuleset.sol";
import {ITeamRegistry} from "../../src/game-layer/ITeamRegistry.sol";
import {IMatchmaker} from "../../src/matchmaker/IMatchmaker.sol";
import {IRandomnessOracle} from "../../src/rng/IRandomnessOracle.sol";
import {CleanroomDoublesEngine} from "../../src/cleanroom/CleanroomDoublesEngine.sol";
import {FrameLib} from "../../src/cleanroom/FrameLib.sol";
import {GasMeasure} from "../abstract/GasMeasure.sol";
import {SignedCommitLib} from "../../src/commit-manager/SignedCommitLib.sol";
import {BattleOfferLib} from "../../src/matchmaker/BattleOfferLib.sol";
import {MockOnBattleEndHook} from "../mocks/MockOnBattleEndHook.sol";
import {CleanroomReplayBase, IKitPublisher} from "./CleanroomReplayBase.sol";
import {ReplaySnapshot} from "./LegacyReplayBase.sol";

/// @notice Doubles PvE shape, end to end on both engines over the replay teams: the legacy Engine's
///         startBattleWithMode(DOUBLES) tx plus one executeBatchedSlotTurns tx (storage key reused, as
///         the singles benchmark does) against the clean-room doubles shell's single stateless tx.
///         The turn script is generated once from legal random picks on the legacy engine (fixed seed)
///         and played until game over.
contract CleanroomDoublesGasTest is CleanroomReplayBase, GasMeasure, IMatchmaker {
    CleanroomDoublesEngine dce;
    uint256 lastMega;

    function setUp() public {
        _setUpLegacy();
        _setUpCleanroom();
        dce = new CleanroomDoublesEngine(catalog);
        _publishKits(IKitPublisher(address(dce)));
        vm.warp(vm.getBlockTimestamp() + 1);
        address[] memory toAdd = new address[](1);
        toAdd[0] = address(this);
        vm.prank(p0);
        legacy.updateMatchmakers(toAdd, new address[](0));
        vm.prank(p1);
        legacy.updateMatchmakers(toAdd, new address[](0));
    }

    function _battle() internal view returns (Battle memory) {
        return Battle({
            p0: p0,
            p0TeamIndex: 0,
            p1: p1,
            p1TeamIndex: 0,
            p2: address(0),
            p2TeamIndex: 0,
            p3: address(0),
            p3TeamIndex: 0,
            teamRegistry: ITeamRegistry(address(legacyRegistry)),
            rngOracle: IRandomnessOracle(address(0)),
            ruleset: IRuleset(INLINE_STAMINA_REGEN_RULESET),
            moveManager: address(this),
            matchmaker: IMatchmaker(address(this)),
            engineHooks: new IEngineHook[](0)
        });
    }

    function _tx(address from, address to, bytes memory cd) internal returns (uint256 g) {
        vm.cool(to);
        vm.cool(address(catalog));
        vm.cool(address(legacyRegistry));
        vm.recordLogs();
        vm.prank(from);
        uint256 g0 = gasleft();
        (bool ok,) = to.call(cd);
        g = g0 - gasleft();
        require(ok, "measured tx reverted");
        lastMega = g + _megaEthExtra(cd, vm.getRecordedLogs());
        legacy.resetCallContext();
    }

    function _limb(uint256 r, ReplaySnapshot memory st, uint256[4] memory act, uint256 slot, bool mustSwitch)
        internal
        pure
        returns (uint256)
    {
        uint256 side = slot >> 1;
        if (mustSwitch || r % 100 < 8) {
            uint256 target = (r >> 8) % 4;
            for (uint256 k; k < 4; k++) {
                uint256 t = (target + k) % 4;
                if (!st.ko[side * 4 + t] && t != act[slot] && t != act[slot ^ 1]) {
                    target = t;
                    break;
                }
            }
            return SWITCH_MOVE_INDEX | (target << 8);
        }
        if (r % 100 < 15) {
            return NO_OP_MOVE_INDEX;
        }
        // A move at a live opposing slot.
        uint256 opp = (side ^ 1) * 2 + ((r >> 32) & 1);
        if (act[opp] == 0xFF || st.ko[(side ^ 1) * 4 + act[opp]]) {
            opp ^= 1;
        }
        return ((r >> 16) % 4) | ((((r >> 24) % 4) | ((uint256(1) << opp) << 12)) << 8);
    }

    /// @dev Plays a legal random doubles game on the legacy engine and returns its wire-word pairs.
    function _script(uint256 seed) internal returns (uint256[] memory entries, bytes32 key) {
        (key,) = legacy.computeBattleKey(p0, p1);
        legacy.startBattleWithMode(_battle(), BATTLE_MODE_DOUBLES);
        uint256[] memory buf = new uint256[](160);
        uint256 n;
        ReplaySnapshot memory st = _legacySnapshot(key);
        for (uint256 t; t < 80 && st.winner == 2; t++) {
            uint256[4] memory act = legacy.getActiveSlots(key);
            uint256 flag = legacy.getBattleContext(key).playerSwitchForTurnFlag;
            uint256 r = uint256(keccak256(abi.encode(seed, t)));
            uint256[2] memory side;
            for (uint256 s; s < 4; s++) {
                bool forced = flag != 2 && (flag & (1 << s)) != 0;
                uint256 limb = _limb(uint256(keccak256(abi.encode(r, s))), st, act, s, forced || st.turnId == 0);
                side[s >> 1] |= limb << ((s & 1) * 24);
            }
            side[0] |= uint256(uint80(r >> 48)) << 48;
            side[1] |= uint256(uint80(r >> 160)) << 48;
            uint256[] memory pair = new uint256[](2);
            pair[0] = side[0];
            pair[1] = side[1];
            legacy.executeBatchedSlotTurns(key, pair);
            legacy.resetCallContext();
            buf[n++] = side[0];
            buf[n++] = side[1];
            st = _legacySnapshot(key);
        }
        require(st.winner != 2, "script must finish");
        entries = new uint256[](n);
        for (uint256 i; i < n; i++) {
            entries[i] = buf[i];
        }
    }

    function test_doublesEndToEnd() public {
        (uint256[] memory entries,) = _script(7);
        uint256 turns = entries.length / 2;
        (bytes32 key,) = legacy.computeBattleKey(p0, p1); // the next battle's key (nonce-derived)

        // ---- legacy: start tx + one batched tx on the reused key ----
        uint256 lStart = _tx(
            address(this), address(legacy), abi.encodeCall(legacy.startBattleWithMode, (_battle(), BATTLE_MODE_DOUBLES))
        );
        uint256 lStartMega = lastMega;
        uint256 lBatch =
            _tx(address(this), address(legacy), abi.encodeCall(legacy.executeBatchedSlotTurns, (key, entries)));
        uint256 lBatchMega = lastMega;
        uint256 legacyWinner = legacy.getBattleContext(key).winnerIndex;

        // ---- clean room: one stateless tx ----
        vm.recordLogs();
        uint256 cr1 = _tx(p0, address(dce), abi.encodeCall(dce.playDoublesRaw, (cpu, 0, entries)));
        uint256 cr1Mega = lastMega;
        uint256 crWinner;
        {
            vm.prank(p0);
            (bool ok, bytes memory ret) = address(dce).call(abi.encodeCall(dce.playDoublesRaw, (cpu, 0, entries)));
            require(ok, "replay call");
            crWinner = abi.decode(ret, (uint256));
        }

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

    function _digest(string memory name, address verifyingContract, bytes32 structHash)
        internal
        view
        returns (bytes32)
    {
        bytes32 domain = keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256(bytes(name)),
                keccak256("1"),
                block.chainid,
                verifyingContract
            )
        );
        return keccak256(abi.encodePacked("\x19\x01", domain, structHash));
    }

    function _compact(uint256 pk, bytes32 digest) internal pure returns (bytes32 r, bytes32 vs) {
        (uint8 v, bytes32 rr, bytes32 s_) = vm.sign(pk, digest);
        r = rr;
        vs = s_ | bytes32(uint256(v - 27) << 255);
    }

    /// @dev Committer side word, revealer side word and the revealer's slot-reveal signature.
    function _signSlotTurn(string memory name, address target, bytes32 key, uint256 turnId, uint256 a, uint256 b)
        internal
        view
        returns (uint256 committer, uint256 revealer, bytes32 r, bytes32 vs)
    {
        bool even = turnId % 2 == 0;
        (committer, revealer) = even ? (a, b) : (b, a);
        bytes32 structHash = SignedCommitLib.hashDualSignedSlotReveal(
            SignedCommitLib.DualSignedSlotReveal({
                battleKey: key,
                turnId: uint64(turnId),
                committerMovesHash: keccak256(abi.encodePacked(committer)),
                revealerSidePacked: revealer
            })
        );
        (r, vs) = _compact(even ? P1_PK : P0_PK, _digest(name, target, structHash));
    }

    function _legacyPvpStartCd(bytes32 pairHash, MockOnBattleEndHook h) internal view returns (bytes memory) {
        IEngineHook[] memory hooks = new IEngineHook[](1);
        hooks[0] = h;
        Battle memory b = _battle();
        b.moveManager = BUILTIN_DUAL_SIGNED_MANAGER;
        b.matchmaker = legacyMaker;
        b.engineHooks = hooks;
        BattleOffer memory offer =
            BattleOffer({battle: b, pairHashNonce: legacy.pairHashNonces(pairHash), battleMode: BATTLE_MODE_DOUBLES});
        bytes32 digest = legacyMaker.hashTypedData(BattleOfferLib.hashBattleOfferForSigning(offer, 0));
        (uint8 v, bytes32 r, bytes32 s_) = vm.sign(P0_PK, digest);
        bytes[4] memory seatSigs;
        seatSigs[0] = abi.encodePacked(r, s_, v);
        return abi.encodeCall(legacyMaker.startGame, (offer, 0, seatSigs));
    }

    function _crPvpStartCd(MockOnBattleEndHook h) internal view returns (bytes memory) {
        CleanroomDoublesEngine.PvpOffer memory o = CleanroomDoublesEngine.PvpOffer({
            p0: p0, p1: p1, p0Team: 0, p1Team: 0, endHook: address(h), nonce: uint64(dce.offerNonces(p0))
        });
        bytes32 structHash = keccak256(
            abi.encode(
                keccak256("DoublesOffer(address p0,address p1,uint16 p0Team,uint16 p1Team,address endHook,uint64 nonce)"),
                o.p0,
                o.p1,
                o.p0Team,
                o.p1Team,
                o.endHook,
                o.nonce
            )
        );
        (bytes32 r, bytes32 vs) = _compact(P0_PK, _digest("CleanroomDoublesEngine", address(dce), structHash));
        return abi.encodeCall(dce.startDoublesPvpSigned, (6, o, r, vs));
    }

    function _crPvpGame(MockOnBattleEndHook h, uint256[] memory e)
        internal
        returns (uint256 cStart, uint256 cStartMega, uint256 cTurns, uint256 cTurnsMega, uint256 m, uint256 handle)
    {
        cStart = _tx(p1, address(dce), _crPvpStartCd(h));
        cStartMega = lastMega;
        handle = (6 << 16) | dce.offerNonces(p0);
        vm.warp(vm.getBlockTimestamp() + 1);
        for (uint256 i; i * 2 < e.length && dce.results(handle) == 0; i++) {
            (uint256 c, uint256 rv, bytes32 r, bytes32 vs) =
                _signSlotTurn("CleanroomDoublesEngine", address(dce), bytes32(handle), i, e[2 * i], e[2 * i + 1]);
            cTurns += _tx(
                i % 2 == 0 ? p0 : p1, address(dce), abi.encodeCall(dce.submitSlotTurnAndExecute, (handle, c, rv, r, vs))
            );
            cTurnsMega += lastMega;
            m++;
        }
        if (dce.results(handle) == 0) {
            vm.prank(p0);
            dce.forfeitPvp(handle); // a script the clean room has not finished still frees the region
        }
    }

    function test_doublesPvpEndToEnd() public {
        (uint256[] memory e,) = _script(7);
        MockOnBattleEndHook h = new MockOnBattleEndHook();
        address[] memory makers = new address[](1);
        makers[0] = address(legacyMaker);
        vm.prank(p0);
        legacy.updateMatchmakers(makers, new address[](0));
        vm.prank(p1);
        legacy.updateMatchmakers(makers, new address[](0));

        // ---- legacy ----
        (bytes32 key, bytes32 pairHash) = legacy.computeBattleKey(p0, p1);
        bytes memory cd = _legacyPvpStartCd(pairHash, h);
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

        // ---- clean room: one unmeasured game recycles region 6 (legacy reuses its storage key too) ----
        _crPvpGame(h, e);
        (uint256 cStart, uint256 cStartMega, uint256 cTurns, uint256 cTurnsMega, uint256 m, uint256 handle) =
            _crPvpGame(h, e);
        uint256 cWinner = dce.results(handle) & 0xFF;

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
