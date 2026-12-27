// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {
    BATTLE_MODE_DOUBLES,
    DEFAULT_PRIORITY,
    INLINE_STAMINA_REGEN_RULESET,
    MOVE_LANES_PER_MON,
    SWITCH_PRIORITY
} from "../../src/Constants.sol";
import {MonStateIndexName} from "../../src/Enums.sol";
import {IEngine} from "../../src/IEngine.sol";
import {IEngineHook} from "../../src/IEngineHook.sol";
import {IRuleset} from "../../src/IRuleset.sol";
import {Mon} from "../../src/Structs.sol";
import {TargetLib} from "../../src/lib/TargetLib.sol";
import {IMatchmaker} from "../../src/matchmaker/IMatchmaker.sol";
import {BigBellow} from "../../src/mons/aurox/BigBellow.sol";
import {TripleThink} from "../../src/mons/malalien/TripleThink.sol";
import {Deadlift} from "../../src/mons/pengym/Deadlift.sol";
import {Alchemize} from "../../src/mons/rubikid/Alchemize.sol";
import {Misappropriate} from "../../src/mons/rubikid/Misappropriate.sol";
import {Preordain} from "../../src/mons/rubikid/Preordain.sol";
import {TimeFlip} from "../../src/mons/rubikid/TimeFlip.sol";
import {ATTACK_PARAMS} from "../../src/moves/StandardAttackStructs.sol";

import {MonTestHelper} from "../abstract/MonTestHelper.sol";
import {defaultBattle, playSlotTurn, sideWord} from "../abstract/SlotWire.sol";
import {BenchHitMove} from "../mocks/BenchHitMove.sol";
import {OrderLog, OrderProbeMove} from "../mocks/OrderProbeMove.sol";

contract RubikidTest is MonTestHelper {
    // Rubikid's lanes.
    uint8 constant TIME_FLIP = 0;
    uint8 constant PROBE = 1;
    uint8 constant PREORDAIN = 2;
    uint8 constant EXTRA = 3;
    // Everyone else's lanes.
    uint8 constant PUNCH = 0;
    uint8 constant COSTLY = 1; // 3 stamina
    uint8 constant MATE_PROBE = 2;

    Alchemize alchemize;
    Preordain preordain;
    TimeFlip timeFlip;
    OrderLog log_;
    OrderProbeMove probe;
    address punch;
    address costly;

    function setUp() public {
        _setUpSingles();
        alchemize = new Alchemize();
        preordain = new Preordain();
        timeFlip = new TimeFlip();
        log_ = new OrderLog();
        probe = new OrderProbeMove(DEFAULT_PRIORITY, log_);
        ATTACK_PARAMS memory params = _params(60);
        params.STAMINA_COST = 0;
        punch = _attack(params);
        (params.BASE_POWER, params.STAMINA_COST) = (1, 3);
        costly = _attack(params);
    }

    function _rubikid(address extra) internal view returns (Mon memory m) {
        m = _mon(1000, 100, _moves(address(timeFlip), address(probe), address(preordain), extra));
        (m.stats.speed, m.stats.stamina) = (10, 5);
        m.ability = (uint256(1) << 248) | _word(address(alchemize)); // inline, as deployed
    }

    /// @dev Faster than Rubikid.
    function _other() internal view returns (Mon memory m) {
        m = _mon(1000, 100, _moves(punch, costly, address(probe)));
        m.stats.stamina = 5;
    }

    function _others() internal view returns (Mon[] memory t) {
        t = new Mon[](3);
        (t[0], t[1], t[2]) = (_other(), _other(), _other());
    }

    /// @dev Rubikid with one mate.
    function _pair(address extra) internal view returns (Mon[] memory) {
        return _team(_rubikid(extra), _other());
    }

    // ---- Time Flip ----

    /// @dev Whether slower Rubikid moved before its opponent.
    function _rubikidFirst() internal returns (bool) {
        uint256 turn = engine.getTurnIdForBattleState(battleKey);
        _turn(PROBE, MATE_PROBE);
        return log_.firstMover(turn) == 1;
    }

    function test_timeFlipReversesOrderForFourTurns() public {
        _begin(_pair(punch), _others());
        assertFalse(_rubikidFirst());
        _turn(TIME_FLIP, REST);
        for (uint256 i; i < 4; ++i) {
            assertTrue(_rubikidFirst());
        }
        assertFalse(_rubikidFirst());
    }

    function test_timeFlipRecastOnItsLastTurnEndsIt() public {
        _begin(_pair(punch), _others());
        _turn(TIME_FLIP, REST);
        for (uint256 i; i < 3; ++i) {
            _turn(REST, REST);
        }
        _turn(TIME_FLIP, REST);
        assertFalse(_has(2, 2, address(timeFlip)), "ended, not started again");
        assertFalse(_rubikidFirst());
    }

    // ---- Preordain ----

    function _atk(uint256 side) internal view returns (int32) {
        return _state(side, 0, MonStateIndexName.Attack);
    }

    function test_preordainOutranksSwitches() public view {
        assertGt(preordain.priority(IEngine(address(engine)), bytes32(0), 0), SWITCH_PRIORITY);
    }

    function test_preordainExactMoveCallCancelsItAndBoostsAttack() public {
        _begin(_pair(punch), _others());
        _turn(PREORDAIN, PUNCH, PUNCH, 0);
        assertEq(_hp(0, 0), 0, "the punch never landed");
        assertEq(_atk(0), 50);
        assertLt(_hp(1, 0), 0, "its own small hit");
        _turn(REST, PUNCH);
        assertLt(_hp(0, 0), 0, "the cancel is one action only");
    }

    function test_preordainWrongCallOnlyHitsAndCanBeRetried() public {
        _begin(_pair(punch), _others());
        _turn(PREORDAIN, COSTLY, PUNCH, 0);
        int32 hp = _hp(0, 0);
        assertLt(hp, 0);
        assertEq(_atk(0), 0);
        _turn(PREORDAIN, preordain.CALL_REST(), PUNCH, 0);
        assertLt(_hp(0, 0), hp);
        hp = _hp(0, 0);
        _turn(PREORDAIN, PUNCH, PUNCH, 0);
        assertEq(_hp(0, 0), hp);
        assertEq(_atk(0), 50);
    }

    function test_preordainSwapCallCancelsTheSwitch() public {
        _begin(_pair(punch), _others());
        _turn(PREORDAIN, preordain.CALL_SWAP(), SWAP, 1);
        assertEq(_active(1), 0);
        assertEq(_atk(0), 50);
    }

    /// @dev A hooked lane is capped below SWITCH_PRIORITY, so a reordered Preordain would act after the switch.
    function test_preordainStillBeatsSwitchesUnderTimeFlip() public {
        _begin(_pair(punch), _others());
        _turn(TIME_FLIP, REST);
        _turn(PREORDAIN, preordain.CALL_SWAP(), SWAP, 1);
        assertEq(_active(1), 0);
    }

    /// @dev Production regen (rest + round end): uncancelled, the rest would end the turn at 0.
    function test_preordainRestCallCancelsTheRestsRegen() public {
        defaultRegistry.setTeam(ALICE, _pair(punch));
        defaultRegistry.setTeam(BOB, _others());
        battleKey = _startBattle(
            engine, mockOracle, defaultRegistry, new IEngineHook[](0), IRuleset(INLINE_STAMINA_REGEN_RULESET)
        );
        _sendIn(battleKey);
        _turn(REST, COSTLY);
        assertEq(_stamina(1, 0), -2);
        _turn(PREORDAIN, preordain.CALL_REST(), REST, 0);
        assertEq(_stamina(1, 0), -1, "round-end regen only");
        assertEq(_atk(0), 50);
    }

    function test_preordainLocksAfterACorrectCallUntilSwitchOut() public {
        _begin(_pair(punch), _others());
        _turn(PREORDAIN, PUNCH, PUNCH, 0);
        _turn(PREORDAIN, PUNCH, PUNCH, 0);
        int32 hp = _hp(0, 0);
        assertLt(hp, 0, "locked: the punch lands");
        assertEq(_atk(0), 50, "no second boost");
        _turn(SWAP, 1, REST, 0);
        _turn(SWAP, 0, REST, 0);
        assertEq(_atk(0), 0, "the boost is temporary");
        _turn(PREORDAIN, PUNCH, PUNCH, 0);
        assertEq(_hp(0, 0), hp);
        assertEq(_atk(0), 50);
    }

    /// @dev A faster priority-7 action beats Preordain: nothing is left to cancel, the boost still lands.
    function test_preordainAfterTheTargetActedStillBoosts() public {
        Mon[] memory b = _others();
        b[0].moves = _moves(punch, costly, address(probe), address(new OrderProbeMove(DEFAULT_PRIORITY + 4, log_)));
        _begin(_pair(punch), b);
        uint256 turn = engine.getTurnIdForBattleState(battleKey);
        _turn(PREORDAIN, EXTRA, EXTRA, 0);
        assertEq(log_.firstMover(turn), 2, "the probe ran, so it acted before Preordain");
        assertEq(_atk(0), 50);
    }

    // ---- Misappropriate ----

    /// @dev Damage of a Misappropriate after Bob uses his `boost` move `uses` times.
    function _misappropriated(address boost, uint256 uses) internal returns (int32) {
        Mon memory bob = _mon(1000, 100, _moves(boost));
        _begin(_pair(address(new Misappropriate())), _team(bob, bob));
        for (uint256 i; i < uses; ++i) {
            _turn(REST, 0);
        }
        _turn(EXTRA, REST);
        return -_hp(1, 0);
    }

    function test_misappropriateHitsHarderPerBoostUse() public {
        address think = address(new TripleThink());
        int32 plain = _misappropriated(think, 0);
        for (uint256 uses = 1; uses <= 4; ++uses) {
            uint256 stacks = uses > 3 ? 3 : uses;
            assertApproxEqAbs(_misappropriated(think, uses), plain * int32(int256(3 + stacks)) / 3, 2);
            assertEq(_state(1, 0, MonStateIndexName.SpecialAttack), 0, "cleared");
        }
    }

    /// @dev Deadlift raises two stats in one use; its Defense boost is gone before the hit.
    function test_misappropriateCountsUsesNotStats() public {
        int32 plain = _misappropriated(address(new TripleThink()), 0);
        assertApproxEqAbs(_misappropriated(address(new Deadlift()), 1), plain * 4 / 3, 2);
    }

    function test_misappropriateLeavesATargetWithOnlyDrops() public {
        Mon memory alice = _mon(1000, 100, _moves(address(new BigBellow()), address(new Misappropriate())));
        _begin(_team(alice, alice), _others());
        _turn(0, REST);
        int32 dropped = _state(1, 0, MonStateIndexName.SpecialAttack);
        assertLt(dropped, 0);
        _turn(1, REST);
        assertEq(_state(1, 0, MonStateIndexName.SpecialAttack), dropped);
    }

    // ---- Alchemize ----

    /// @dev Rubikid leads beside a mate already 3 stamina down; `rng` fixes every roll.
    function _alchemizing(uint256 rng) internal {
        mockOracle.setRNG(rng);
        _begin(_pair(punch), _others());
        _turn(SWAP, 1, REST, 0);
        _turn(COSTLY, REST);
        _turn(SWAP, 0, REST, 0);
    }

    /// @dev Punches Rubikid takes until its mate gains 1 stamina.
    function _hitsUntilGain() internal returns (uint256 hits) {
        int32 before = _stamina(0, 1);
        while (_stamina(0, 1) == before && hits < 4) {
            _turn(REST, PUNCH);
            ++hits;
        }
        assertEq(_stamina(0, 1), before + 1);
    }

    /// @dev Seeds precomputed: keccak(abi.encode(rng, 0, 0, "ALCHEMIZE")) % 6 is 0, 2 and 5.
    function test_alchemizeChanceRisesUntilItTriggers() public {
        _alchemizing(1);
        assertEq(_hitsUntilGain(), 1, "0 passes 1/3");
        _alchemizing(4);
        assertEq(_hitsUntilGain(), 2, "2 only passes 1/2");
        _alchemizing(10);
        assertEq(_hitsUntilGain(), 3, "5 waits for the certain third");
        _turn(REST, PUNCH);
        _turn(REST, PUNCH);
        _turn(SWAP, 1, REST, 0);
        _turn(SWAP, 0, REST, 0);
        assertEq(_hitsUntilGain(), 1, "it starts over after a trigger, but not after a switch");
    }

    /// @dev Seed 5 passes 1/3 and would pick mate 1 of the two.
    function test_alchemizePrefersMatesBelowBaseStamina() public {
        mockOracle.setRNG(5);
        Mon[] memory a = _others();
        a[0] = _rubikid(punch);
        _begin(a, _others());
        _turn(SWAP, 2, REST, 0);
        _turn(COSTLY, REST);
        _turn(SWAP, 0, REST, 0);
        int32 tired = _stamina(0, 2);
        _turn(REST, PUNCH);
        assertEq(_stamina(0, 2), tired + 1);
        assertEq(_stamina(0, 1), 0);
    }

    function test_alchemizeGoesAboveBaseWhenNoMateIsBelow() public {
        mockOracle.setRNG(1);
        _begin(_pair(punch), _others());
        _turn(REST, PUNCH);
        _turn(REST, PUNCH);
        assertEq(_stamina(0, 1), 2);
    }

    function test_alchemizeIgnoresSelfDamageAndOutOfRangeMoves() public {
        mockOracle.setRNG(1);
        _begin(_pair(address(new SelfHitMove())), _others());
        _turn(EXTRA, PUNCH);
        assertEq(_stamina(0, 1), 1, "the punch counts");
        _turn(EXTRA, MATE_PROBE);
        _turn(EXTRA, uint8(MOVE_LANES_PER_MON));
        assertEq(_hp(0, 0), -210);
        assertEq(_stamina(0, 1), 1);
    }

    function test_alchemizeOnTheBenchNeverPicksRubikid() public {
        mockOracle.setRNG(1);
        Mon[] memory b = _others();
        b[0].moves[PUNCH] = _word(address(new BenchHitMove(5)));
        _begin(_pair(punch), b);
        _turn(SWAP, 1, REST, 0);
        _turn(REST, PUNCH);
        assertEq(_hp(0, 0), -5);
        assertEq(_stamina(0, 0), -1, "the hit's own drain");
    }

    // ---- Time Flip in doubles ----

    uint8 constant FAST = 2;
    uint8 constant SLOW = 3;
    // OrderLog entries: side << 8 | mon.
    uint256 constant A0 = 0x000;
    uint256 constant A1 = 0x001;
    uint256 constant B0 = 0x100;
    uint256 constant B1 = 0x101;
    uint256 constant B2 = 0x102;

    /// @dev Lanes: Time Flip, then probes of priority 0, +1 and -1.
    function _flipper(uint32 speed, address fast, address slow) internal view returns (Mon memory m) {
        m = _mon(1000, 100, _moves(address(timeFlip), address(probe), fast, slow));
        m.stats.speed = speed;
    }

    /// @dev A0 speed 10, A1 40; B0 30, B1 20, bench B2 30.
    function _startDoubles() internal {
        address[] memory toAdd = new address[](1);
        toAdd[0] = address(this);
        vm.prank(ALICE);
        engine.updateMatchmakers(toAdd, new address[](0));
        vm.prank(BOB);
        engine.updateMatchmakers(toAdd, new address[](0));
        address fast = address(new OrderProbeMove(DEFAULT_PRIORITY + 1, log_));
        address slow = address(new OrderProbeMove(DEFAULT_PRIORITY - 1, log_));
        defaultRegistry.setTeam(ALICE, _team(_flipper(10, fast, slow), _flipper(40, fast, slow)));
        Mon[] memory b = new Mon[](3);
        (b[0], b[1], b[2]) = (_flipper(30, fast, slow), _flipper(20, fast, slow), _flipper(30, fast, slow));
        defaultRegistry.setTeam(BOB, b);
        (battleKey,) = engine.computeBattleKey(ALICE, BOB);
        engine.startBattleWithMode(
            defaultBattle(ALICE, BOB, defaultRegistry, address(this), IMatchmaker(address(this))), BATTLE_MODE_DOUBLES
        );
        vm.warp(vm.getBlockTimestamp() + 1);
        _slotTurn(SWAP, SWAP, SWAP, 0, SWAP);
    }

    /// @dev Slot 1 sends in mon 1; only B0 ever needs another payload. Returns the probes' order.
    function _slotTurn(uint8 a0, uint8 a1, uint8 b0, uint16 b0x, uint8 b1) internal returns (uint256[] memory) {
        uint256 turn = engine.getTurnIdForBattleState(battleKey);
        playSlotTurn(engine, battleKey, sideWord(a0, 0, a1, 1, 0xABC), sideWord(b0, b0x, b1, 1, 0xDEF));
        return log_.orderOf(turn);
    }

    function _mixedTurn() internal returns (uint256[] memory) {
        return _slotTurn(PROBE, FAST, PROBE, 0, SLOW);
    }

    function _seq(uint256 x0, uint256 x1, uint256 x2) internal pure returns (uint256[] memory s) {
        s = new uint256[](3);
        (s[0], s[1], s[2]) = (x0, x1, x2);
    }

    function _seq(uint256 x0, uint256 x1, uint256 x2, uint256 x3) internal pure returns (uint256[] memory s) {
        s = new uint256[](4);
        (s[0], s[1], s[2], s[3]) = (x0, x1, x2, x3);
    }

    /// @dev Normal order is priority high to low, then faster first; flipped is the mirror of both.
    function test_timeFlipInDoublesMirrorsPriorityAndSpeedButNotSwitches() public {
        _startDoubles();
        assertEq(_mixedTurn(), _seq(A1, B0, A0, B1));
        _slotTurn(TIME_FLIP, REST, REST, 0, REST);
        assertEq(_mixedTurn(), _seq(B1, A0, B0, A1));
        uint256 turn = engine.getTurnIdForBattleState(battleKey);
        assertEq(_slotTurn(PROBE, FAST, SWAP, 2, SLOW), _seq(B1, A0, A1));
        assertEq(TargetLib.activeAt(log_.firstActives(turn), 2), 2, "B2 was in before anyone moved");
        _slotTurn(REST, REST, REST, 0, REST);
        assertEq(_mixedTurn(), _seq(B1, A0, B2, A1));
        assertEq(_mixedTurn(), _seq(A1, B2, A0, B1), "over after four turns");
    }

    /// @dev A recast ends the flip from the next turn; this one keeps the order it started with.
    function test_timeFlipInDoublesRecastKeepsThatTurnsOrder() public {
        _startDoubles();
        _slotTurn(TIME_FLIP, REST, REST, 0, REST);
        assertEq(_slotTurn(TIME_FLIP, FAST, PROBE, 0, SLOW), _seq(B1, B0, A1));
        assertEq(_mixedTurn(), _seq(A1, B0, A0, B1));
    }
}

contract SelfHitMove is OrderProbeMove {
    constructor() OrderProbeMove(DEFAULT_PRIORITY, OrderLog(address(0))) {}

    function move(
        IEngine engine,
        bytes32,
        uint256 attackerPlayerIndex,
        uint256 attackerMonIndex,
        uint256,
        uint256,
        uint16,
        uint256
    ) external override {
        engine.dealDamage(attackerPlayerIndex, attackerMonIndex, 50);
    }
}
