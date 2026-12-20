// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import "../src/Constants.sol";
import {Engine} from "../src/Engine.sol";
import {MonStateIndexName, MoveClass, Type} from "../src/Enums.sol";
import {IEngine} from "../src/IEngine.sol";
import {IRuleset} from "../src/IRuleset.sol";
import {Battle, BattleConfigView, EffectInstance, Mon, MonStats} from "../src/Structs.sol";
import {BasicEffect} from "../src/effects/BasicEffect.sol";
import {BlessedStatus} from "../src/effects/status/BlessedStatus.sol";
import {BurnStatus} from "../src/effects/status/BurnStatus.sol";
import {SleepStatus} from "../src/effects/status/SleepStatus.sol";
import {IRunRewards} from "../src/game-layer/IRunRewards.sol";
import {MoveStreamLib} from "../src/lib/MoveStreamLib.sol";
import {SubGameLib} from "../src/lib/SubGameLib.sol";
import {IMatchmaker} from "../src/matchmaker/IMatchmaker.sol";
import {StandardAttack} from "../src/moves/StandardAttack.sol";
import {ATTACK_PARAMS} from "../src/moves/StandardAttackStructs.sol";

import {defaultBattle, sideWord, targetBits} from "./abstract/SlotWire.sol";
import {SubGameEngine, SubGameHelper} from "./abstract/SubGameHelper.sol";
import {DummyStatus} from "./mocks/DummyStatus.sol";
import {EffectAbility} from "./mocks/EffectAbility.sol";
import {RawDamageMove} from "./mocks/RawDamageMove.sol";
import {SkipTurnMove} from "./mocks/SkipTurnMove.sol";
import {TestTeamRegistry} from "./mocks/TestTeamRegistry.sol";
import {TestTypeCalculator} from "./mocks/TestTypeCalculator.sol";

contract RecordingRewards is IRunRewards {
    address[] public players;
    uint256[] public wins;

    function settleRun(address player, uint256 battlesWon) external {
        players.push(player);
        wins.push(battlesWon);
    }

    function count() external view returns (uint256) {
        return wins.length;
    }
}

/// @dev Tries to start another sub-game from inside one.
contract ReenterEffect is BasicEffect {
    function getStepsBitmap() external pure override returns (uint32) {
        return 0x01;
    }

    function onApply(IEngine engine, bytes32, uint256, bytes32, uint256, uint256, uint256)
        public
        override
        returns (bytes32, bool)
    {
        uint256[2] memory rosters;
        Engine(address(engine)).playSubGame(0, rosters, new uint256[](0), "");
        return (0, false);
    }
}

contract SubGameTest is SubGameHelper {
    SubGameEngine engine;
    RecordingRewards rewards;
    BurnStatus burn;
    SleepStatus sleep;
    BlessedStatus bless;
    DummyStatus marker;

    uint256 ko; // Deals a full HP bar
    uint256 chip; // Deals 30
    uint256[2] rosters;

    uint8 constant SINGLES = BATTLE_MODE_SINGLES;
    uint8 constant DOUBLES = BATTLE_MODE_DOUBLES;
    uint8 constant SW = SWITCH_MOVE_INDEX;
    uint8 constant NOOP = NO_OP_MOVE_INDEX;
    uint256 constant RESET = SubGameLib.FLAG_RESET;
    uint256 constant FINAL = SubGameLib.FLAG_FINAL;

    function setUp() public {
        engine = new SubGameEngine();
        rewards = new RecordingRewards();
        burn = new BurnStatus();
        sleep = new SleepStatus();
        bless = new BlessedStatus();
        marker = new DummyStatus();
        ko = uint256(uint160(address(new RawDamageMove(int32(HP)))));
        chip = uint256(uint160(address(new RawDamageMove(30))));
        rosters = [uint256(0xA), uint256(0xB)];
        vm.startPrank(PLAYER);
    }

    // --- scripts ------------------------------------------------------------

    /// @dev `n` default mons per side: the player's are faster, and every mon has [ko, chip].
    function _setTeams(uint256 p0, uint256 p1) internal {
        for (uint256 i; i < p0; ++i) {
            _setMon(0, i, _stats(HP, 5, 20), 0, ko, chip);
        }
        _setFoes(p1);
    }

    function _setFoes(uint256 n) internal {
        for (uint256 i; i < n; ++i) {
            _setMon(1, i, _stats(HP, 5, 10), 0, ko, chip);
        }
    }

    function _play(uint8 mode, uint256 flags, uint256 p0Size, uint256 p1Size) internal returns (bytes32 key) {
        key = _heldKey(PLAYER);
        engine.playSubGame(_header(address(rewards), mode, flags, p0Size, p1Size), rosters, patch, stream);
        _clear();
    }

    /// @dev The one battle key all of a player's sub-games are played on.
    function _heldKey(address player) internal pure returns (bytes32) {
        return bytes32(uint256(uint160(player)));
    }

    /// @dev The id events give PLAYER's `number`th sub-game.
    function _eventId(uint256 number) internal pure returns (bytes32) {
        return bytes32((number << 160) | uint256(uint160(PLAYER)));
    }

    function _partial(uint256 flags, uint256 p0Size, uint256 p1Size) internal returns (bytes32 key) {
        key = engine.playPartial(_header(address(rewards), SINGLES, flags, p0Size, p1Size), patch, stream);
        _clear();
    }

    /// @dev The player's lead `lead` KOs foes 0..n-1 in order.
    function _sweep(uint8 lead, uint256 n) internal {
        _singlesTurn(SW, lead, SW, 0);
        for (uint256 i; i < n; ++i) {
            _singlesTurn(0, targetBits(2), NOOP, 0);
            if (i + 1 < n) {
                _singlesTurn(NOOP, 0, SW, uint16(i + 1));
            }
        }
    }

    function _winFirst() internal returns (bytes32) {
        _setTeams(2, 1);
        _sweep(0, 1);
        return _play(SINGLES, RESET, 2, 1);
    }

    function _state(bytes32 key, uint256 side, uint256 lane, MonStateIndexName f) internal view returns (int32) {
        return engine.getMonStateForBattle(key, side, lane, f);
    }

    function _hp(bytes32 key, uint256 side, uint256 lane) internal view returns (int32) {
        return _state(key, side, lane, MonStateIndexName.Hp);
    }

    function _battlesWon() internal view returns (uint256 won) {
        (, won,,) = engine.runs(PLAYER);
    }

    // --- starting and playing -----------------------------------------------

    function test_sizesMayDiffer() public {
        for (uint256 p0 = 1; p0 <= 4; ++p0) {
            uint256 p1 = 5 - p0;
            _setTeams(p0, p1);
            _sweep(0, p1);
            bytes32 key = _play(SINGLES, RESET, p0, p1);
            assertEq(engine.getWinner(key), PLAYER);
            assertEq(engine.getKOBitmap(key, 1), (1 << p1) - 1);
        }
    }

    /// @dev Events number every sub-game, across runs, though they share a battle key.
    function test_completionEvent() public {
        for (uint256 i; i < 3; ++i) {
            bool fresh = i != 1;
            if (fresh) {
                _setTeams(2, 1);
            } else {
                _setFoes(1);
            }
            _sweep(0, 1);
            bytes32 id = _eventId(i + 1);
            vm.expectEmit(address(engine));
            emit Engine.SubGameComplete(
                id,
                PLAYER,
                (fresh ? 0 : 1) | (uint256(fresh ? RESET : 0) << 24) | (2 << 32) | (1 << 40),
                0xA,
                0xB,
                abi.encodePacked(PLAYER, stream)
            );
            _play(SINGLES, fresh ? RESET : 0, 2, 1);
        }
    }

    function test_aRunOutlasts255Wins() public {
        _setTeams(1, 1);
        _sweep(0, 1);
        _play(SINGLES, RESET, 1, 1);
        for (uint256 i; i < 255; ++i) {
            _setFoes(1);
            _sweep(0, 1);
            _play(SINGLES, 0, 1, 1);
        }
        assertEq(_battlesWon(), 256);
    }

    /// @dev The late boundary has to fall between two ops.
    function test_lateOpsMustNotSplitAnOp() public {
        _setTeams(1, 1);
        uint256 header = _header(address(0), SINGLES, RESET, 1, 1) | (uint256(3) << 192);
        _sweep(0, 1);
        vm.expectRevert(SubGameLib.InvalidOp.selector);
        engine.playSubGame(header, rosters, patch, stream);
    }

    function test_turnsPastTheWinAreNotReported() public {
        _setTeams(1, 1);
        _sweep(0, 1);
        bytes memory played = stream;
        _singlesTurn(NOOP, 0, NOOP, 0);
        vm.expectEmit(address(engine));
        emit Engine.SubGameComplete(
            _eventId(1), PLAYER, (RESET << 24) | (1 << 32) | (1 << 40), 0xA, 0xB, abi.encodePacked(PLAYER, played)
        );
        _play(SINGLES, RESET, 1, 1);
    }

    function test_unfinishedGameReverts() public {
        bytes32 first = _winFirst();
        _setFoes(1);
        _singlesTurn(SW, 0, SW, 0);
        vm.expectRevert(Engine.UnfinishedSubGame.selector);
        engine.playSubGame(_header(address(0), SINGLES, 0, 2, 1), rosters, patch, stream);
        // The checkpoint is untouched.
        assertEq(engine.getWinner(first), PLAYER);
        assertEq(_battlesWon(), 1);
    }

    function test_finishedSubGameStaysReadableUntilTheNext() public {
        bytes32 key = _winFirst();
        (BattleConfigView memory view_,) = engine.getBattle(key);
        assertEq(view_.teams[0][1].stats.speed, 20);
        assertEq(engine.getWinner(key), PLAYER);
        _setFoes(1);
        assertEq(_partial(0, 2, 1), key);
        assertEq(engine.getWinner(key), address(0));
        assertEq(engine.getTurnIdForBattleState(key), 0);
    }

    function test_heldKeyIsPerPlayer() public {
        bytes32 key = _winFirst();
        vm.startPrank(address(0xB0B));
        _setTeams(1, 1);
        _sweep(0, 1);
        engine.playSubGame(_header(address(0), SINGLES, RESET, 1, 1), rosters, patch, stream);
        assertEq(engine.getWinner(_heldKey(address(0xB0B))), address(0xB0B));
        assertEq(engine.getWinner(key), PLAYER);
    }

    /// @dev Nobody can hand the held key to the pool ordinary battles draw from.
    function test_heldKeyCannotBeEnded() public {
        bytes32 key = _heldKey(PLAYER);
        vm.warp(vm.getBlockTimestamp() + MAX_BATTLE_DURATION + 2);
        for (uint256 i; i < 2; ++i) {
            vm.expectRevert(Engine.GameAlreadyOver.selector);
            engine.end(key);
            vm.expectRevert(Engine.GameAlreadyOver.selector);
            engine.forfeit(key);
            _winFirst();
        }
    }

    function test_noOtherEntrypointCanDriveASubGame() public {
        bytes32 key = _winFirst();
        vm.expectRevert(Engine.WrongCaller.selector);
        engine.executeWithMoves(key, 0, 0, 0, 0, 0, 0);
        _setFoes(1);
        key = _partial(0, 2, 1);
        vm.expectRevert(Engine.WrongCaller.selector);
        engine.executeWithMoves(key, 0, 0, 0, 0, 0, 0);
        vm.expectRevert(Engine.NotBuiltInManager.selector);
        engine.submitTurnMoves(key, 0, 0, 0);
    }

    /// @dev The same teams and turns give the same battle on the registry path.
    function test_matchesAnOrdinaryBattle() public {
        uint256 attack = uint256(
            uint160(
                address(
                    new StandardAttack(
                        address(this),
                        new TestTypeCalculator(),
                        ATTACK_PARAMS({
                            BASE_POWER: 25,
                            STAMINA_COST: 1,
                            ACCURACY: 80,
                            PRIORITY: DEFAULT_PRIORITY,
                            MOVE_TYPE: Type.Fire,
                            EFFECT_ACCURACY: 40,
                            MOVE_CLASS: MoveClass.Physical,
                            CRIT_RATE: 30,
                            VOLATILITY: 10,
                            NAME: "Attack",
                            EFFECT: burn
                        })
                    )
                )
            )
        );
        MonStats memory stats = _stats(HP, 5, 20);
        _setMon(0, 0, stats, 0, attack, 0);
        _setMon(1, 0, stats, 0, attack, 0);
        _singlesTurn(SW, 0, SW, 0);
        for (uint256 i; i < 12; ++i) {
            _singlesTurn(0, targetBits(2), 0, targetBits(0));
        }

        Mon[] memory team = new Mon[](1);
        team[0] = Mon({stats: stats, ability: 0, moves: new uint256[](1)});
        team[0].moves[0] = attack;
        TestTeamRegistry registry = new TestTeamRegistry();
        registry.setTeam(PLAYER, team);
        registry.setTeam(address(0xC), team);
        address[] memory makers = new address[](1);
        makers[0] = PLAYER;
        engine.updateMatchmakers(makers, new address[](0));
        vm.startPrank(address(0xC));
        engine.updateMatchmakers(makers, new address[](0));
        vm.startPrank(PLAYER);
        Battle memory battle = defaultBattle(PLAYER, address(0xC), registry, PLAYER, IMatchmaker(PLAYER));
        battle.ruleset = IRuleset(INLINE_STAMINA_REGEN_RULESET);
        (bytes32 ordinary,) = engine.computeBattleKey(PLAYER, address(0xC));
        engine.startBattle(battle);
        bytes memory moves = stream;
        this.playOrdinary(ordinary, moves);

        bytes32 key = _play(SINGLES, RESET, 1, 1);
        assertEq(engine.getWinner(key) == PLAYER, engine.getWinner(ordinary) == PLAYER);
        assertEq(engine.getTurnIdForBattleState(key), engine.getTurnIdForBattleState(ordinary));
        for (uint256 side; side < 2; ++side) {
            assertEq(_lastHp[side], _hp(key, side, 0));
            assertEq(_lastStamina[side], _state(key, side, 0, MonStateIndexName.Stamina));
        }
    }

    int32[2] _lastHp;
    int32[2] _lastStamina;

    function playOrdinary(bytes32 key, bytes calldata moves) external {
        bytes32 storageKey = engine.getStorageKey(key);
        uint256[] memory entries = new uint256[](moves.length / MoveStreamLib.SINGLES_TURN_BYTES);
        for (uint256 i; i < entries.length; ++i) {
            entries[i] = MoveStreamLib.singlesEntry(moves, i);
        }
        vm.startPrank(PLAYER);
        engine.executeBatchedTurns(key, entries);
        // The finished battle's state outlives its key mapping.
        for (uint256 side; side < 2; ++side) {
            _lastHp[side] = _hp(storageKey, side, 0);
            _lastStamina[side] = _state(storageKey, side, 0, MonStateIndexName.Stamina);
        }
    }

    function test_cannotBeReentered() public {
        _setTeams(1, 1);
        _addEffect(0, 0, address(new ReenterEffect()));
        _sweep(0, 1);
        vm.expectRevert(Engine.SubGameInProgress.selector);
        engine.playSubGame(_header(address(0), SINGLES, RESET, 1, 1), rosters, patch, stream);
    }

    // --- the boundary -------------------------------------------------------

    function test_hpStaminaAndKOsCarry() public {
        // Mon 0 takes a chip hit, then falls; mon 1 finishes the battle with a chip hit of its own.
        _setTeams(2, 1);
        _singlesTurn(SW, 0, SW, 0);
        _singlesTurn(NOOP, 0, 0, targetBits(0));
        _singlesTurn(SW, 1, NOOP, 0);
        _singlesTurn(NOOP, 0, 1, targetBits(0));
        _singlesTurn(0, targetBits(2), NOOP, 0);
        _setState(0, 1, SubGameLib.STATE_STAMINA, 0, -4);
        bytes32 first = _play(SINGLES, RESET, 2, 1);
        int32 stamina = _state(first, 0, 1, MonStateIndexName.Stamina);

        _setFoes(1);
        bytes32 key = _partial(0, 2, 1);
        assertEq(_hp(key, 0, 0), -int32(HP));
        assertEq(engine.getKOBitmap(key, 0), 1);
        assertEq(_hp(key, 0, 1), -30);
        assertEq(_state(key, 0, 1, MonStateIndexName.Stamina), stamina);
        assertLt(stamina, 0);
        // The opponent starts clean.
        assertEq(_hp(key, 1, 0), 0);
        assertEq(engine.getKOBitmap(key, 1), 0);
    }

    function test_statusCarriesWithItsOwnBoostOnly() public {
        _setTeams(2, 1);
        _addEffect(0, 0, address(marker));
        _addEffect(0, 0, address(burn));
        // A permanent boost that belongs to nobody's status: +50% attack.
        patch.push(_op(SubGameLib.OP_ADD_STAT_BOOST, 0, 0, 1 | (((50 << 8) | 2 | 1) << 8)));
        _sweep(0, 1);
        bytes32 first = _play(SINGLES, RESET, 2, 1);
        assertEq(_state(first, 0, 0, MonStateIndexName.Attack), -25); // 100 * 1.5 / 2
        (EffectInstance[] memory effects,) = engine.getEffects(first, 0, 0);
        assertEq(effects.length, 2);

        _setFoes(1);
        bytes32 key = _partial(0, 2, 1);
        (effects,) = engine.getEffects(key, 0, 0);
        assertEq(effects.length, 1);
        assertEq(address(effects[0].effect), address(burn));
        assertEq(_state(key, 0, 0, MonStateIndexName.Attack), -50);
        assertEq(engine.getMonStatusClass(key, 0, 0), 1);
    }

    function test_carriedBurnStillBurnsAndCures() public {
        _setTeams(1, 1);
        _addEffect(0, 0, address(marker));
        _addEffect(0, 0, address(burn));
        _sweep(0, 1);
        bytes32 first = _play(SINGLES, RESET, 1, 1);
        int32 hp = _hp(first, 0, 0);

        _setFoes(1);
        _singlesTurn(SW, 0, SW, 0);
        bytes32 key = _partial(0, 1, 1);
        assertEq(_hp(key, 0, 0), hp - int32(HP) / 16);

        // Curing it gives the attack back, so the boost still answers to the status that made it.
        _setFoes(1);
        patch.push(_op(SubGameLib.OP_CLEAR_STATUS, 0, 0, 0));
        key = _partial(0, 1, 1);
        assertEq(_state(key, 0, 0, MonStateIndexName.Attack), 0);
        assertEq(engine.getMonStatusClass(key, 0, 0), 0);
    }

    function test_abilityRegistersAgainAfterTheBoundary() public {
        uint256 ability = uint256(uint160(address(new EffectAbility(marker))));
        _setMon(0, 0, _stats(HP, 5, 20), ability, ko, chip);
        _setFoes(1);
        _sweep(0, 1);
        _play(SINGLES, RESET, 1, 1);

        _setFoes(1);
        bytes32 key = _partial(0, 1, 1);
        (EffectInstance[] memory effects,) = engine.getEffects(key, 0, 0);
        assertEq(effects.length, 0);

        _setFoes(1);
        _singlesTurn(SW, 0, SW, 0);
        key = _partial(0, 1, 1);
        (effects,) = engine.getEffects(key, 0, 0);
        assertEq(effects.length, 1);
    }

    function test_opponentSideAndGlobalsLeaveNothingBehind() public {
        _setTeams(1, 2);
        _addEffect(1, 1, address(burn));
        _addEffect(2, 0, address(marker));
        _sweep(0, 2);
        bytes32 first = _play(SINGLES, RESET, 1, 2);
        (EffectInstance[] memory effects,) = engine.getEffects(first, 2, 0);
        assertEq(effects.length, 1);

        _setFoes(2);
        bytes32 key = _partial(0, 1, 2);
        (effects,) = engine.getEffects(key, 2, 0);
        assertEq(effects.length, 0);
        for (uint256 lane; lane < 2; ++lane) {
            (effects,) = engine.getEffects(key, 1, lane);
            assertEq(effects.length, 0);
            assertEq(engine.getMonStatusClass(key, 1, lane), 0);
            assertEq(_hp(key, 1, lane), 0);
            assertEq(_state(key, 1, lane, MonStateIndexName.Attack), 0);
        }
        assertEq(engine.getKOBitmap(key, 1), 0);
    }

    function test_skipTurnDoesNotCarry() public {
        _setTeams(1, 1);
        _sweep(0, 1);
        _play(SINGLES, RESET, 1, 1);
        // Leave the flag set by stopping right after it lands.
        uint256 skip = uint256(
            uint160(address(new SkipTurnMove(SkipTurnMove.Args({TYPE: Type.Fire, STAMINA_COST: 0, PRIORITY: 0}))))
        );
        _setMon(1, 0, _stats(HP, 5, 10), 0, skip, 0);
        _singlesTurn(SW, 0, SW, 0);
        _singlesTurn(NOOP, 0, 0, targetBits(0));
        bytes32 key = _partial(0, 1, 1);
        assertEq(_state(key, 0, 0, MonStateIndexName.ShouldSkipTurn), 1);
        _setFoes(1);
        key = _partial(0, 1, 1);
        assertEq(_state(key, 0, 0, MonStateIndexName.ShouldSkipTurn), 0);
    }

    function test_resetStartsClean() public {
        _setTeams(2, 1);
        _addEffect(0, 0, address(burn));
        _addEffect(0, 1, address(sleep));
        _sweep(0, 1);
        _play(SINGLES, RESET, 2, 1);
        _setTeams(2, 1);
        bytes32 key = _partial(RESET, 2, 1);
        for (uint256 lane; lane < 2; ++lane) {
            (EffectInstance[] memory effects,) = engine.getEffects(key, 0, lane);
            assertEq(effects.length, 0);
            assertEq(_hp(key, 0, lane), 0);
            assertEq(_state(key, 0, lane, MonStateIndexName.Attack), 0);
        }
        assertEq(_battlesWon(), 0);
    }

    function test_carriedSleeperStillBlocksASecondOne() public {
        _setTeams(2, 1);
        _addEffect(0, 1, address(sleep));
        _sweep(0, 1);
        _play(SINGLES, RESET, 2, 1);

        _setFoes(1);
        _addEffect(0, 0, address(sleep));
        bytes32 key = _partial(0, 2, 1);
        assertEq(engine.getMonStatusClass(key, 0, 1), 3);
        assertEq(engine.getMonStatusClass(key, 0, 0), 0);
    }

    function test_patchEffectsSeeCarriedKOs() public {
        // A sleeper falls; in the next sub-game the rule must already know it is KO'd.
        _setTeams(2, 1);
        _addEffect(0, 1, address(sleep));
        _setState(0, 1, SubGameLib.STATE_HP, -int32(HP), 0);
        _sweep(0, 1);
        _play(SINGLES, RESET, 2, 1);

        _setFoes(1);
        _addEffect(0, 0, address(sleep));
        bytes32 key = _partial(0, 2, 1);
        assertEq(engine.getMonStatusClass(key, 0, 0), 3);
    }

    function test_modesAlternateWithCarriedState() public {
        _setTeams(2, 2);
        _setState(0, 1, SubGameLib.STATE_HP, -40, 0);
        _sweep(0, 2);
        _play(SINGLES, RESET, 2, 2);

        _setFoes(2);
        _doublesWin();
        bytes32 key = _play(DOUBLES, 0, 2, 2);
        assertEq(_hp(key, 0, 1), -40);

        _setFoes(1);
        key = _partial(0, 2, 1);
        assertEq(_hp(key, 0, 1), -40);
        assertEq(_battlesWon(), 2);
    }

    function _doublesWin() internal {
        _slotTurn(sideWord(SW, 0, SW, 1, 1), sideWord(SW, 0, SW, 1, 0));
        _slotTurn(sideWord(0, targetBits(2), 0, targetBits(3), 2), sideWord(NOOP, 0, NOOP, 0, 0));
    }

    function test_doublesWithOneLivePlayerMon() public {
        _setTeams(2, 2);
        _setState(0, 0, SubGameLib.STATE_HP, -int32(HP), 0);
        _slotTurn(sideWord(SW, 1, SW, 0, 1), sideWord(SW, 0, SW, 1, 0));
        _slotTurn(sideWord(0, targetBits(2), NOOP, 0, 2), sideWord(NOOP, 0, NOOP, 0, 0));
        _slotTurn(sideWord(0, targetBits(3), NOOP, 0, 3), sideWord(NOOP, 0, NOOP, 0, 0));
        bytes32 key = _play(DOUBLES, RESET, 2, 2);
        assertEq(engine.getWinner(key), PLAYER);
    }

    // --- the bench ----------------------------------------------------------

    function test_benchIsOutOfTheBattle() public {
        _setTeams(3, 1);
        _setState(0, 2, SubGameLib.STATE_HP | SubGameLib.STATE_STAMINA, -50, -2);
        _singlesTurn(SW, 0, SW, 0);
        _singlesTurn(SW, 2, NOOP, 0); // Refused: lane 2 is the bench
        bytes32 key = _partial(RESET, 2, 1);
        assertEq(engine.getActiveSlots(key)[0], 0);
        _clear();

        // Losing both fielded mons loses the battle, bench or not.
        _setFoes(1);
        _singlesTurn(SW, 0, SW, 0);
        _singlesTurn(NOOP, 0, 0, targetBits(0));
        _singlesTurn(SW, 1, NOOP, 0);
        _singlesTurn(NOOP, 0, 0, targetBits(0));
        key = _play(SINGLES, 0, 2, 1);
        assertEq(engine.getWinner(key), SELF_PLAY);
    }

    function test_koedBenchMonDoesNotKeepTheSideAlive() public {
        _setTeams(2, 1);
        _setState(0, 1, SubGameLib.STATE_HP, -int32(HP), 0);
        _singlesTurn(SW, 0, SW, 0);
        _singlesTurn(NOOP, 0, 0, targetBits(0));
        bytes32 key = _play(SINGLES, RESET, 1, 1);
        assertEq(engine.getWinner(key), SELF_PLAY);
    }

    function test_swapLanesMovesTheWholeMon() public {
        _setTeams(1, 1);
        MonStats memory benched = _stats(200, 6, 33);
        benched.critBonus = 1;
        _setMon(0, 1, benched, 7, chip, 0);
        _setState(0, 0, SubGameLib.STATE_HP, -10, 0);
        _addEffect(0, 1, address(marker));
        _addEffect(0, 1, address(burn));
        _setState(0, 1, SubGameLib.STATE_HP, -int32(200), -1);
        patch.push(_op(SubGameLib.OP_SWAP_LANES, 0, 0, 1));
        _setState(0, 0, SubGameLib.STATE_HP, -80, 0);
        bytes32 key = _partial(RESET, 2, 1);

        MonStats memory stats = engine.getMonStatsForBattle(key, 0, 0);
        assertEq(stats.hp, 200);
        assertEq(stats.speed, 33);
        assertEq(stats.critBonus, 1);
        assertEq(engine.getMoveForMonForBattle(key, 0, 0, 0), chip);
        assertEq(_hp(key, 0, 0), -80);
        assertEq(_state(key, 0, 0, MonStateIndexName.Attack), -50);
        assertEq(engine.getMonStatusClass(key, 0, 0), 1);
        (EffectInstance[] memory effects,) = engine.getEffects(key, 0, 0);
        assertEq(effects.length, 2);

        assertEq(engine.getMonStatsForBattle(key, 0, 1).hp, HP);
        assertEq(_hp(key, 0, 1), -10);
        assertEq(_state(key, 0, 1, MonStateIndexName.Attack), 0);
        assertEq(engine.getMonStatusClass(key, 0, 1), 0);
        (effects,) = engine.getEffects(key, 0, 1);
        assertEq(effects.length, 0);
    }

    function test_swappedStatusStillOwnsItsBoost() public {
        _setTeams(2, 1);
        _addEffect(0, 1, address(burn));
        patch.push(_op(SubGameLib.OP_SWAP_LANES, 0, 0, 1));
        patch.push(_op(SubGameLib.OP_CLEAR_STATUS, 0, 0, 0));
        bytes32 key = _partial(RESET, 2, 1);
        assertEq(_state(key, 0, 0, MonStateIndexName.Attack), 0);
    }

    // --- patch ops ----------------------------------------------------------

    function test_setMonForgetsThePreviousOne() public {
        _setTeams(1, 1);
        _addEffect(0, 0, address(marker));
        _addEffect(0, 0, address(burn));
        _setState(0, 0, SubGameLib.STATE_HP | SubGameLib.STATE_STAMINA, -50, -3);
        _setMon(0, 0, _stats(HP, 5, 20), 0, ko, 0);
        bytes32 key = _partial(RESET, 1, 1);
        (EffectInstance[] memory effects,) = engine.getEffects(key, 0, 0);
        assertEq(effects.length, 0);
        assertEq(engine.getMonStatusClass(key, 0, 0), 0);
        assertEq(_hp(key, 0, 0), 0);
        assertEq(_state(key, 0, 0, MonStateIndexName.Stamina), 0);
        assertEq(_state(key, 0, 0, MonStateIndexName.Attack), 0);
    }

    function test_recruitAndRevive() public {
        // A recruit joins at half HP and 3 stamina; a KO'd mon comes back at full.
        _setTeams(2, 1);
        _setState(0, 0, SubGameLib.STATE_HP, -int32(HP), 0);
        _setState(0, 1, SubGameLib.STATE_HP | SubGameLib.STATE_STAMINA, -int32(HP / 2), -2);
        bytes32 key = _partial(RESET, 2, 1);
        assertEq(engine.getKOBitmap(key, 0), 1);
        assertEq(_hp(key, 0, 1), -50);
        assertEq(_state(key, 0, 1, MonStateIndexName.Stamina), -2);

        _setFoes(1);
        _setState(0, 0, SubGameLib.STATE_HP | SubGameLib.STATE_STAMINA, 0, 0);
        key = _partial(0, 2, 1);
        assertEq(engine.getKOBitmap(key, 0), 0);
        assertEq(_state(key, 0, 0, MonStateIndexName.IsKnockedOut), 0);
        assertEq(_hp(key, 0, 0), 0);
    }

    function test_extraStaminaIsTheMonsOwnMax() public {
        _setMon(0, 0, _stats(HP, 6, 20), 0, ko, 0);
        _setFoes(1);
        _sweep(0, 1);
        _play(SINGLES, RESET, 1, 1);
        _setFoes(1);
        _setState(0, 0, SubGameLib.STATE_STAMINA, 0, -1);
        _singlesTurn(SW, 0, SW, 0);
        _singlesTurn(NOOP, 0, NOOP, 0);
        _singlesTurn(NOOP, 0, NOOP, 0);
        bytes32 key = _partial(0, 1, 1);
        assertEq(engine.getMonStatsForBattle(key, 0, 0).stamina, 6);
        assertEq(_state(key, 0, 0, MonStateIndexName.Stamina), 0);
    }

    function test_lateEffectLandsAfterTheSendIn() public {
        _setTeams(2, 1);
        _late();
        _addEffect(0, 0, address(bless));
        _addEffect(0, 1, address(bless));
        bytes32 key = _partial(RESET, 2, 1);
        assertEq(engine.getMonStatusClass(key, 0, 0), 0);

        // The blessing eats the foe's one-shot, so the lead survives to win.
        _setTeams(2, 1);
        _late();
        _addEffect(0, 0, address(bless));
        _addEffect(0, 1, address(bless));
        _singlesTurn(SW, 0, SW, 0);
        _singlesTurn(NOOP, 0, 0, targetBits(0));
        _singlesTurn(0, targetBits(2), NOOP, 0);
        key = _play(SINGLES, RESET, 2, 1);
        assertEq(_hp(key, 0, 0), 0);
        assertEq(engine.getMonStatusClass(key, 0, 0), 0);
        assertEq(engine.getMonStatusClass(key, 0, 1), 6);

        // The bench-warmer's unused blessing carries on.
        _setFoes(1);
        key = _partial(0, 2, 1);
        assertEq(engine.getMonStatusClass(key, 0, 1), 6);
    }

    function test_restRegenOnly() public {
        _setTeams(1, 1);
        _setState(0, 0, SubGameLib.STATE_STAMINA, 0, -3);
        _singlesTurn(SW, 0, SW, 0);
        bytes32 key = _partial(RESET | SubGameLib.FLAG_REST_REGEN_ONLY, 1, 1);
        assertEq(_state(key, 0, 0, MonStateIndexName.Stamina), -3);
    }

    function test_badPatchesRevert() public {
        uint256 header = _header(address(0), SINGLES, RESET, 1, 1);
        _setTeams(1, 1);
        patch.push(_op(7, 0, 0, 0));
        vm.expectRevert(SubGameLib.InvalidOp.selector);
        engine.playPartial(header, patch, "");

        _clear();
        _setTeams(1, 1);
        patch.push(_op(SubGameLib.OP_CLEAR_STATUS, 0, 8, 0));
        vm.expectRevert(Engine.InvalidBattleConfig.selector);
        engine.playPartial(header, patch, "");

        _clear();
        _setTeams(1, 1);
        _setState(0, 0, SubGameLib.STATE_HP, -int32(HP), 0);
        vm.expectRevert(Engine.InvalidBattleConfig.selector);
        engine.playPartial(header, patch, "");

        _clear();
        vm.expectRevert(Engine.InvalidBattleConfig.selector);
        engine.playPartial(_header(address(0), BATTLE_MODE_MULTI, RESET, 1, 1), patch, "");
        vm.expectRevert(Engine.InvalidBattleConfig.selector);
        engine.playPartial(_header(address(0), SINGLES, RESET, 0, 1), patch, "");
    }

    // --- settling -----------------------------------------------------------

    function _lose(uint256 flags) internal {
        _setTeams(1, 1);
        _singlesTurn(SW, 0, SW, 0);
        _singlesTurn(NOOP, 0, 0, targetBits(0));
        _play(SINGLES, flags, 1, 1);
    }

    function test_lossSettlesTheRun() public {
        _winFirst();
        assertEq(rewards.count(), 0);
        _lose(0);
        assertEq(rewards.count(), 1);
        assertEq(rewards.players(0), PLAYER);
        assertEq(rewards.wins(0), 1);
    }

    function test_finalWinSettlesTheRun() public {
        _winFirst();
        _setTeams(1, 1);
        _sweep(0, 1);
        _play(SINGLES, FINAL, 1, 1);
        assertEq(rewards.count(), 1);
        assertEq(rewards.wins(0), 2);
    }

    function test_finishRunSettlesOnce() public {
        _winFirst();
        engine.finishRun();
        assertEq(rewards.wins(0), 1);
        vm.expectRevert(Engine.RunNotLive.selector);
        engine.finishRun();
        assertEq(rewards.count(), 1);
    }

    function test_resetSettlesTheRunItReplaces() public {
        _winFirst();
        _winFirst();
        assertEq(rewards.count(), 1);
        assertEq(rewards.wins(0), 1);
        assertEq(_battlesWon(), 1);
    }

    function test_firstSubGameNeedsReset() public {
        _setTeams(1, 1);
        vm.expectRevert(Engine.RunNotLive.selector);
        engine.playSubGame(_header(address(rewards), SINGLES, 0, 1, 1), rosters, patch, stream);
    }

    function test_unpaidRunSettlesQuietly() public {
        _setTeams(1, 1);
        _sweep(0, 1);
        engine.playSubGame(_header(address(0), SINGLES, RESET | FINAL, 1, 1), rosters, patch, stream);
        assertEq(rewards.count(), 0);
    }
}
