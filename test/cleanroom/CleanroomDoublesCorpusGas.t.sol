// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import "../../src/Constants.sol";
import "../../src/Structs.sol";
import {console} from "forge-std/console.sol";
import {IEngineHook} from "../../src/IEngineHook.sol";
import {IRuleset} from "../../src/IRuleset.sol";
import {ITeamRegistry} from "../../src/game-layer/ITeamRegistry.sol";
import {IMatchmaker} from "../../src/matchmaker/IMatchmaker.sol";
import {IRandomnessOracle} from "../../src/rng/IRandomnessOracle.sol";
import {CleanroomDoublesEngine} from "../../src/cleanroom/CleanroomDoublesEngine.sol";
import {GasMeasure} from "../abstract/GasMeasure.sol";
import {CleanroomReplayBase, IKitPublisher} from "./CleanroomReplayBase.sol";
import {ReplaySnapshot} from "./LegacyReplayBase.sol";
import {ReplayData} from "./ReplayData.sol";

/// @notice Doubles twin of CleanroomCorpusGasTest: CORPUS_GAMES seeded doubles games (default 24) with
///         random teams drawn from all 16 species (default move sets) and legal random slot moves aimed
///         at live opposing slots, generated on the legacy Engine (80-turn cap, then a forfeit), then
///         measured in the PvE shape: legacy startBattleWithMode(DOUBLES) + one executeBatchedSlotTurns
///         on a recycled key, against the clean-room doubles shell's single stateless tx.
///         Default profile: `forge test --match-path test/cleanroom/CleanroomDoublesCorpusGas.t.sol -vv`.
contract CleanroomDoublesCorpusGasTest is CleanroomReplayBase, GasMeasure, IMatchmaker {
    uint256 constant MAX_TURNS = 80;
    CleanroomDoublesEngine dce;
    uint256 lastMega;

    function setUp() public virtual {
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

    function _rand(uint256 seed, uint256 salt) internal pure returns (uint256) {
        return uint256(keccak256(abi.encode(seed, salt)));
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
        uint256 opp = (side ^ 1) * 2 + ((r >> 32) & 1);
        if (act[opp] == 0xFF || st.ko[(side ^ 1) * 4 + act[opp]]) {
            opp ^= 1;
        }
        return ((r >> 16) % 4) | ((((r >> 24) % 4) | ((uint256(1) << opp) << 12)) << 8);
    }

    function _generate(uint256 seed) internal returns (uint256[] memory entries) {
        (bytes32 key,) = legacy.computeBattleKey(p0, p1);
        legacy.startBattleWithMode(_battle(), BATTLE_MODE_DOUBLES);
        uint256[] memory buf = new uint256[](MAX_TURNS * 2);
        uint256 n;
        ReplaySnapshot memory st = _legacySnapshot(key);
        bool finished;
        for (uint256 t; t < MAX_TURNS; t++) {
            uint256[4] memory act = legacy.getActiveSlots(key);
            uint256 flag = legacy.getBattleContext(key).playerSwitchForTurnFlag;
            uint256 r = _rand(seed, 1000 + t);
            uint256[2] memory side;
            for (uint256 s; s < 4; s++) {
                bool forced = flag != 2 && (flag & (1 << s)) != 0;
                side[s >> 1] |= _limb(_rand(r, s), st, act, s, forced || st.turnId == 0) << ((s & 1) * 24);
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

    function test_doublesCorpusGas() public virtual {
        uint256 games = vm.envOr("CORPUS_GAMES", uint256(24));
        uint256 lTotal;
        uint256 cTotal;
        uint256 lTotalMega;
        uint256 cTotalMega;
        uint256 turns;
        uint256 best = type(uint256).max;
        uint256 worst;
        for (uint256 g; g < games; g++) {
            uint256 seed = _rand(0xD0B1E5, g);
            _team(seed, 0, p0);
            _team(seed, 1, p1);
            vm.warp(vm.getBlockTimestamp() + 1);
            uint256[] memory e = _generate(seed);

            (bytes32 key,) = legacy.computeBattleKey(p0, p1);
            uint256 ls = _tx(
                address(this), address(legacy), abi.encodeCall(legacy.startBattleWithMode, (_battle(), BATTLE_MODE_DOUBLES))
            );
            uint256 lsMega = lastMega;
            uint256 lb = _tx(address(this), address(legacy), abi.encodeCall(legacy.executeBatchedSlotTurns, (key, e)));
            uint256 lbMega = lastMega;
            if (legacy.getBattleContext(key).winnerIndex == 2) {
                vm.prank(p0);
                legacy.forfeit(key);
            }

            uint256 c = _tx(p0, address(dce), abi.encodeCall(dce.playDoublesRaw, (cpu, 0, e)));
            uint256 cMega = lastMega;

            lTotal += ls + lb;
            lTotalMega += lsMega + lbMega;
            cTotal += c;
            cTotalMega += cMega;
            turns += e.length / 2;
            uint256 ratio = c * 10000 / (ls + lb);
            if (ratio < best) best = ratio;
            if (ratio > worst) worst = ratio;
            if (vm.envOr("CORPUS_LOG", false)) {
                console.log("game / turns", g, e.length / 2);
                console.log("   legacy / clean-room", ls + lb, c);
            }
        }
        console.log("=== Doubles corpus: random teams over all 16 species, legal random slot moves ===");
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
