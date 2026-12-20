// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {Test} from "forge-std/Test.sol";

import "../src/Constants.sol";
import {Engine} from "../src/Engine.sol";
import {MonStateIndexName, Type} from "../src/Enums.sol";
import {IRuleset} from "../src/IRuleset.sol";
import {Battle, BattleConfigView, EffectInstance, Mon, MonState, MonStats} from "../src/Structs.sol";
import {IEffect} from "../src/effects/IEffect.sol";
import {BlessedStatus} from "../src/effects/status/BlessedStatus.sol";
import {BurnStatus} from "../src/effects/status/BurnStatus.sol";
import {FrostbiteStatus} from "../src/effects/status/FrostbiteStatus.sol";
import {IMatchmaker} from "../src/matchmaker/IMatchmaker.sol";

import {defaultBattle} from "./abstract/SlotWire.sol";
import {ChaosDamage, ChaosEverything, ChaosMove, ChaosRounds, ChaosSwitches} from "./mocks/ChaosKit.sol";
import {TestTeamRegistry} from "./mocks/TestTeamRegistry.sol";

/// @notice Random battles played three ways at once: as dealt, with the sides swapped, and in one batch. The
///         swapped battle must stay the exact mirror of the first after every turn, and the batch must end
///         where the turn-by-turn battle does. The second game of each run reuses the first one's storage.
/// @dev No move reads the rng, so only a speed tie could tell the sides apart; a game stops at one.
contract BattleMirrorTest is Test {
    address constant ALICE = address(0x1);
    address constant BOB = address(0x2);
    uint256 constant TEAM = 3;
    uint256 constant TURNS = 24;

    Engine straight;
    Engine mirror;
    Engine batch;
    TestTeamRegistry registry;
    TestTeamRegistry mirrorRegistry;
    uint256[] moves;
    uint256[] entries;

    function setUp() public {
        registry = new TestTeamRegistry();
        mirrorRegistry = new TestTeamRegistry();
        straight = _engine();
        mirror = _engine();
        batch = _engine();

        IEffect[] memory effects = new IEffect[](4);
        effects[0] = new ChaosEverything();
        effects[1] = new ChaosRounds();
        effects[2] = new ChaosSwitches();
        effects[3] = new ChaosDamage();
        IEffect[] memory statuses = new IEffect[](3);
        statuses[0] = new BurnStatus();
        statuses[1] = new FrostbiteStatus();
        statuses[2] = new BlessedStatus();
        for (uint32 i; i < 4; ++i) {
            // Priorities straddle a switch's; stamina costs 0-3.
            moves.push(uint256(uint160(address(new ChaosMove(effects, statuses, i, i == 3 ? 7 : 2 + i)))));
        }
    }

    function _engine() internal returns (Engine engine) {
        engine = new Engine(GAME_MOVES_PER_MON);
        address[] memory makers = new address[](1);
        makers[0] = address(this);
        vm.prank(ALICE);
        engine.updateMatchmakers(makers, new address[](0));
        vm.prank(BOB);
        engine.updateMatchmakers(makers, new address[](0));
    }

    /// forge-config: default.fuzz.runs = 50
    /// forge-config: fast.fuzz.runs = 50
    function testFuzz_singlesMirrorAndBatch(uint256 seed) public {
        _play(BATTLE_MODE_SINGLES, seed);
        _play(BATTLE_MODE_SINGLES, ~seed);
    }

    /// forge-config: default.fuzz.runs = 50
    /// forge-config: fast.fuzz.runs = 50
    function testFuzz_doublesMirrorAndBatch(uint256 seed) public {
        _play(BATTLE_MODE_DOUBLES, seed);
        _play(BATTLE_MODE_DOUBLES, ~seed);
    }

    // --- one game -----------------------------------------------------------

    function _play(uint8 mode, uint256 seed) internal {
        Mon[] memory a = _roster(seed, 0);
        Mon[] memory b = _roster(seed, 1);
        bytes32 key = _start(straight, registry, a, b, mode);
        bytes32 mirrorKey = _start(mirror, mirrorRegistry, b, a, mode);
        bytes32 batchKey = _start(batch, registry, a, b, mode);
        delete entries;

        for (uint256 turn; turn < TURNS; ++turn) {
            uint256 flag = _flag(straight, key);
            (uint256 side0, uint256 side1) =
                (_choose(key, mode, flag, 0, seed, turn), _choose(key, mode, flag, 1, seed, turn));
            uint104 salt = uint104(turn + 1);
            if (mode == BATTLE_MODE_SINGLES) {
                _singles(straight, key, flag, side0, side1, salt);
                _singles(mirror, mirrorKey, flag == 2 ? 2 : flag ^ 1, _flip(side1), _flip(side0), salt);
                entries.push(side0 | (uint256(salt) << 24) | (side1 << 128) | (uint256(salt) << 152));
            } else {
                uint256 s = uint256(salt) << 48;
                straight.executeWithSlotMoves(key, side0 | s, side1 | s);
                mirror.executeWithSlotMoves(mirrorKey, _flip(side1) | s, _flip(side0) | s);
                entries.push(side0 | s);
                entries.push(side1 | s);
            }
            straight.resetCallContext();
            mirror.resetCallContext();

            bool over = straight.getWinner(key) != address(0);
            if (!over && _speedTie(key)) {
                break;
            }
            _assertMirrored(key, mirrorKey, over, seed, turn);
            if (over) {
                break;
            }
        }

        if (mode == BATTLE_MODE_SINGLES) {
            batch.executeBatchedTurns(batchKey, entries);
        } else {
            batch.executeBatchedSlotTurns(batchKey, entries);
        }
        batch.resetCallContext();
        assertEq(batch.getWinner(batchKey), straight.getWinner(key), "batched winner");
        if (straight.getWinner(key) == address(0)) {
            for (uint256 side; side < 2; ++side) {
                assertEq(
                    keccak256(abi.encode(batch.getMonStatesForSide(batchKey, side))),
                    keccak256(abi.encode(straight.getMonStatesForSide(key, side))),
                    "batched state"
                );
            }
            // Frees the storage for the next game.
            vm.startPrank(ALICE);
            straight.forfeit(key);
            mirror.forfeit(mirrorKey);
            batch.forfeit(batchKey);
            vm.stopPrank();
        }
    }

    function _start(Engine engine, TestTeamRegistry teams, Mon[] memory a, Mon[] memory b, uint8 mode)
        internal
        returns (bytes32 key)
    {
        teams.setTeam(ALICE, a);
        teams.setTeam(BOB, b);
        Battle memory battle = defaultBattle(ALICE, BOB, teams, address(this), IMatchmaker(address(this)));
        battle.ruleset = IRuleset(INLINE_STAMINA_REGEN_RULESET);
        (key,) = engine.computeBattleKey(ALICE, BOB);
        engine.startBattleWithMode(battle, mode);
    }

    function _roster(uint256 seed, uint256 side) internal view returns (Mon[] memory team) {
        uint16[6] memory speeds = [uint16(1013), 709, 1511, 853, 607, 1201]; // Far enough apart to stay distinct
        team = new Mon[](TEAM);
        for (uint256 i; i < TEAM; ++i) {
            uint256 r = uint256(keccak256(abi.encode(seed, side, i)));
            team[i] = Mon({
                stats: MonStats({
                    hp: uint32(60 + r % 90),
                    stamina: 5,
                    speed: speeds[(side * TEAM + i + seed % 6) % 6],
                    attack: 100,
                    defense: 100,
                    specialAttack: 100,
                    specialDefense: 100,
                    type1: Type.Fire,
                    type2: Type.None,
                    critBonus: 0
                }),
                ability: 0,
                moves: moves
            });
        }
    }

    function _singles(Engine engine, bytes32 key, uint256 flag, uint256 m0, uint256 m1, uint104 salt) internal {
        if (flag == 2) {
            engine.executeWithMoves(key, uint8(m0), salt, uint16(m0 >> 8), uint8(m1), salt, uint16(m1 >> 8));
        } else {
            uint256 m = flag == 0 ? m0 : m1;
            engine.executeWithSingleMove(key, uint8(m), salt, uint16(m >> 8));
        }
    }

    // --- choices ------------------------------------------------------------

    /// @dev One side's moves as wire lanes, [move 8 | extra 16] per slot.
    function _choose(bytes32 key, uint8 mode, uint256 flag, uint256 side, uint256 seed, uint256 turn)
        internal
        view
        returns (uint256 packed)
    {
        uint256 slots = mode == BATTLE_MODE_SINGLES ? 1 : 2;
        uint256 taken = type(uint256).max;
        for (uint256 i; i < slots; ++i) {
            uint256 r = uint256(keccak256(abi.encode(seed, turn, side, i)));
            bool mustSwitch = turn == 0 || (flag & 0x80 != 0 ? flag >> (side * 2 + i) & 1 != 0 : flag == side);
            uint256 lane;
            if (mustSwitch || r % 100 < 12) {
                uint256 pick = turn == 0 ? i : _bench(key, side, taken, r >> 8);
                taken = pick;
                lane = SWITCH_MOVE_INDEX | (pick << 8);
            } else if (r % 100 < 22) {
                lane = NO_OP_MOVE_INDEX;
            } else {
                // Any slot but its own; singles ignores the nibble and targets the opposing active.
                uint256 target = (side * 2 + i + 1 + (r >> 8) % 3) % 4;
                uint256 extra = ((r >> 16) & 0xFFF) | (1 << (TARGET_BITS_SHIFT + target));
                lane = ((r >> 32) % 4) | (extra << 8);
            }
            packed |= lane << (i * 24);
        }
    }

    /// @dev A living benched mon, not `taken` by the other slot; mon 0 (a refused switch) when there's none.
    function _bench(bytes32 key, uint256 side, uint256 taken, uint256 r) internal view returns (uint256) {
        uint256[4] memory actives = straight.getActiveSlots(key);
        for (uint256 n; n < TEAM; ++n) {
            uint256 mon = (r + n) % TEAM;
            bool onField = actives[side * 2] == mon || actives[side * 2 + 1] == mon;
            if (!onField && mon != taken && straight.getKOBitmap(key, side) >> mon & 1 == 0) {
                return mon;
            }
        }
        return 0;
    }

    /// @dev The same lanes with every target moved to the other side of the field.
    function _flip(uint256 packed) internal pure returns (uint256 out) {
        for (uint256 i; i < 2; ++i) {
            uint256 lane = packed >> (i * 24) & 0xFFFFFF;
            uint256 bits = lane >> 20;
            out |= ((lane & 0xFFFFF) | (((bits & 3) << 2 | bits >> 2) << 20)) << (i * 24);
        }
    }

    // --- checks -------------------------------------------------------------

    function _flag(Engine engine, bytes32 key) internal view returns (uint256) {
        return engine.getBattleContext(key).playerSwitchForTurnFlag;
    }

    function _speedTie(bytes32 key) internal view returns (bool) {
        int32[6] memory speeds;
        for (uint256 i; i < 6; ++i) {
            speeds[i] = straight.getMonCurrentValue(key, i / TEAM, i % TEAM, MonStateIndexName.Speed);
            for (uint256 j; j < i; ++j) {
                if (speeds[i] == speeds[j]) {
                    return true;
                }
            }
        }
        return false;
    }

    function _assertMirrored(bytes32 key, bytes32 mirrorKey, bool over, uint256 seed, uint256 turn) internal view {
        string memory at = string.concat("seed ", vm.toString(seed), " turn ", vm.toString(turn));
        if (over) {
            // A finished battle's storage is released; only the result is left to compare.
            assertEq(mirror.getWinner(mirrorKey), straight.getWinner(key) == ALICE ? BOB : ALICE, at);
            return;
        }
        assertEq(mirror.getWinner(mirrorKey), address(0), at);
        uint256 flag = _flag(straight, key);
        uint256 want = flag == 2 ? 2 : flag < 2 ? flag ^ 1 : 0x80 | (flag & 3) << 2 | (flag >> 2 & 3);
        assertEq(_flag(mirror, mirrorKey), want, at);

        (BattleConfigView memory s,) = straight.getBattle(key);
        (BattleConfigView memory m,) = mirror.getBattle(mirrorKey);
        assertEq(keccak256(abi.encode(s.globalEffects)), keccak256(abi.encode(m.globalEffects)), at);
        uint256[4] memory actives = straight.getActiveSlots(key);
        uint256[4] memory mirrorActives = mirror.getActiveSlots(mirrorKey);
        for (uint256 side; side < 2; ++side) {
            uint256 other = side ^ 1;
            assertEq(actives[side * 2], mirrorActives[other * 2], at);
            assertEq(actives[side * 2 + 1], mirrorActives[other * 2 + 1], at);
            assertEq(_side(s, side), _side(m, other), at);
            _assertConsistent(key, s, side, at);
        }
    }

    function _side(BattleConfigView memory v, uint256 side) internal pure returns (bytes32) {
        uint32 statuses = uint32(v.monStatusLanes >> (side * 32));
        return side == 0
            ? keccak256(abi.encode(v.monStates[0], v.p0Effects, v.p0StatBoosts, statuses))
            : keccak256(abi.encode(v.monStates[1], v.p1Effects, v.p1StatBoosts, statuses));
    }

    /// @dev The Engine's summaries agree with what they summarise.
    function _assertConsistent(bytes32 key, BattleConfigView memory v, uint256 side, string memory at) internal view {
        uint256 kos;
        for (uint256 mon; mon < TEAM; ++mon) {
            MonState memory state = v.monStates[side][mon];
            kos |= (state.isKnockedOut ? 1 : 0) << mon;
            bool dead = int32(v.teams[side][mon].stats.hp)
                    + (state.hpDelta == CLEARED_MON_STATE_SENTINEL ? int32(0) : state.hpDelta) <= 0;
            assertEq(state.isKnockedOut, dead, at);

            uint256 class;
            uint16 steps;
            EffectInstance[] memory effects = side == 0 ? v.p0Effects[mon] : v.p1Effects[mon];
            for (uint256 i; i < effects.length; ++i) {
                steps |= effects[i].stepsBitmap;
                uint256 c = effects[i].stepsBitmap >> STATUS_CLASS_SHIFT & STATUS_CLASS_MASK;
                assertTrue(c == 0 || class == 0, at);
                class |= c;
            }
            assertEq(v.monStatusLanes >> ((side * 8 + mon) * 4) & 0xF, class, at);
            assertEq(uint16(v.playerEffectStepsByMon >> ((side * 8 + mon) * 16)), steps, at);
        }
        assertEq(straight.getKOBitmap(key, side), kos, at);
    }
}
