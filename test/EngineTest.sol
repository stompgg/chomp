// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import "../lib/forge-std/src/Test.sol";

import "../src/Constants.sol";
import "../src/Enums.sol";
import "../src/Structs.sol";

import {DefaultRuleset} from "../src/DefaultRuleset.sol";

import {Engine} from "../src/Engine.sol";
import {IAbility} from "../src/abilities/IAbility.sol";
import {DefaultCommitManager} from "../src/commit-manager/DefaultCommitManager.sol";

import {IEffect} from "../src/effects/IEffect.sol";
import {StaminaRegen} from "../src/effects/StaminaRegen.sol";

import {IMoveSet} from "../src/moves/IMoveSet.sol";
import {DefaultRandomnessOracle} from "../src/rng/DefaultRandomnessOracle.sol";
import {IRandomnessOracle} from "../src/rng/IRandomnessOracle.sol";
import {CustomAttack} from "./mocks/CustomAttack.sol";

import {AfterDamageReboundEffect} from "./mocks/AfterDamageReboundEffect.sol";
import {EffectAbility} from "./mocks/EffectAbility.sol";
import {EffectAttack} from "./mocks/EffectAttack.sol";
import {ForceSwitchMove} from "./mocks/ForceSwitchMove.sol";
import {GlobalEffectAttack} from "./mocks/GlobalEffectAttack.sol";
import {InstantDeathEffect} from "./mocks/InstantDeathEffect.sol";
import {InstantDeathOnSwitchInEffect} from "./mocks/InstantDeathOnSwitchInEffect.sol";
import {MockRandomnessOracle} from "./mocks/MockRandomnessOracle.sol";
import {RawDamageMove} from "./mocks/RawDamageMove.sol";
import {SelfSwitchAndDamageMove} from "./mocks/SelfSwitchAndDamageMove.sol";

import {IEngineHook} from "../src/IEngineHook.sol";

import {OneTurnStatBoost} from "./mocks/OneTurnStatBoost.sol";
import {SingleInstanceEffect} from "./mocks/SingleInstanceEffect.sol";
import {SkipTurnMove} from "./mocks/SkipTurnMove.sol";
import {StaminaGainKOEffect} from "./mocks/StaminaGainKOEffect.sol";
import {TempStatBoostEffect} from "./mocks/TempStatBoostEffect.sol";

import {SinglesHelper} from "./abstract/SinglesHelper.sol";
import {DummyStatus} from "./mocks/DummyStatus.sol";
import {EditEffectAttack} from "./mocks/EditEffectAttack.sol";
import {SetEffectDataAttack} from "./mocks/SetEffectDataAttack.sol";
import {WideDataEffect} from "./mocks/WideDataEffect.sol";
import {
    FreshMoveContextAbility,
    FreshStatusContextAbility,
    TEST_CONTEXT_STATUS_CLASS
} from "./mocks/FreshMoveContextAbility.sol";

contract EngineTest is SinglesHelper {
    DefaultRandomnessOracle defaultOracle;

    address constant CARL = address(3);

    Mon dummyMon;
    IMoveSet dummyAttack;

    // Pack ForceSwitchMove extraData: bit 0 = playerIndex (0/1), bits 1..15 = monToSwitchIndex
    function _packForceSwitch(uint256 playerIndex, uint256 monToSwitchIndex) internal pure returns (uint16) {
        return uint16((playerIndex & 0x1) | (monToSwitchIndex << 1));
    }

    function setUp() public {
        _setUpSingles();
        defaultOracle = new DefaultRandomnessOracle();
        dummyAttack = new CustomAttack(
            typeCalc, CustomAttack.Args({TYPE: Type.Liquid, BASE_POWER: 0, ACCURACY: 0, STAMINA_COST: 0, PRIORITY: 0})
        );
        dummyMon = _mon(1, 1, 1, _moves(dummyAttack));
    }

    function _oracle() internal view override returns (IRandomnessOracle) {
        return defaultOracle;
    }

    /// @dev A Liquid mon whose combat stats are all 1, so a move's base power is its damage.
    function _mon(uint32 hp, uint32 stamina, uint32 speed, uint256[] memory moves, uint256 ability)
        internal
        pure
        returns (Mon memory)
    {
        return Mon({
            stats: MonStats({
                hp: hp,
                stamina: stamina,
                speed: speed,
                attack: 1,
                defense: 1,
                specialAttack: 1,
                specialDefense: 1,
                type1: Type.Liquid,
                type2: Type.None,
                critBonus: 0
            }),
            moves: moves,
            ability: ability
        });
    }

    function _mon(uint32 hp, uint32 stamina, uint32 speed, uint256[] memory moves) internal pure returns (Mon memory) {
        return _mon(hp, stamina, speed, moves, 0);
    }

    /// @dev A Liquid attack that always hits.
    function _hit(uint32 basePower, uint32 stamina, uint32 priority) internal returns (IMoveSet) {
        return new CustomAttack(
            typeCalc,
            CustomAttack.Args({
                TYPE: Type.Liquid, BASE_POWER: basePower, ACCURACY: 100, STAMINA_COST: stamina, PRIORITY: priority
            })
        );
    }

    // Helper function, creates a battle with two mons for Alice and Bob
    function _startDummyBattle() internal returns (bytes32) {
        Mon[] memory dummyTeam = _team(dummyMon);

        bytes32 battleKey = _start(dummyTeam, dummyTeam);

        return battleKey;
    }

    function test_afterMoveContextIsFreshAfterEarlierEffectRewrite() public {
        FreshMoveContextAbility observer = new FreshMoveContextAbility();
        Mon memory aliceMon = dummyMon;
        aliceMon.ability = uint256(uint160(address(observer)));

        bytes32 battleKey = _start(_team(aliceMon), _team(dummyMon));
        _sendIn(battleKey);

        // Alice authors move 0. The first AfterMove effect rewrites it to rest; the context-aware
        // observer runs second and must see the rewritten lane, not a pass-level snapshot.
        _turn(battleKey, 0, NO_OP_MOVE_INDEX, 0, 0);
        assertEq(observer.observedMoveIndex(), NO_OP_MOVE_INDEX, "context must reflect prior hook rewrite");
    }

    function test_roundEndContextIsFreshAfterEarlierEffectAddsStatus() public {
        FreshStatusContextAbility observer = new FreshStatusContextAbility();
        Mon memory aliceMon = dummyMon;
        aliceMon.ability = uint256(uint160(address(observer)));

        bytes32 battleKey = _start(_team(aliceMon), _team(dummyMon));
        _sendIn(battleKey);

        // Ability registration installs a writer before the observer. During RoundEnd the writer
        // adds a status, and the following opted-in hook must receive the new lane value.
        assertEq(
            observer.observedStatusClass(),
            TEST_CONTEXT_STATUS_CLASS,
            "context must reflect prior hook status mutation"
        );
    }

    function test_fasterSpeedKOsGameOver() public {
        IMoveSet normalAttack = _hit(10, 1, 0);
        uint256[] memory moves = _moves(normalAttack);
        Mon memory fastMon = _mon(10, 1, 2, moves);
        Mon memory slowMon = _mon(10, 1, 1, moves);
        Mon[] memory fastTeam = _team(fastMon);
        Mon[] memory slowTeam = _team(slowMon);
        bytes32 battleKey = _start(fastTeam, slowTeam);
        _sendIn(battleKey);

        // Let Alice and Bob commit and reveal to both choosing attack (move index 0)
        // (Alice should win because her mon is faster)
        _turn(battleKey, 0, 0, 0, 0);

        // Assert Alice wins
        assertEq(engine.getWinner(battleKey), ALICE);

        // Assert that the staminaDelta was set correctly
        assertEq(engine.getMonStateForBattle(battleKey, 0, 0, MonStateIndexName.Stamina), -1);
    }

    // Regression: getBattle must not revert when the battle has ended and its
    // BattleConfig storage slot was a recycled one. _handleGameOver runs
    // _freeStorageKey, which drops battleKeyToStorageKey[battleKey]. A later
    // getBattle(battleKey) then falls through to battleConfig[battleKey] — an
    // unwritten row whose teamRegistry reads as address(0). Pre-fix, the
    // unconditional teamRegistry.getExpAndLevelsForTeams call dispatched to the
    // zero address and reverted via the compiler-inserted extcodesize check.
    function test_getBattleAfterGameOverDoesNotRevert_recycledSlot() public {
        IMoveSet normalAttack = _hit(10, 1, 0);
        uint256[] memory moves = _moves(normalAttack);
        Mon memory fastMon = _mon(10, 1, 2, moves);
        Mon memory slowMon = _mon(10, 1, 1, moves);
        Mon[] memory fastTeam = _team(fastMon);
        Mon[] memory slowTeam = _team(slowMon);
        // Battle 1: free pool is empty, so storageKey == battleKey1.
        bytes32 battleKey1 = _start(fastTeam, slowTeam);
        _sendIn(battleKey1);
        _turn(battleKey1, 0, 0, 0, 0);
        assertEq(engine.getWinner(battleKey1), ALICE);

        // Battle 2: pops battleKey1 from the free pool and uses it as its storageKey.
        // battleKeyToStorageKey[battleKey2] = battleKey1; battleConfig[battleKey2] stays untouched.
        bytes32 battleKey2 = _start();
        _sendIn(battleKey2);
        _turn(battleKey2, 0, 0, 0, 0);
        assertEq(engine.getWinner(battleKey2), ALICE);
        // _commitRevealExecuteForAliceAndBob's final resetCallContext() clears
        // storageKeyForWrite, so getBattle falls through to _getStorageKey and
        // hits the deleted mapping — mirroring fresh-tx production behavior.
        // Pre-fix this reverted; post-fix the registry call is skipped and the
        // call returns with empty TeamLevelInfo while BattleData survives.
        (BattleConfigView memory cfg, BattleData memory data) = engine.getBattle(battleKey2);
        assertEq(data.p0, ALICE);
        assertEq(data.p1, BOB);
        assertEq(data.winnerIndex, 0);
        assertEq(cfg.p0Levels.monIds.length, 0);
        assertEq(cfg.p1Levels.monIds.length, 0);
    }

    function test_fasterPriorityKOsGameOver() public {
        // Initialize fast and slow mons
        IMoveSet slowAttack = _hit(10, 1, 0);
        IMoveSet fastAttack = _hit(10, 1, 1);
        uint256[] memory slowMoves = _moves(slowAttack);
        uint256[] memory fastMoves = _moves(fastAttack);
        Mon memory fastMon = _mon(10, 2, 2, slowMoves);
        Mon memory slowMon = _mon(10, 2, 1, fastMoves);
        Mon[] memory fastTeam = _team(fastMon);
        Mon[] memory slowTeam = _team(slowMon);
        bytes32 battleKey = _start(fastTeam, slowTeam);
        _sendIn(battleKey);

        // Let Alice and Bob commit and reveal to both choosing attack (move index 0)
        _turn(battleKey, 0, 0, 0, 0);

        // Assert Bob wins as he has faster priority on a slower mon
        assertEq(engine.getWinner(battleKey), BOB);

        // Assert that the staminaDelta was set correctly for Bob's mon
        assertEq(engine.getMonStateForBattle(battleKey, 1, 0, MonStateIndexName.Stamina), -1);
    }

    function _setup2v2FasterPriorityBattleAndForceSwitch() internal returns (bytes32) {
        // Initialize fast and slow mons
        IMoveSet slowAttack = _hit(10, 1, 0);
        IMoveSet fastAttack = _hit(10, 1, 1);
        uint256[] memory slowMoves = _moves(slowAttack);
        uint256[] memory fastMoves = _moves(fastAttack);
        Mon memory fastMon = _mon(10, 2, 2, slowMoves);
        Mon memory slowMon = _mon(10, 2, 1, fastMoves);
        Mon[] memory fastTeam = _team(fastMon, fastMon);
        Mon[] memory slowTeam = _team(slowMon, slowMon);

        bytes32 battleKey = _start(fastTeam, slowTeam);
        _sendIn(battleKey);

        // Let Alice and Bob commit and reveal to both choosing attack (move index 0)
        _turn(battleKey, 0, 0, 0, 0);

        // End result is Bob KO's Alice's mon (wins on priority even though lower speed), so Alice now needs to switch

        return battleKey;
    }

    function test_fasterPriorityKOsForcesSwitch() public {
        bytes32 battleKey = _setup2v2FasterPriorityBattleAndForceSwitch();

        // Check that Alice (p0) now has the playerSwitch flag set
        (, BattleData memory state) = engine.getBattle(battleKey);
        assertEq(state.playerSwitchForTurnFlag, 0);

        // Assert that Bob cannot commit anything because of the turn flag
        // (we just reuse Alice's move hash bc it doesn't matter)
        vm.startPrank(BOB);
        vm.expectRevert(DefaultCommitManager.PlayerNotAllowed.selector);
        commitManager.commitMove(battleKey, bytes32(0));

        // Reveal Alice's move, and advance game state
        vm.startPrank(ALICE);
        commitManager.revealMove(battleKey, SWITCH_MOVE_INDEX, uint104(0), uint16(1), false);
        engine.execute(battleKey);
        engine.resetCallContext();

        // Let Alice and Bob commit and reveal to both choosing attack (move index 0)
        _turn(battleKey, 0, 0, 0, 0);

        // Assert Bob wins as he has faster priority on a slower mon
        assertEq(engine.getWinner(battleKey), BOB);

        // Assert that the staminaDelta was set correctly for Bob's mon
        // (we used two attacks of 1 stamina, so -2)
        assertEq(engine.getMonStateForBattle(battleKey, 1, 0, MonStateIndexName.Stamina), -2);
    }

    function test_fasterPriorityKOsForcesSwitchCorrectlyFailsOnInvalidSwitchNoCommit() public {
        bytes32 battleKey = _setup2v2FasterPriorityBattleAndForceSwitch();

        // Check that Alice (p0) now has the playerSwitch flag set
        (, BattleData memory state) = engine.getBattle(battleKey);
        assertEq(state.playerSwitchForTurnFlag, 0);

        // Attempt to forcibly advance the game state
        // Game should revert because moves have not been set
        vm.expectRevert();
        engine.execute(battleKey);
    }

    function test_nonKOSubsequentMoves() public {
        IMoveSet normalAttack = _hit(5, 1, 0);
        uint256[] memory moves = _moves(normalAttack);
        Mon memory normalMon = _mon(10, 2, 2, moves);
        Mon[] memory team = _team(normalMon);
        bytes32 battleKey = _start(team, team);
        _sendIn(battleKey);

        // Let Alice and Bob commit and reveal to both choosing attack (move index 0)
        // (No mons are knocked out yet)
        _turn(battleKey, 0, 0, 0, 0);

        // Let Alice and Bob commit and reveal to both choosing attack again
        _turn(battleKey, 0, 0, 0, 0);

        // Both Alice and Bob's mons have the same speed, so the final priority player is rng % 2
        (, BattleData memory state) = engine.getBattle(battleKey);

        // Assert that the staminaDelta was set correctly (2 moves spent) for the winning mon
        assertEq(engine.getMonStateForBattle(battleKey, state.winnerIndex, 0, MonStateIndexName.Stamina), -2);
    }

    /// @dev ALICE switches to mon 1 while BOB uses a move with the given power and priority.
    function _switchAgainst(uint32 basePower, uint32 priority) internal returns (bytes32 battleKey) {
        Mon memory mon = _mon(10, 2, 2, _moves(_hit(basePower, 1, priority)));
        battleKey = _start(_team(mon, mon), _team(mon, mon));
        _sendIn(battleKey);
        _turn(battleKey, SWITCH_MOVE_INDEX, 0, 1, 0);
    }

    function test_switchPriorityIsFasterThanMove() public {
        bytes32 battleKey = _switchAgainst(5, 0);
        // The mon switched in takes the hit.
        assertEq(engine.getBattleContext(battleKey).p0ActiveMonIndex, 1);
        assertEq(engine.getMonStateForBattle(battleKey, 0, 1, MonStateIndexName.Hp), -5);
    }

    function test_switchPriorityIsSlowerThanSuperfastMove() public {
        bytes32 battleKey = _switchAgainst(5, 7);
        // The mon switched out takes the hit.
        assertEq(engine.getBattleContext(battleKey).p0ActiveMonIndex, 1);
        assertEq(engine.getMonStateForBattle(battleKey, 0, 0, MonStateIndexName.Hp), -5);
    }

    function test_switchPriorityIsSlowerThanSuperfastMoveWithKO() public {
        bytes32 battleKey = _switchAgainst(10, 7);
        // The KO eats the switch, so Alice has to make it again on her own turn.
        (, BattleData memory state) = engine.getBattle(battleKey);
        assertEq(state.playerSwitchForTurnFlag, 0);
    }

    function test_defaultStaminaRegenEffect() public {
        IMoveSet superFastAttack = _hit(5, 1, 7);
        uint256[] memory moves = _moves(superFastAttack);
        Mon memory normalMon = _mon(10, 2, 2, moves);
        Mon[] memory team = _team(normalMon, normalMon);
        StaminaRegen regen = new StaminaRegen();
        IEffect[] memory effects = new IEffect[](1);
        effects[0] = regen;
        DefaultRuleset rules = new DefaultRuleset(engine, effects);
                defaultRegistry.setTeam(ALICE, team);
        defaultRegistry.setTeam(BOB, team);

        bytes32 battleKey = _startBattle(
            engine, defaultOracle, defaultRegistry, matchmaker, new IEngineHook[](0), rules, address(commitManager)
        );

        _sendIn(battleKey);

        // Let Alice and Bob commit and reveal to both choosing attack (move index 0)
        // (No mons are knocked out yet)
        _turn(battleKey, 0, 0, 0, 0);

        // Assert that the staminaDelta was set correctly (now back to 0)
        assertEq(engine.getMonStateForBattle(battleKey, 0, 0, MonStateIndexName.Stamina), 0);
    }

    function test_accuracyWorksAsExpectedWithRNG() public {
        // Deploy a custom RNG oracle that returns a fixed value
        MockRandomnessOracle mockOracle = new MockRandomnessOracle();
        mockOracle.setRNG(1);

        IMoveSet normalAttack = _hit(5, 1, 0);
        IMoveSet inaccurateAttack = new CustomAttack(
            typeCalc, CustomAttack.Args({TYPE: Type.Liquid, BASE_POWER: 5, ACCURACY: 1, STAMINA_COST: 1, PRIORITY: 0})
        );
        uint256[] memory normalMoves = _moves(normalAttack);
        uint256[] memory inaccurateMoves = _moves(inaccurateAttack);
        Mon memory normalMon = _mon(10, 2, 2, normalMoves);
        Mon memory inaccurateMon = _mon(10, 2, 2, inaccurateMoves);
        Mon[] memory normalTeam = _team(normalMon);
        Mon[] memory inaccurateTeam = _team(inaccurateMon);

        // Initialize battle with custom rng oracle
                defaultRegistry.setTeam(ALICE, normalTeam);
        defaultRegistry.setTeam(BOB, inaccurateTeam);

        bytes32 battleKey = _startBattle(engine, mockOracle, defaultRegistry, matchmaker, address(commitManager));

        _sendIn(battleKey);

        // Let Alice and Bob commit and reveal to both choosing attack (move index 0)
        _turn(battleKey, 0, 0, 0, 0);

        // Assert that Bob's move missed (did no damage)
        assertEq(engine.getMonStateForBattle(battleKey, 0, 0, MonStateIndexName.Hp), 0);

        // Assert that Alice's move did damage
        assertEq(engine.getMonStateForBattle(battleKey, 1, 0, MonStateIndexName.Hp), -5);
    }

    // Ensure that we cannot write to mon state when there is no active execute() call in the call stack
    function test_ensureWritingToStateFailsWhenNotInCallStack() public {
        _startDummyBattle();

        // Updating mon state directly should revert
        vm.startPrank(ALICE);
        vm.expectRevert(Engine.NoWriteAllowed.selector);
        engine.updateMonState(0, 0, MonStateIndexName.Hp, 0);

        // Adding effect directly should revert
        vm.startPrank(ALICE);
        vm.expectRevert(Engine.NoWriteAllowed.selector);
        engine.addEffect(0, 0, IEffect(address(0)), 0);

        // Deleting effect directly should revert
        vm.startPrank(ALICE);
        vm.expectRevert(Engine.NoWriteAllowed.selector);
        engine.removeEffect(0, 0, 0);
    }

    /// @dev ALICE attacks with the given power and priority; BOB's move kills its target at round end.
    function _attackIntoDeathTouch(uint256 teamSize, uint32 basePower, uint32 priority)
        internal
        returns (bytes32 battleKey)
    {
        Mon memory attacker = _mon(10, 1, 2, _moves(_hit(basePower, 1, priority)));
        IMoveSet deathTouch = new EffectAttack(
            new InstantDeathEffect(), EffectAttack.Args({TYPE: Type.Liquid, STAMINA_COST: 1, PRIORITY: 1})
        );
        Mon memory toucher = _mon(10, 1, 2, _moves(deathTouch));
        battleKey = teamSize == 1
            ? _start(_team(attacker), _team(toucher))
            : _start(_team(attacker, attacker), _team(toucher, toucher));
        _sendIn(battleKey);
        _turn(battleKey, 0, 0, 0, 0);
    }

    function test_effectAppliedByAttackCanKOForGameEnd() public {
        assertEq(engine.getWinner(_attackIntoDeathTouch(1, 5, 7)), BOB);
    }

    function test_moveKOSupersedesRoundEndEffectKOForGameEnd() public {
        // Alice's KO ends the game before the round does.
        assertEq(engine.getWinner(_attackIntoDeathTouch(1, 10, 7)), ALICE);
    }

    function test_effectAppliedByAttackCanKOAndForceSwitch() public {
        bytes32 battleKey = _attackIntoDeathTouch(2, 5, 7);
        // Only Alice acts: she can reveal without a commit.
        vm.startPrank(ALICE);
        commitManager.revealMove(battleKey, SWITCH_MOVE_INDEX, uint104(0), uint16(1), false);
        engine.execute(battleKey);
        assertEq(engine.getBattleContext(battleKey).p0ActiveMonIndex, 1);
    }

    function test_moveKOAndEffectKOLeadToDualSwapAndSwapSucceeds() public {
        // Bob touches first, then falls to the attack: both sides need a new mon.
        bytes32 battleKey = _attackIntoDeathTouch(2, 10, 0);
        _turn(battleKey, SWITCH_MOVE_INDEX, SWITCH_MOVE_INDEX, 1, 1);
        assertEq(engine.getBattleContext(battleKey).p0ActiveMonIndex, 1);
        assertEq(engine.getBattleContext(battleKey).p1ActiveMonIndex, 1);
    }

    function test_effectAppliedByAttackCorrectlyAppliesToTargetedMonEvenAfterSwitch() public {
        // Mon that has a temporary stat boost effect
        IEffect statBoost = new OneTurnStatBoost();
        uint256[] memory moves = new uint256[](1);

        // Create new effect attack that applies the temporary stat boost effect
        IMoveSet effectAttack =
            new EffectAttack(statBoost, EffectAttack.Args({TYPE: Type.Liquid, STAMINA_COST: 1, PRIORITY: 1}));
        moves[0] = uint256(uint160(address(effectAttack)));
        Mon memory mon = _mon(10, 2, 2, moves);
        Mon[] memory team = _team(mon, mon);

        bytes32 battleKey = _start(team, team);
        _sendIn(battleKey);

        // Alice swaps to mon index 1, and Bob applies the effect
        // The effect should be applied to mon index 1 for Alice but only during the duration of the turn
        // (We have a check for 2 instead of 1 to avoid confusing it with the base case state)
        _turn(battleKey, SWITCH_MOVE_INDEX, 0, uint16(1), 0);

        // Both hooks apply the same-keyed +100% Attack multiply (they merge): onApply takes base 1
        // -> 2 (delta +1), onRoundEnd -> 4 (delta +3). The +3 confirms BOTH hooks ran on the
        // post-switch mon (delta would be +1 if only onApply had run).
        assertEq(engine.getMonStateForBattle(battleKey, 0, 1, MonStateIndexName.Attack), 3);
    }

    function test_shouldSkipTurnFlagWorks() public {
        IMoveSet normalAttack = _hit(5, 1, 6);
        uint256[] memory moves = _moves(normalAttack);
        Mon memory normalMon = _mon(10, 1, 2, moves);
        // Skip Turn attack to skip move
        IMoveSet skipAttack = new SkipTurnMove(SkipTurnMove.Args({TYPE: Type.Liquid, STAMINA_COST: 1, PRIORITY: 7}));
        uint256[] memory skipMoves = _moves(skipAttack);
        Mon memory skipMon = _mon(10, 1, 2, skipMoves);
        Mon[] memory team = _team(normalMon);
        Mon[] memory skipTeam = _team(skipMon);
        bytes32 battleKey = _start(team, skipTeam);
        _sendIn(battleKey);

        // Both player pick move index 0
        // Bob goes for a fast skip turn effect
        // Alice tries to go fast for a lethal effect
        // Bob should win priority and inflict skip turn effect
        _turn(battleKey, 0, 0, 0, 0);

        // Assert no winner, and no damage dealt
        assertEq(engine.getWinner(battleKey), address(0));
        assertEq(engine.getMonStateForBattle(battleKey, 1, 0, MonStateIndexName.Hp), 0);
    }

    /// @dev ALICE's mons carry a force-switch move of the given priority; BOB's hit for 5 at priority 1.
    function _startForceSwitch(uint32 priority) internal returns (bytes32 battleKey) {
        IMoveSet forceSwitch =
            new ForceSwitchMove(ForceSwitchMove.Args({TYPE: Type.Liquid, STAMINA_COST: 1, PRIORITY: priority}));
        Mon memory switcher = _mon(10, 1, 2, _moves(forceSwitch));
        Mon memory attacker = _mon(10, 1, 2, _moves(_hit(5, 1, 1)));
        battleKey = _start(_team(switcher, switcher), _team(attacker, attacker));
        _sendIn(battleKey);
    }

    function test_forceSwitchMoveCorrectlySwitchesNonPriorityPlayerEndOfRound() public {
        bytes32 battleKey = _startForceSwitch(0);
        _turn(battleKey, 0, 0, _packForceSwitch(1, 1), 0);
        assertEq(engine.getBattleContext(battleKey).p1ActiveMonIndex, 1);
        assertEq(engine.getMonStateForBattle(battleKey, 0, 0, MonStateIndexName.Hp), -5);
    }

    function test_forceSwitchMoveCorrectlySwitchesPriorityPlayerAfterAttacking() public {
        bytes32 battleKey = _startForceSwitch(2);
        _turn(battleKey, 0, 0, _packForceSwitch(0, 1), 0);
        // Alice's new mon takes the hit.
        assertEq(engine.getBattleContext(battleKey).p0ActiveMonIndex, 1);
        assertEq(engine.getMonStateForBattle(battleKey, 0, 1, MonStateIndexName.Hp), -5);
    }

    /// @dev Mon 0 is already active, so switching either side to it does nothing and the turn plays on.
    function test_forceSwitchMoveIgnoresInvalidSwitchTarget() public {
        for (uint256 side; side < 2; ++side) {
            bytes32 battleKey = _startForceSwitch(2);
            _turn(battleKey, 0, 0, _packForceSwitch(side, 0), 0);
            assertEq(engine.getBattleContext(battleKey).p0ActiveMonIndex, 0);
            assertEq(engine.getBattleContext(battleKey).p1ActiveMonIndex, 0);
            assertEq(engine.getMonStateForBattle(battleKey, 0, 0, MonStateIndexName.Hp), -5);
        }
    }

    /// @dev Every mon has [force switch, a hazard of the given priority that kills whoever enters].
    function _startHazard(uint32 hazardPriority) internal returns (bytes32 battleKey) {
        uint256[] memory moves = new uint256[](2);
        moves[0] = uint256(
            uint160(
                address(new ForceSwitchMove(ForceSwitchMove.Args({TYPE: Type.Liquid, STAMINA_COST: 1, PRIORITY: 1})))
            )
        );
        moves[1] = uint256(
            uint160(
                address(
                    new GlobalEffectAttack(
                        new InstantDeathOnSwitchInEffect(),
                        GlobalEffectAttack.Args({TYPE: Type.Liquid, STAMINA_COST: 1, PRIORITY: hazardPriority})
                    )
                )
            )
        );
        Mon memory mon = _mon(10, 1, 2, moves);
        battleKey = _start(_team(mon, mon), _team(mon, mon));
        _sendIn(battleKey);
    }

    /// @dev `side`'s mon 1 entered, fell, and has to be replaced.
    function _assertFellOnEntry(bytes32 battleKey, uint256 side) internal view {
        (, BattleData memory state) = engine.getBattle(battleKey);
        assertEq(state.playerSwitchForTurnFlag, side);
        assertEq(engine.getMonStateForBattle(battleKey, side, 1, MonStateIndexName.IsKnockedOut), 1);
    }

    function test_effectOnSwitchInFromSwitchMoveKOsAndForcesSwitch() public {
        // Alice's own move switches either side into the hazard.
        for (uint256 side; side < 2; ++side) {
            bytes32 battleKey = _startHazard(2);
            _turn(battleKey, 0, 1, _packForceSwitch(side, 1), 0);
            _assertFellOnEntry(battleKey, side);
        }
    }

    function test_effectOnSwitchInFromDirectSwitchMoveKOsAndForcesSwitch() public {
        bytes32 battleKey = _startHazard(10); // Lands before the switch
        _turn(battleKey, SWITCH_MOVE_INDEX, 1, 1, 0);
        _assertFellOnEntry(battleKey, 0);
    }

    /// @dev A 1 HP mon whose ability kills it at the end of the round it enters.
    function _doomedMon(uint256[] memory moves) internal returns (Mon memory) {
        return _mon(1, 1, 1, moves, uint160(address(new EffectAbility(new InstantDeathEffect()))));
    }

    function test_abilityOnSwitchInKOsAndLeadsToGameOver() public {
        uint256[] memory noMoves = new uint256[](0);
        bytes32 battleKey = _start(_team(_doomedMon(noMoves)), _team(_mon(1, 1, 1, noMoves)));
        _sendIn(battleKey);
        assertEq(engine.getWinner(battleKey), BOB);
    }

    function test_abilityOnLaterSwitchInKOsAndForcesSwitch() public {
        uint256[] memory switchMoves = _moves(
            new ForceSwitchMove(ForceSwitchMove.Args({TYPE: Type.Liquid, STAMINA_COST: 1, PRIORITY: 2}))
        );
        Mon memory attacker = _mon(10, 1, 2, _moves(_hit(5, 1, 1)));
        // Entering through a move or a plain switch makes no difference.
        for (uint256 i; i < 2; ++i) {
            bytes32 battleKey =
                _start(_team(_mon(10, 1, 2, switchMoves), _doomedMon(switchMoves)), _team(attacker, attacker));
            _sendIn(battleKey);
            if (i == 0) {
                _turn(battleKey, 0, 0, _packForceSwitch(0, 1), 0);
            } else {
                _turn(battleKey, SWITCH_MOVE_INDEX, 0, 1, 0);
            }
            _assertFellOnEntry(battleKey, 0);
        }
    }

    // attack that applies effect can only apply once (checks using an effect that writes to global KV)
    function test_attackThatAppliesEffectCanOnlyApplyOnce() public {
        // Single instance effect
        IEffect singleInstanceEffect = new SingleInstanceEffect();
        IMoveSet effectAttack = new EffectAttack(
            singleInstanceEffect, EffectAttack.Args({TYPE: Type.Liquid, STAMINA_COST: 1, PRIORITY: 1})
        );
        uint256[] memory moves = _moves(effectAttack);
        Mon memory mon = _mon(10, 2, 2, moves);
        Mon[] memory team = _team(mon);

        bytes32 battleKey = _start(team, team);
        _sendIn(battleKey);

        // Alice and Bob both select attacks (they should apply the single instance effect on hit)
        _turn(battleKey, 0, 0, 0, 0);

        // Alice and Bob again both select attacks again
        _turn(battleKey, 0, 0, 0, 0);

        // Assert that the effect was only applied once
        (EffectInstance[] memory effects0,) = engine.getEffects(battleKey, 0, 0);
        (EffectInstance[] memory effects1,) = engine.getEffects(battleKey, 1, 0);
        assertEq(effects0.length, 1);
        assertEq(effects1.length, 1);
    }

    function test_onMonSwitchOutHookWorksWithTempStatBoost() public {
        // Mon that has a temporary stat boost effect
        IEffect temporaryStatBoostEffect = new TempStatBoostEffect();
        uint256[] memory moves = new uint256[](1);

        // Create new effect attack that applies the temporary stat boost effect
        IMoveSet effectAttack = new EffectAttack(
            temporaryStatBoostEffect, EffectAttack.Args({TYPE: Type.Liquid, STAMINA_COST: 1, PRIORITY: 1})
        );
        moves[0] = uint256(uint160(address(effectAttack)));
        Mon memory mon = _mon(10, 2, 2, moves);
        Mon[] memory team = _team(mon, mon);

        bytes32 battleKey = _start(team, team);
        _sendIn(battleKey);

        // Alice and Bob both select attacks (they should apply the temporary stat boost effect)
        _turn(battleKey, 0, 0, 0, 0);

        // Assert that the temporary stat boost effect was applied to both mons
        assertEq(engine.getMonStateForBattle(battleKey, 0, 0, MonStateIndexName.Attack), 1);
        assertEq(engine.getMonStateForBattle(battleKey, 1, 0, MonStateIndexName.Attack), 1);

        // Alice and Bob both switch to mon index 1
        _turn(battleKey, SWITCH_MOVE_INDEX, SWITCH_MOVE_INDEX, uint16(1), uint16(1));

        // Assert that the temporary stat boost effect was removed from both mons
        assertEq(engine.getMonStateForBattle(battleKey, 0, 1, MonStateIndexName.Attack), 0);
        assertEq(engine.getMonStateForBattle(battleKey, 1, 1, MonStateIndexName.Attack), 0);
    }

    function test_afterDamageHookRuns() public {
        // Create an attack that adds the rebound effect to the caller
        IEffect reboundEffect = new AfterDamageReboundEffect();
        uint256[] memory moves = new uint256[](2);
        IMoveSet reboundAttack =
            new EffectAttack(reboundEffect, EffectAttack.Args({TYPE: Type.Liquid, STAMINA_COST: 1, PRIORITY: 1}));
        moves[0] = uint256(uint160(address(reboundAttack)));
        IMoveSet normalAttack = _hit(5, 1, 0);
        moves[1] = uint256(uint160(address(normalAttack)));

        Mon memory mon = _mon(10, 2, 2, moves);

        // Create both teams (teams of length 1)
        Mon[] memory team = _team(mon);

        bytes32 battleKey = _start(team, team);
        _sendIn(battleKey);

        // Alice and Bob both select attacks, both of them are move index 0 (do damage rebound)
        _turn(battleKey, 0, 0, 0, 0);

        // Alice and Bob both select attacks, both of them are move index 1 (normal attack)
        _turn(battleKey, 1, 1, 0, 0);

        // Assert that the rebound effect was applied to both mons
        // (both have done no damage now)
        assertEq(engine.getMonStateForBattle(battleKey, 0, 0, MonStateIndexName.Hp), 0);
        assertEq(engine.getMonStateForBattle(battleKey, 1, 0, MonStateIndexName.Hp), 0);
    }

    function test_doubleCommitOrDoubleRevealReverts() public {
        uint256[] memory moves = new uint256[](0);
        Mon memory mon = _mon(10, 2, 2, moves);

        // Create both teams (teams of length 1)
        Mon[] memory team = _team(mon, mon);

                // Start battle
        bytes32 battleKey = _start(team, team);

        // Alice commits to swapping in mon index 1
        uint104 salt = 0;
        bytes32 aliceMoveHash = keccak256(abi.encodePacked(SWITCH_MOVE_INDEX, salt, uint16(1)));
        vm.startPrank(ALICE);
        commitManager.commitMove(battleKey, aliceMoveHash);

        // Alice cannot commit again
        vm.expectRevert(DefaultCommitManager.AlreadyCommited.selector);
        commitManager.commitMove(battleKey, aliceMoveHash);

        // Bob reveals
        vm.startPrank(BOB);
        commitManager.revealMove(battleKey, SWITCH_MOVE_INDEX, salt, uint16(1), false);

        // Bob cannot reveal twice
        vm.expectRevert(DefaultCommitManager.AlreadyRevealed.selector);
        commitManager.revealMove(battleKey, SWITCH_MOVE_INDEX, salt, uint16(1), false);

        // Alice reveals but does not execute
        vm.startPrank(ALICE);
        commitManager.revealMove(battleKey, SWITCH_MOVE_INDEX, salt, uint16(1), false);

        // Second reveal should also fail
        vm.expectRevert(DefaultCommitManager.AlreadyRevealed.selector);
        commitManager.revealMove(battleKey, SWITCH_MOVE_INDEX, salt, uint16(1), false);
    }

    function test_cannotCommitToEndedBattle() public {
        uint256[] memory empty = new uint256[](0);
        Mon memory mon = _mon(10, 2, 2, empty);
        Mon[] memory team = _team(mon);
        bytes32 battleKey = _start(team, team);

        // Both players send in mon index 0
        _sendIn(battleKey);

        // Bob does nothing — let the battle stall out.

        // Run past MAX_BATTLE_DURATION so anyone can force-end it (awards p0 = ALICE).
        vm.warp(block.timestamp + MAX_BATTLE_DURATION + 1);

        // End the battle
        engine.end(battleKey);

        // Check that ALICE wins (p0 wins the force-end)
        assertEq(engine.getWinner(battleKey), ALICE);

        // // Bob should not be able to commit to the ended battle
        vm.startPrank(BOB);
        vm.expectRevert(DefaultCommitManager.BattleAlreadyComplete.selector);
        commitManager.commitMove(battleKey, bytes32(0));
    }

    function test_forfeitAwardsOtherPlayer() public {
        bytes32 battleKey = _startDummyBattleWithTwoMons();
        vm.warp(vm.getBlockTimestamp() + 1);

        vm.startPrank(ALICE);
        engine.forfeit(battleKey);
        assertEq(engine.getWinner(battleKey), BOB);

        // The ended battle rejects further play
        vm.startPrank(BOB);
        vm.expectRevert(DefaultCommitManager.BattleAlreadyComplete.selector);
        commitManager.commitMove(battleKey, bytes32(0));
    }

    function test_forfeitByP1AwardsP0() public {
        bytes32 battleKey = _startDummyBattleWithTwoMons();
        vm.warp(vm.getBlockTimestamp() + 1);

        vm.startPrank(BOB);
        engine.forfeit(battleKey);
        assertEq(engine.getWinner(battleKey), ALICE);
    }

    function test_forfeitRevertsForNonPlayer() public {
        bytes32 battleKey = _startDummyBattleWithTwoMons();
        vm.warp(vm.getBlockTimestamp() + 1);

        vm.startPrank(CARL);
        vm.expectRevert(Engine.NotPlayerInBattle.selector);
        engine.forfeit(battleKey);
    }

    function test_forfeitRevertsWhenGameAlreadyOver() public {
        bytes32 battleKey = _startDummyBattleWithTwoMons();
        vm.warp(vm.getBlockTimestamp() + 1);

        vm.startPrank(ALICE);
        engine.forfeit(battleKey);
        vm.expectRevert(Engine.GameAlreadyOver.selector);
        engine.forfeit(battleKey);
    }

    function test_forfeitInStartBlock() public {
        bytes32 battleKey = _startDummyBattleWithTwoMons();

        vm.startPrank(ALICE);
        engine.forfeit(battleKey);
        assertEq(engine.getWinner(battleKey), BOB, "forfeit in the start block settles the battle");
    }

    // Helper function, creates a battle with two mons each for Alice and Bob
    function _startDummyBattleWithTwoMons() internal returns (bytes32) {
        uint256[] memory moves = new uint256[](1);
        Mon memory dummyMon2 = _mon(1, 1, 1, moves);

        Mon[] memory dummyTeam = _team(dummyMon2, dummyMon2);

                // Setup battle
        bytes32 battleKey = _start(dummyTeam, dummyTeam);

        return battleKey;
    }

    function test_anyoneCanFillP1() public {
        Mon[] memory dummyTeam = new Mon[](1);
        uint256[] memory moves = new uint256[](0);
        dummyTeam[0] = _mon(1, 1, 1, moves);

                defaultRegistry.setTeam(ALICE, dummyTeam);
        defaultRegistry.setTeam(BOB, dummyTeam);

        // Authorize matchmaker
        vm.startPrank(ALICE);
        address[] memory makersToAdd = new address[](1);
        makersToAdd[0] = address(matchmaker);
        address[] memory makersToRemove = new address[](0);
        engine.updateMatchmakers(makersToAdd, makersToRemove);
        vm.startPrank(BOB);
        engine.updateMatchmakers(makersToAdd, makersToRemove);

        // Create a battle with Alice as p0 and zero address as p1
        vm.startPrank(ALICE);
        bytes32 salt = "";
        uint96 p0TeamIndex = 0;
        uint256[] memory p0TeamIndices = defaultRegistry.getMonRegistryIndicesForTeam(ALICE, p0TeamIndex);
        bytes32 p0TeamHash = keccak256(abi.encodePacked(salt, p0TeamIndex, p0TeamIndices));
        ProposedBattle memory proposal = ProposedBattle({
            p0: ALICE,
            p0TeamIndex: 0,
            p0TeamHash: p0TeamHash,
            p1: address(0),
            p1TeamIndex: 0,
            teamRegistry: defaultRegistry,
            rngOracle: defaultOracle,
            ruleset: IRuleset(address(0)),
            engineHooks: new IEngineHook[](0),
            moveManager: address(0),
            matchmaker: matchmaker
        });
        bytes32 battleKey = matchmaker.proposeBattle(proposal);
        vm.startPrank(BOB);
        // Set battleKey to be updated battle key
        battleKey = matchmaker.acceptBattle(battleKey, 0, matchmaker.getBattleProposalIntegrityHash(proposal));
        vm.startPrank(ALICE);
        matchmaker.confirmBattle(battleKey, salt, p0TeamIndex);

        // Verify Bob is now p1
        assertEq(engine.getBattleContext(battleKey).p1, BOB);
    }

    /*
    Checks that:
    - reveal for player who has to commit) correctly reverts if they haven't committed
    - reveal for player who does not have to commit() correctly reverts if the other player hasn't committed
    - non-players cannot commit or reveal
    - revealing an invalid move reverts
    - after revealing a valid move, auto-execute advances game state
    */
    function test_turn0DefaultCommitManagerValidPreimage() public {
        bytes32 battleKey = _startDummyBattleWithTwoMons();
        uint104 salt = 0;
        uint16 extraData = uint16(0);
        bytes32 moveHash = keccak256(abi.encodePacked(SWITCH_MOVE_INDEX, salt, extraData));

        // Ensure Alice cannot reveal yet because Alice has not yet committed
        // It is turn 0, so Alice must first commit then reveal
        // We will attempt to calculate the preimage, which will fail
        vm.startPrank(ALICE);
        vm.expectRevert(DefaultCommitManager.WrongPreimage.selector);
        commitManager.revealMove(battleKey, SWITCH_MOVE_INDEX, salt, extraData, true);
        engine.resetCallContext();
        // Ensure Bob cannot commit as they only need to reveal
        vm.startPrank(BOB);
        vm.expectRevert(DefaultCommitManager.PlayerNotAllowed.selector);
        commitManager.commitMove(battleKey, moveHash);

        // Bob cannot reveal yet as Alice has not committed
        vm.expectRevert(DefaultCommitManager.RevealBeforeOtherCommit.selector);
        commitManager.revealMove(battleKey, SWITCH_MOVE_INDEX, salt, extraData, true);
        engine.resetCallContext();
        // Ensure Carl cannot commit as they are not in the battle
        vm.startPrank(CARL);
        vm.expectRevert(DefaultCommitManager.NotP0OrP1.selector);
        commitManager.commitMove(battleKey, moveHash);

        // Carl should also be unable to reveal
        vm.expectRevert(DefaultCommitManager.NotP0OrP1.selector);
        commitManager.revealMove(battleKey, SWITCH_MOVE_INDEX, salt, extraData, true);
        engine.resetCallContext();
        // Let Alice commit the first move (switching in mon index 0)
        vm.startPrank(ALICE);
        commitManager.commitMove(battleKey, moveHash);

        // Bob reveals (reveal-time move validation is gone; illegal moves are engine-skipped)
        vm.startPrank(BOB);
        commitManager.revealMove(battleKey, SWITCH_MOVE_INDEX, salt, extraData, true);
        engine.resetCallContext();
        // Alice reveals her move
        vm.startPrank(ALICE);
        commitManager.revealMove(battleKey, SWITCH_MOVE_INDEX, salt, extraData, true);
        engine.resetCallContext();
        // Assert that the game state executed
        uint256 turnId = engine.getTurnIdForBattleState(battleKey);
        assertEq(turnId, 1);
    }

    /*
    Checks that:
    - committing an invalid state prevents reveal
    - advancing state has the same reverts as expected, but now for the other player index
    */
    function test_turn0DefaultCommitManagerInvalidPreimage() public {
        bytes32 battleKey = _startDummyBattleWithTwoMons();

        // Let Alice commit to choosing switch
        uint104 salt = 0;
        uint16 extraData = uint16(0);
        bytes32 moveHash = keccak256(abi.encodePacked(SWITCH_MOVE_INDEX, salt, extraData));

        // Let Alice commit the first move (switching in mon index 0)
        vm.startPrank(ALICE);
        commitManager.commitMove(battleKey, moveHash);

        // Let Bob reveal their invalid move index of 0
        vm.startPrank(BOB);
        commitManager.revealMove(battleKey, SWITCH_MOVE_INDEX, salt, extraData, true);
        engine.resetCallContext();
        // Alice reveals her move incorrectly, leading to an error
        vm.startPrank(ALICE);
        vm.expectRevert(DefaultCommitManager.WrongPreimage.selector);
        commitManager.revealMove(battleKey, 0, salt, extraData, true);
        engine.resetCallContext();
        // Alice correctly reveals her move, advancing the game state
        commitManager.revealMove(battleKey, SWITCH_MOVE_INDEX, salt, extraData, true);
        engine.resetCallContext();
        // New turn, both players swap to mon index 1
        extraData = uint16(1);
        moveHash = keccak256(abi.encodePacked(SWITCH_MOVE_INDEX, salt, extraData));

        // Ensure Bob cannot reveal yet because Bob has not yet committed
        // It is turn 1, so Bob must first commit then reveal
        // We will attempt to calculate the preimage, which will fail
        vm.startPrank(BOB);
        vm.expectRevert(DefaultCommitManager.WrongPreimage.selector);
        commitManager.revealMove(battleKey, SWITCH_MOVE_INDEX, salt, extraData, true);
        engine.resetCallContext();
        // Ensure Alice cannot commit as they only need to reveal
        vm.startPrank(ALICE);
        vm.expectRevert(DefaultCommitManager.PlayerNotAllowed.selector);
        commitManager.commitMove(battleKey, moveHash);

        // Alice cannot reveal yet as Bob has not committed
        vm.expectRevert(DefaultCommitManager.RevealBeforeOtherCommit.selector);
        commitManager.revealMove(battleKey, SWITCH_MOVE_INDEX, salt, extraData, true);
        engine.resetCallContext();
        // Let Bob commit the first move (switching in mon index 0)
        vm.startPrank(BOB);
        commitManager.commitMove(battleKey, moveHash);

        // Alice reveals (reveal-time move validation is gone; illegal moves are engine-skipped)
        vm.startPrank(ALICE);
        commitManager.revealMove(battleKey, SWITCH_MOVE_INDEX, salt, extraData, true);
        engine.resetCallContext();
        // Bob reveals their move
        vm.startPrank(BOB);
        commitManager.revealMove(battleKey, SWITCH_MOVE_INDEX, salt, extraData, true);
        engine.resetCallContext();
        // Assert that the game state executed
        uint256 turnId = engine.getTurnIdForBattleState(battleKey);
        assertEq(turnId, 2);
    }

    function test_secondBattleDifferentBattleKey() public {
        bytes32 battleKey = _startDummyBattleWithTwoMons();
        vm.warp(block.timestamp + MAX_BATTLE_DURATION + 1);
        vm.startPrank(BOB);
        engine.end(battleKey);
        bytes32 newBattleKey = _startDummyBattleWithTwoMons();
        assertNotEq(battleKey, newBattleKey);
    }

    function test_swapPlusDamageCorrectlySetsSwitchForTurnFlagAndSkipsKOMove() public {
        uint256[] memory moves = new uint256[](1);
        moves[0] = uint256(uint160(address(new SelfSwitchAndDamageMove(1))));
        Mon memory mon = _createMon();
        mon.moves = moves;
        Mon[] memory team = new Mon[](2);
        Mon memory fastMon = _createMon();
        fastMon.moves = moves;
        fastMon.stats.speed = 2;
        team[0] = mon;
        team[1] = fastMon;
        bytes32 battleKey = _start(team, team);
        // Alice sends in mon index 0, Bob sends in the fast mon
        _turn(battleKey, SWITCH_MOVE_INDEX, SWITCH_MOVE_INDEX, 0, 1);
        // Both players pick move index 0
        _turn(battleKey, 0, 0, 1, 0);
        // Switch for turn flag should be 0, Bob's active mon index should now be 0
        (, BattleData memory state) = engine.getBattle(battleKey);
        assertEq(state.playerSwitchForTurnFlag, 0);
        assertEq(engine.getBattleContext(battleKey).p1ActiveMonIndex, 0);
    }

    // `AttackCalculator._calculateDamageCore` clamps a huge rawDamage to `type(int32).max` and hands
    // it back as a legitimate damage value, so `_dealDamageInternal` must absorb it. Subtracting it
    // from an already-negative hpDelta underflows int32 — which in 0.8 reverts, wedging the battle.
    function test_dealDamageAbsorbsClampedMaxWithoutUnderflow() public {
        uint256[] memory moves = new uint256[](2);
        moves[0] = uint256(uint160(address(new RawDamageMove(2))));
        moves[1] = uint256(uint160(address(new RawDamageMove(type(int32).max))));
        Mon memory mon = _createMon();
        mon.moves = moves;
        mon.stats.hp = 100;
        Mon[] memory team = _team(mon, mon);
        bytes32 battleKey = _start(team, team);
        _sendIn(battleKey);

        // Chip both actives so neither hpDelta is the cleared sentinel any more.
        _turn(battleKey, 0, 0, 0, 0);
        assertEq(engine.getMonStateForBattle(battleKey, 1, 0, MonStateIndexName.Hp), -2);

        // The clamped max lands on a mon already sitting at a negative hpDelta.
        _turn(battleKey, 1, NO_OP_MOVE_INDEX, 0, 0);

        // It should read as a KO, not revert and not wrap to a positive hpDelta.
        assertEq(engine.getMonStateForBattle(battleKey, 1, 0, MonStateIndexName.IsKnockedOut), 1);
        // Floored at exactly -baseHp: fully dead, and still a value int32 can hold.
        assertEq(engine.getMonStateForBattle(battleKey, 1, 0, MonStateIndexName.Hp), -int32(uint32(mon.stats.hp)));
    }

    function test_editEffect() public {
        EditEffectAttack editEffectAttack = new EditEffectAttack();
        DummyStatus d = new DummyStatus();
        EffectAbility effectAbility = new EffectAbility(d);
        Mon memory mon = _createMon();
        mon.ability = uint160(address(effectAbility));
        mon.moves = new uint256[](1);
        mon.moves[0] = uint256(uint160(address(editEffectAttack)));
        Mon[] memory team = _team(mon);
        bytes32 battleKey = _start(team, team);

        // Alice and Bob send in their first mon
        _sendIn(battleKey);

        // Verify the dummy effect is applied to Alice's mon
        (EffectInstance[] memory effects, uint256[] memory indices) = engine.getEffects(battleKey, 1, 0);
        assertEq(effects.length, 1);

        // Alice uses the edit effect attack to change the extra data to 69 on Bob
        // Pack extraData: bits 0..1 = targetIndex (1), bits 2..15 = effectIndex
        uint16 editExtraData = uint16(uint256(1) | (uint256(indices[0]) << 2));
        _turn(battleKey, 0, NO_OP_MOVE_INDEX, editExtraData, 0);
        (effects,) = engine.getEffects(battleKey, 1, 0);
        assertEq(effects[0].data, bytes32(uint256(69)));
    }

    function test_effectDataCompactAndWideFallbackTransitions() public {
        WideDataEffect wideEffect = new WideDataEffect();
        // Exact representation boundary: max-1 is offset-tagged; max falls back to slot 1.
        uint256 compactMarkerMax = (uint256(1) << 78) - 1;
        bytes32 compactData = bytes32(compactMarkerMax - 1);
        bytes32 secondWideData = bytes32(compactMarkerMax);
        SetEffectDataAttack setCompact = new SetEffectDataAttack(compactData);
        SetEffectDataAttack setWide = new SetEffectDataAttack(secondWideData);

        Mon memory mon = _createMon();
        mon.ability = uint160(address(new EffectAbility(wideEffect)));
        mon.moves = new uint256[](2);
        mon.moves[0] = uint256(uint160(address(setCompact)));
        mon.moves[1] = uint256(uint160(address(setWide)));
        Mon[] memory team = _team(mon);
        bytes32 battleKey = _start(team, team);
        _sendIn(battleKey);
        (EffectInstance[] memory effects, uint256[] memory indices) = engine.getEffects(battleKey, 1, 0);
        assertEq(effects[0].data, wideEffect.INITIAL_DATA());
        (bool exists,, bytes32 targetedData) = engine.getEffectData(battleKey, 1, 0, address(wideEffect));
        assertTrue(exists);
        assertEq(targetedData, wideEffect.INITIAL_DATA());

        uint16 editExtraData = uint16(uint256(1) | (indices[0] << 2));
        _turn(battleKey, 0, NO_OP_MOVE_INDEX, editExtraData, 0);
        (effects,) = engine.getEffects(battleKey, 1, 0);
        assertEq(effects[0].data, compactData);
        (BattleConfigView memory battleView,) = engine.getBattle(battleKey);
        assertEq(battleView.p1Effects[0][0].data, compactData);

        _turn(battleKey, 1, NO_OP_MOVE_INDEX, editExtraData, 0);
        (effects,) = engine.getEffects(battleKey, 1, 0);
        assertEq(effects[0].data, secondWideData);
        (exists,, targetedData) = engine.getEffectData(battleKey, 1, 0, address(wideEffect));
        assertTrue(exists);
        assertEq(targetedData, secondWideData);
    }

    // Regression: a KO delivered by an effect's OnUpdateMonState -> dealDamage hook, fired off the
    // inline round-end stamina regen (INLINE_STAMINA_REGEN_RULESET is production's default path), must
    // still set playerSwitchForTurnFlag for the next turn. _handleMove / _handleEffects recompute the
    // flag via _checkForGameOverOrKO whenever koOccurredFlag is set; _inlineStaminaRegen must do the
    // same, because a regen tick's OnUpdateMonState listener can reach dealDamage. When the killing
    // tick is the round-end regen -- the last thing in the turn -- nothing downstream observes the KO,
    // so pre-fix the flag stayed at 2 and the engine wrongly ran the next turn as a normal two-sided turn.
    function test_inlineRegenKOSetsForcedSwitchFlag() public {
        // Bob's mon carries a KO-on-stamina-gain effect via its ability; the effect's OnUpdateMonState
        // hook deals lethal damage on any positive stamina gain -- a mon-agnostic stand-in for an
        // effect (e.g. a nightmare tick) that reaches dealDamage from a regen.
        StaminaGainKOEffect koOnStaminaGain = new StaminaGainKOEffect();
        IAbility koAbility = new EffectAbility(koOnStaminaGain);

        // Non-resting stamina burn: costs stamina (so a round-end regen has something to top up) but
        // deals no damage, so the killing blow is unambiguously the regen-triggered effect.
        IMoveSet staminaBurn = _hit(0, 2, 0);
        uint256[] memory burnMoves = _moves(staminaBurn);

        Mon memory aliceMon = _createMon();
        aliceMon.moves = burnMoves;
        aliceMon.stats.hp = 100;
        aliceMon.stats.speed = 2; // faster, so move order is deterministic

        Mon memory bobMon = _createMon();
        bobMon.moves = burnMoves;
        bobMon.ability = uint160(address(koAbility));
        bobMon.stats.hp = 100;
        bobMon.stats.speed = 1;

        Mon[] memory aliceTeam = _team(aliceMon);
        // Bob gets a second mon so the KO forces a switch rather than ending the game.
        Mon[] memory bobTeam = _team(bobMon, bobMon);

        defaultRegistry.setTeam(ALICE, aliceTeam);
        defaultRegistry.setTeam(BOB, bobTeam);

        bytes32 battleKey = _startBattle(
            engine,
            defaultOracle,
            defaultRegistry,
            matchmaker,
            new IEngineHook[](0),
            IRuleset(INLINE_STAMINA_REGEN_RULESET),
            address(commitManager)
        );

        // Both select mon 0; Bob's ability registers the KO-on-stamina-gain effect on switch-in.
        _sendIn(battleKey);

        // Alice rests; Bob burns stamina (does NOT rest, so its only regen is the round-end top-up --
        // the LAST inline-regen call in the turn). That regen fires the KO effect, the killing blow: a
        // KO that originates inside _inlineStaminaRegen with nothing running afterwards to notice it.
        _turn(battleKey, NO_OP_MOVE_INDEX, 0, 0, 0);

        assertEq(
            engine.getMonStateForBattle(battleKey, 1, 0, MonStateIndexName.IsKnockedOut),
            1,
            "Bob's active mon should be KOed by the regen-triggered effect"
        );

        // Bob's active mon just died inside _inlineStaminaRegen, so the next turn must be a one-sided
        // forced switch for Bob (playerSwitchForTurnFlag == 1). Pre-fix the flag was left at 2.
        (, BattleData memory state) = engine.getBattle(battleKey);
        assertEq(state.playerSwitchForTurnFlag, 1, "Bob should be forced to switch after the regen KO");
    }

    function test_maxBattleDuration() public {
        Mon memory mon = _createMon();
        mon.moves = new uint256[](0);
        Mon[] memory team = _team(mon);
        bytes32 battleKey = _start(team, team);
        bytes32 storageKey = engine.getStorageKey(battleKey);
        vm.warp(vm.getBlockTimestamp() + MAX_BATTLE_DURATION + 1);
        engine.end(battleKey);
        // The timed-out battle's config slot returns to the pool, so the next battle recycles it.
        bytes32 battleKey2 = _start();
        assertEq(engine.getStorageKey(battleKey2), storageKey, "expected recycled storage key");
    }
}
