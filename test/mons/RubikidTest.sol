// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import "../../src/Constants.sol";
import "../../src/Structs.sol";
import {Test} from "forge-std/Test.sol";

import {Engine} from "../../src/Engine.sol";
import {MonStateIndexName, MoveClass, Type} from "../../src/Enums.sol";
import {DefaultCommitManager} from "../../src/commit-manager/DefaultCommitManager.sol";

import {IEngine} from "../../src/IEngine.sol";
import {IEffect} from "../../src/effects/IEffect.sol";
import {TargetLib} from "../../src/lib/TargetLib.sol";
import {DefaultMatchmaker} from "../../src/matchmaker/DefaultMatchmaker.sol";
import {IMatchmaker} from "../../src/matchmaker/IMatchmaker.sol";
import {StandardAttackFactory} from "../../src/moves/StandardAttackFactory.sol";
import {ATTACK_PARAMS} from "../../src/moves/StandardAttackStructs.sol";
import {ITypeCalculator} from "../../src/types/ITypeCalculator.sol";
import {BattleHelper} from "../abstract/BattleHelper.sol";
import {defaultBattle, sideWord} from "../abstract/SlotWire.sol";
import {MockRandomnessOracle} from "../mocks/MockRandomnessOracle.sol";
import {OrderLog, OrderProbeMove} from "../mocks/OrderProbeMove.sol";
import {TestTeamRegistry} from "../mocks/TestTeamRegistry.sol";
import {TestTypeCalculator} from "../mocks/TestTypeCalculator.sol";

import {Alchemize} from "../../src/mons/rubikid/Alchemize.sol";
import {Preordain} from "../../src/mons/rubikid/Preordain.sol";
import {TimeFlip} from "../../src/mons/rubikid/TimeFlip.sol";

contract RubikidTest is Test, BattleHelper {
    uint8 constant TIME_FLIP = 0;
    uint8 constant PROBE = 1;
    uint8 constant PREORDAIN = 2;
    uint8 constant PUNCH = 3;

    Engine engine;
    DefaultCommitManager commitManager;
    TestTypeCalculator typeCalc;
    MockRandomnessOracle mockOracle;
    TestTeamRegistry defaultRegistry;
    StandardAttackFactory attackFactory;
    DefaultMatchmaker matchmaker;

    Alchemize alchemize;
    Preordain preordain;
    TimeFlip timeFlip;
    OrderLog log_;
    OrderProbeMove probe;
    OrderProbeMove fastProbe;
    OrderProbeMove slowProbe;
    uint256 punch;
    uint256 costly;

    function setUp() public {
        typeCalc = new TestTypeCalculator();
        mockOracle = new MockRandomnessOracle();
        defaultRegistry = new TestTeamRegistry();
        engine = new Engine(GAME_MONS_PER_TEAM, GAME_MOVES_PER_MON);
        commitManager = new DefaultCommitManager(IEngine(address(engine)));
        attackFactory = new StandardAttackFactory(ITypeCalculator(address(typeCalc)));
        matchmaker = new DefaultMatchmaker(engine);
        alchemize = new Alchemize();
        preordain = new Preordain();
        timeFlip = new TimeFlip();
        log_ = new OrderLog();
        probe = new OrderProbeMove(DEFAULT_PRIORITY, log_);
        fastProbe = new OrderProbeMove(DEFAULT_PRIORITY + 1, log_);
        slowProbe = new OrderProbeMove(DEFAULT_PRIORITY - 1, log_);
        punch = _attack(60, 0, "Punch");
        costly = _attack(1, 3, "Costly");
    }

    function _attack(uint32 power, uint32 cost, string memory name) internal returns (uint256) {
        return uint256(
            uint160(
                address(
                    attackFactory.createAttack(
                        ATTACK_PARAMS({
                            BASE_POWER: power,
                            STAMINA_COST: cost,
                            ACCURACY: 100,
                            PRIORITY: DEFAULT_PRIORITY,
                            MOVE_TYPE: Type.Metal,
                            EFFECT_ACCURACY: 0,
                            MOVE_CLASS: MoveClass.Physical,
                            CRIT_RATE: 0,
                            VOLATILITY: 0,
                            NAME: name,
                            EFFECT: IEffect(address(0))
                        })
                    )
                )
            )
        );
    }

    function _mon(uint32 speed, uint256 m0, uint256 m1, uint256 m2, uint256 m3, uint256 ability)
        internal
        pure
        returns (Mon memory m)
    {
        uint256[] memory moves = new uint256[](4);
        moves[0] = m0;
        moves[1] = m1;
        moves[2] = m2;
        moves[3] = m3;
        m = Mon({
            stats: MonStats({
                hp: 1000,
                stamina: 5,
                speed: speed,
                attack: 100,
                defense: 100,
                specialAttack: 100,
                specialDefense: 100,
                type1: Type.Math,
                type2: Type.None,
                critBonus: 0
            }),
            moves: moves,
            ability: ability
        });
    }

    function _rubikid(uint32 speed) internal view returns (Mon memory) {
        return _mon(
            speed,
            uint256(uint160(address(timeFlip))),
            uint256(uint160(address(probe))),
            uint256(uint160(address(preordain))),
            punch,
            uint256(uint160(address(alchemize)))
        );
    }

    /// Opponent lanes: 0 probe, 1 fast probe, 2 punch, 3 costly.
    function _opp(uint32 speed) internal view returns (Mon memory) {
        return _mon(speed, uint256(uint160(address(probe))), uint256(uint160(address(fastProbe))), punch, costly, 0);
    }

    function _start(Mon[] memory aliceTeam, Mon[] memory bobTeam) internal returns (bytes32 battleKey) {
        defaultRegistry.setTeam(ALICE, aliceTeam);
        defaultRegistry.setTeam(BOB, bobTeam);
        battleKey = _startBattle(engine, mockOracle, defaultRegistry, matchmaker, address(commitManager));
        _commitRevealExecuteForAliceAndBob(engine, commitManager, battleKey, SWITCH_MOVE_INDEX, SWITCH_MOVE_INDEX, 0, 0);
    }

    function _duel(uint32 aliceSpeed, uint32 bobSpeed) internal returns (bytes32) {
        Mon[] memory a = new Mon[](1);
        a[0] = _rubikid(aliceSpeed);
        Mon[] memory b = new Mon[](3);
        b[0] = _opp(bobSpeed);
        b[1] = _opp(bobSpeed);
        b[2] = _opp(bobSpeed);
        return _start(a, b);
    }

    function _turn(bytes32 battleKey, uint8 aliceMove, uint8 bobMove, uint16 aliceExtra, uint16 bobExtra)
        internal
        returns (uint256 turn)
    {
        turn = engine.getTurnIdForBattleState(battleKey);
        _commitRevealExecuteForAliceAndBob(engine, commitManager, battleKey, aliceMove, bobMove, aliceExtra, bobExtra);
    }

    function _hpDelta(bytes32 battleKey, uint256 player, uint256 mon) internal view returns (int32) {
        return engine.getMonStateForBattle(battleKey, player, mon, MonStateIndexName.Hp);
    }

    function _staminaDelta(bytes32 battleKey, uint256 player, uint256 mon) internal view returns (int32) {
        int32 d = engine.getMonStateForBattle(battleKey, player, mon, MonStateIndexName.Stamina);
        return d == CLEARED_MON_STATE_SENTINEL ? int32(0) : d;
    }

    // ---- Time Flip ----

    function test_timeFlipReversesSpeedOrderForFourTurnsStartingNextTurn() public {
        bytes32 k = _duel(10, 100);
        assertEq(log_.firstMover(_turn(k, PROBE, 0, 0, 0)), 2, "faster Bob acts first normally");
        assertEq(log_.firstMover(_turn(k, TIME_FLIP, 0, 0, 0)), 2, "the cast turn is unaffected");
        for (uint256 i; i < 4; ++i) {
            assertEq(log_.firstMover(_turn(k, PROBE, 0, 0, 0)), 1, "slower Alice acts first while flipped");
        }
        assertEq(log_.firstMover(_turn(k, PROBE, 0, 0, 0)), 2, "order restores after four turns");
    }

    function test_timeFlipMirrorsPriority() public {
        bytes32 k = _duel(100, 10);
        assertEq(log_.firstMover(_turn(k, PROBE, 1, 0, 0)), 2, "+1 priority acts first normally");
        _turn(k, TIME_FLIP, 0, 0, 0);
        uint256 t = _turn(k, PROBE, 1, 0, 0);
        assertEq(log_.firstMover(t), 1, "default priority beats +1 while flipped");
    }

    function test_timeFlipRecastCancels() public {
        bytes32 k = _duel(10, 100);
        _turn(k, TIME_FLIP, 0, 0, 0);
        assertEq(log_.firstMover(_turn(k, PROBE, 0, 0, 0)), 1);
        _turn(k, TIME_FLIP, 0, 0, 0);
        assertEq(log_.firstMover(_turn(k, PROBE, 0, 0, 0)), 2, "recast ends the flip");
    }

    function test_timeFlipRecastOnLastFlippedTurnStillCancels() public {
        bytes32 k = _duel(10, 100);
        _turn(k, TIME_FLIP, 0, 0, 0);
        for (uint256 i; i < 3; ++i) {
            _turn(k, PROBE, 0, 0, 0);
        }
        (bool active,, bytes32 left) = engine.getEffectData(k, 2, 2, address(timeFlip));
        assertTrue(active);
        assertEq(uint256(left), 1, "one flipped turn left");
        // A recast on the last flipped turn ends the flip rather than re-arming it.
        _turn(k, TIME_FLIP, PROBE, 0, 0);
        (active,,) = engine.getEffectData(k, 2, 2, address(timeFlip));
        assertFalse(active);
        assertEq(log_.firstMover(_turn(k, PROBE, 0, 0, 0)), 2, "normal order after the recast");
    }

    function test_timeFlipLeavesSwitchesFirst() public {
        bytes32 k = _duel(10, 100);
        _turn(k, TIME_FLIP, 0, 0, 0);
        _turn(k, PUNCH, SWITCH_MOVE_INDEX, 0, 1);
        assertEq(_hpDelta(k, 1, 0), 0, "outgoing mon untouched");
        assertLt(_hpDelta(k, 1, 1), 0, "the punch lands on the incoming mon");
    }

    // ---- Preordain ----

    function test_preordainMoveCallDebuffsAttack() public {
        bytes32 k = _duel(10, 100);
        _turn(k, PREORDAIN, 0, preordain.CALL_MOVE(), 0);
        assertLt(_hpDelta(k, 1, 0), 0, "the hit always lands");
        assertEq(engine.getMonStateForBattle(k, 1, 0, MonStateIndexName.Attack), -25);
        assertEq(engine.getMonStateForBattle(k, 1, 0, MonStateIndexName.SpecialAttack), -25);
    }

    function test_preordainWrongCallOnlyHits() public {
        bytes32 k = _duel(10, 100);
        _turn(k, PREORDAIN, NO_OP_MOVE_INDEX, preordain.CALL_MOVE(), 0);
        assertLt(_hpDelta(k, 1, 0), 0);
        assertEq(engine.getMonStateForBattle(k, 1, 0, MonStateIndexName.Attack), 0);
        assertEq(_staminaDelta(k, 1, 0), 0);
    }

    function test_preordainSwapCallForcesIncomingOutAndHitsBoth() public {
        bytes32 k = _duel(10, 100);
        _turn(k, PREORDAIN, SWITCH_MOVE_INDEX, preordain.CALL_SWAP(), 1);
        uint256 active = engine.getBattleContext(k).p1ActiveMonIndex;
        assertTrue(active != 1, "incoming mon was forced out");
        assertLt(_hpDelta(k, 1, 1), 0, "incoming mon was hit");
        assertLt(_hpDelta(k, 1, active), 0, "its replacement was hit");
    }

    function test_preordainRestCallStealsStamina() public {
        bytes32 k = _duel(10, 100);
        _turn(k, PREORDAIN, NO_OP_MOVE_INDEX, preordain.CALL_REST(), 0);
        assertEq(_staminaDelta(k, 1, 0), -1, "opponent loses 1");
        assertEq(_staminaDelta(k, 0, 0), 0, "Rubikid's cost is refunded by the steal");
    }

    function test_preordainOncePerSwitchIn() public {
        Mon[] memory a = new Mon[](2);
        a[0] = _rubikid(10);
        a[1] = _rubikid(10);
        Mon[] memory b = new Mon[](1);
        b[0] = _opp(100);
        bytes32 k = _start(a, b);
        _turn(k, PREORDAIN, 0, preordain.CALL_REST(), 0);
        int32 hp = _hpDelta(k, 1, 0);
        _turn(k, PREORDAIN, 0, preordain.CALL_MOVE(), 0);
        assertEq(_hpDelta(k, 1, 0), hp, "second cast in the same stint does nothing");
        _turn(k, SWITCH_MOVE_INDEX, 0, 1, 0);
        _turn(k, SWITCH_MOVE_INDEX, 0, 0, 0);
        _turn(k, PREORDAIN, 0, preordain.CALL_MOVE(), 0);
        assertLt(_hpDelta(k, 1, 0), hp, "usable again after switching back in");
    }

    // ---- Alchemize ----

    function _alchemizeTeam(bool mateTired) internal returns (bytes32 k) {
        Mon[] memory a = new Mon[](2);
        a[0] = _rubikid(10);
        a[1] = _opp(10);
        a[1].moves[0] = costly;
        Mon[] memory b = new Mon[](1);
        b[0] = _opp(100);
        k = _start(a, b);
        if (mateTired) {
            _turn(k, SWITCH_MOVE_INDEX, 0, 1, 0);
            _turn(k, 0, 0, 0, 0); // the mate spends 3 stamina
            _turn(k, SWITCH_MOVE_INDEX, 0, 0, 0);
        }
    }

    /// Hits until the benched mate gains stamina. A fixed oracle rng fixes the roll for every hit.
    function _hitsUntilGain(bytes32 k) internal returns (uint256 hits) {
        int32 before = _staminaDelta(k, 0, 1);
        while (_staminaDelta(k, 0, 1) == before && hits < 4) {
            _turn(k, PROBE, 2, 0, 0);
            ++hits;
        }
        assertEq(_staminaDelta(k, 0, 1), before + 1, "benched mate gains exactly 1");
    }

    // Seeds precomputed offline: keccak(abi.encode(rng, 0, 0, "ALCHEMIZE")) % 6 = 0, 2, 5.
    function test_alchemizeRampFirstHitAtOneThird() public {
        mockOracle.setRNG(1);
        assertEq(_hitsUntilGain(_alchemizeTeam(true)), 1, "roll 0 passes 1/3");
    }

    function test_alchemizeRampSecondHitAtOneHalf() public {
        mockOracle.setRNG(4);
        assertEq(_hitsUntilGain(_alchemizeTeam(true)), 2, "roll 2 misses 1/3, passes 1/2");
    }

    function test_alchemizeRampCertainOnThirdHitThenResets() public {
        mockOracle.setRNG(10);
        bytes32 k = _alchemizeTeam(true);
        assertEq(_hitsUntilGain(k), 3, "roll 5 misses 1/3 and 1/2, third hit is certain");
        assertEq(_hitsUntilGain(k), 3, "the ramp resets after a trigger");
    }

    function test_alchemizeRampCarriesAcrossSwitchOut() public {
        mockOracle.setRNG(10);
        bytes32 k = _alchemizeTeam(true);
        int32 before = _staminaDelta(k, 0, 1);
        _turn(k, PROBE, 2, 0, 0);
        _turn(k, PROBE, 2, 0, 0);
        _turn(k, SWITCH_MOVE_INDEX, NO_OP_MOVE_INDEX, 1, 0);
        _turn(k, SWITCH_MOVE_INDEX, NO_OP_MOVE_INDEX, 0, 0);
        assertEq(_staminaDelta(k, 0, 1), before, "two misses so far");
        _turn(k, PROBE, 2, 0, 0);
        assertEq(_staminaDelta(k, 0, 1), before + 1, "the third hit after returning is certain");
    }

    function test_alchemizeOverhealsWhenNoMateIsBelowBase() public {
        mockOracle.setRNG(1);
        bytes32 k = _alchemizeTeam(false);
        for (uint256 i; i < 3; ++i) {
            _turn(k, PROBE, 2, 0, 0);
        }
        assertEq(_staminaDelta(k, 0, 1), 3, "each trigger stacks +1 above base");
    }

    // Seed 5: roll % 6 = 0 (passes 1/3) and (roll >> 8) % 2 = 0, which would pick mate 1 of [1, 2].
    function test_alchemizePrefersMateBelowBase() public {
        mockOracle.setRNG(5);
        Mon[] memory a = new Mon[](3);
        a[0] = _rubikid(10);
        a[1] = _opp(10);
        a[2] = _opp(10);
        a[2].moves[0] = costly;
        Mon[] memory b = new Mon[](1);
        b[0] = _opp(100);
        bytes32 k = _start(a, b);
        _turn(k, SWITCH_MOVE_INDEX, 0, 2, 0);
        _turn(k, 0, 0, 0, 0); // mate 2 spends 3 stamina
        _turn(k, SWITCH_MOVE_INDEX, 0, 0, 0);
        int32 tired = _staminaDelta(k, 0, 2);
        _turn(k, PROBE, 2, 0, 0);
        assertEq(_staminaDelta(k, 0, 2), tired + 1, "the below-base mate gains");
        assertEq(_staminaDelta(k, 0, 1), 0, "the at-base mate does not");
    }

    function test_alchemizeIgnoresSelfDamage() public {
        mockOracle.setRNG(12345);
        Mon[] memory a = new Mon[](2);
        a[0] = _rubikid(10);
        a[0].moves[PUNCH] = uint256(uint160(address(new SelfHitMove())));
        a[1] = _opp(10);
        a[1].moves[0] = costly;
        Mon[] memory b = new Mon[](1);
        b[0] = _opp(100);
        bytes32 k = _start(a, b);
        _turn(k, SWITCH_MOVE_INDEX, 0, 1, 0);
        _turn(k, 0, 0, 0, 0);
        _turn(k, SWITCH_MOVE_INDEX, 0, 0, 0);
        int32 before = _staminaDelta(k, 0, 1);
        for (uint256 i; i < 5; ++i) {
            _turn(k, PUNCH, 0, 0, 0);
        }
        assertLt(_hpDelta(k, 0, 0), 0, "Rubikid took damage");
        assertEq(_staminaDelta(k, 0, 1), before, "self-damage never triggers Alchemize");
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

    /// Lanes: 0 Time Flip, 1 probe, 2 +1 probe, 3 -1 probe.
    function _flipper(uint32 speed) internal view returns (Mon memory) {
        return _mon(
            speed,
            uint256(uint160(address(timeFlip))),
            uint256(uint160(address(probe))),
            uint256(uint160(address(fastProbe))),
            uint256(uint160(address(slowProbe))),
            0
        );
    }

    /// A0 speed 10, A1 40; B0 30, B1 20, bench B2 30.
    function _startDoubles() internal returns (bytes32 k) {
        address[] memory toAdd = new address[](1);
        toAdd[0] = address(this);
        vm.prank(ALICE);
        engine.updateMatchmakers(toAdd, new address[](0));
        vm.prank(BOB);
        engine.updateMatchmakers(toAdd, new address[](0));
        Mon[] memory a = new Mon[](2);
        a[0] = _flipper(10);
        a[1] = _flipper(40);
        Mon[] memory b = new Mon[](3);
        b[0] = _flipper(30);
        b[1] = _flipper(20);
        b[2] = _flipper(30);
        defaultRegistry.setTeam(ALICE, a);
        defaultRegistry.setTeam(BOB, b);
        (k,) = engine.computeBattleKey(ALICE, BOB);
        engine.startBattleWithMode(
            defaultBattle(ALICE, BOB, defaultRegistry, address(this), IMatchmaker(address(this))), BATTLE_MODE_DOUBLES
        );
        vm.warp(vm.getBlockTimestamp() + 1);
        _slotTurn(k, SWITCH_MOVE_INDEX, 0, SWITCH_MOVE_INDEX, 1, SWITCH_MOVE_INDEX, 0, SWITCH_MOVE_INDEX, 1);
    }

    function _slotTurn(
        bytes32 k,
        uint8 a0,
        uint16 a0x,
        uint8 a1,
        uint16 a1x,
        uint8 b0,
        uint16 b0x,
        uint8 b1,
        uint16 b1x
    ) internal returns (uint256 turn) {
        turn = engine.getTurnIdForBattleState(k);
        engine.executeWithSlotMoves(k, sideWord(a0, a0x, a1, a1x, 0xABC), sideWord(b0, b0x, b1, b1x, 0xDEF));
    }

    /// A0 probe, A1 +1 probe, B0 probe, B1 -1 probe.
    function _mixedTurn(bytes32 k) internal returns (uint256[] memory) {
        return log_.orderOf(_slotTurn(k, PROBE, 0, FAST, 0, PROBE, 0, SLOW, 0));
    }

    function _castTurn(bytes32 k) internal {
        _slotTurn(k, TIME_FLIP, 0, NO_OP_MOVE_INDEX, 0, NO_OP_MOVE_INDEX, 0, NO_OP_MOVE_INDEX, 0);
    }

    function _seq(uint256 x0, uint256 x1, uint256 x2, uint256 x3) internal pure returns (uint256[] memory s) {
        s = new uint256[](4);
        (s[0], s[1], s[2], s[3]) = (x0, x1, x2, x3);
    }

    function _assertOrder(uint256[] memory got, uint256[] memory want, string memory label) internal pure {
        assertEq(got.length, want.length, label);
        for (uint256 i; i < want.length; ++i) {
            assertEq(got[i], want[i], label);
        }
    }

    function test_timeFlipDoublesReversesPickOrderUntilExpiry() public {
        bytes32 k = _startDoubles();
        // Normal: priority high to low, faster first within a tier.
        uint256[] memory normal = _mixedTurn(k);
        _assertOrder(normal, _seq(A1, B0, A0, B1), "normal order");
        _castTurn(k);

        // Flipped (turns 1-4): priority mirrored, slower first within a tier.
        uint256[] memory flipped = _mixedTurn(k);
        _assertOrder(flipped, _seq(B1, A0, B0, A1), "flipped order");
        assertTrue(keccak256(abi.encode(flipped)) != keccak256(abi.encode(normal)), "the flip changes the order");

        // Flipped turn 2: B0's switch still resolves before every move.
        uint256 t = _slotTurn(k, PROBE, 0, FAST, 0, SWITCH_MOVE_INDEX, 2, SLOW, 0);
        uint256[] memory order = log_.orderOf(t);
        assertEq(order.length, 3);
        assertEq(order[0], B1);
        assertEq(order[1], A0);
        assertEq(order[2], A1);
        assertEq(TargetLib.activeAt(log_.firstActives(t), 2), 2, "the first mover already sees B2 in slot B0");

        _slotTurn(k, NO_OP_MOVE_INDEX, 0, NO_OP_MOVE_INDEX, 0, NO_OP_MOVE_INDEX, 0, NO_OP_MOVE_INDEX, 0);
        _assertOrder(_mixedTurn(k), _seq(B1, A0, B2, A1), "turn 4 is still flipped");
        _assertOrder(_mixedTurn(k), _seq(A1, B2, A0, B1), "order restores after four turns");
    }

    function test_timeFlipDoublesRecastRestoresOrder() public {
        bytes32 k = _startDoubles();
        _castTurn(k);
        _assertOrder(_mixedTurn(k), _seq(B1, A0, B0, A1), "flipped order");
        // A0 recasts second; the rest of the turn keeps the flipped order it started with.
        uint256[] memory recast = log_.orderOf(_slotTurn(k, TIME_FLIP, 0, FAST, 0, PROBE, 0, SLOW, 0));
        assertEq(recast.length, 3);
        assertEq(recast[0], B1);
        assertEq(recast[1], B0);
        assertEq(recast[2], A1);
        _assertOrder(_mixedTurn(k), _seq(A1, B0, A0, B1), "recast ends the flip");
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
