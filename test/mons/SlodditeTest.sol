// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import "../../src/Constants.sol";
import "../../src/Enums.sol";
import "../../src/Structs.sol";

import {IEngine} from "../../src/IEngine.sol";
import {IRuleset} from "../../src/IRuleset.sol";
import {BlessedStatus} from "../../src/effects/status/BlessedStatus.sol";
import {ZapStatus} from "../../src/effects/status/ZapStatus.sol";
import {TargetLib} from "../../src/lib/TargetLib.sol";
import {IMatchmaker} from "../../src/matchmaker/IMatchmaker.sol";
import {EternalGrudge} from "../../src/mons/ghouliath/EternalGrudge.sol";
import {ChosenOne} from "../../src/mons/glob/ChosenOne.sol";
import {BeyondThePale} from "../../src/mons/sloddite/BeyondThePale.sol";
import {CreepingVines} from "../../src/mons/sloddite/CreepingVines.sol";
import {FeedTheMachine} from "../../src/mons/sloddite/FeedTheMachine.sol";
import {ImpendingDoom} from "../../src/mons/sloddite/ImpendingDoom.sol";
import {SlodditeLib} from "../../src/mons/sloddite/SlodditeLib.sol";
import {ThornsAndShrapnel} from "../../src/mons/sloddite/ThornsAndShrapnel.sol";
import {UnceasingAura} from "../../src/mons/sloddite/UnceasingAura.sol";
import {RoundTrip} from "../../src/mons/volthare/RoundTrip.sol";
import {ITypeCalculator} from "../../src/types/ITypeCalculator.sol";

import {DoublesHelper} from "../abstract/DoublesHelper.sol";
import {defaultBattle, playSlotTurn, playTurn, targetBits} from "../abstract/SlotWire.sol";
import {MockMove} from "../mocks/MockMove.sol";
import {RawDamageMove} from "../mocks/RawDamageMove.sol";

/// @dev Takes all of the target's stamina.
contract DrainMove is MockMove(Type.Fire, MoveClass.Other, 0, DEFAULT_PRIORITY) {
    function move(IEngine engine, bytes32 key, uint256, uint256, uint256 bits, uint256 actives, uint16, uint256)
        external
    {
        uint256 slot = TargetLib.lowestSlot(bits);
        (uint256 side, uint256 mon) = (TargetLib.sideOf(slot), TargetLib.activeAt(actives, slot));
        int32 left = engine.getMonCurrentValue(key, side, mon, MonStateIndexName.Stamina);
        engine.updateMonState(side, mon, MonStateIndexName.Stamina, -left);
    }
}

/// @dev Sloddite has 300 HP and the mates 1200; special stats are 100, so a hit deals about its power.
contract SlodditeTest is DoublesHelper {
    uint8 constant FEED = 0;
    uint8 constant THORNS = 1;
    uint8 constant PALE = 2;
    uint8 constant VINES = 3;
    uint8 constant HIT = 0; // a mate's first lane: 100 raw damage
    uint8 constant DRAIN = 1;
    uint8 constant REST = NO_OP_MOVE_INDEX;
    uint8 constant SWAP = SWITCH_MOVE_INDEX;
    uint16 constant NOBODY = 99; // feeding an empty lane only pays the cost
    uint104 constant SALT = 7;

    FeedTheMachine feed;
    ThornsAndShrapnel thorns;
    BeyondThePale pale;
    CreepingVines vines;
    UnceasingAura aura;
    ChosenOne chosenOne;
    RawDamageMove hit;
    DrainMove drain;

    function setUp() public {
        _setUpDoubles();
        feed = new FeedTheMachine();
        thorns = new ThornsAndShrapnel();
        pale = new BeyondThePale();
        vines = new CreepingVines(ITypeCalculator(address(typeCalc)));
        aura = new UnceasingAura();
        chosenOne = new ChosenOne(new BlessedStatus());
        hit = new RawDamageMove(100);
        drain = new DrainMove();
    }

    function _word(address a) internal pure returns (uint256) {
        return uint256(uint160(a));
    }

    function _with(uint32 hp, uint32 speed, uint256[] memory moves) internal pure returns (Mon memory m) {
        m = _mon(_stats(hp, speed), moves, 0);
        (m.stats.attack, m.stats.defense, m.stats.specialAttack, m.stats.specialDefense) = (100, 100, 100, 100);
        m.stats.type1 = Type.Lightning; // neutral to the whole kit
    }

    /// @dev No ability, so a move's damage and cost can be read alone; the aura tests add it.
    function _slod() internal view returns (Mon memory) {
        uint256[] memory moves = new uint256[](4);
        (moves[FEED], moves[THORNS]) = (_word(address(feed)), _word(address(thorns)));
        (moves[PALE], moves[VINES]) = (_word(address(pale)), _word(address(vines)));
        Mon memory m = _with(300, 100, moves);
        m.stats.attack = 200; // the kit is Special
        return m;
    }

    function _mate(uint256 move0) internal view returns (Mon memory) {
        uint256[] memory moves = new uint256[](2);
        (moves[HIT], moves[DRAIN]) = (move0, _word(address(drain)));
        return _with(1200, 200, moves);
    }

    /// @dev Sloddite and two mates, the first with `move0` in its first lane.
    function _team(uint256 move0) internal view returns (Mon[] memory t) {
        t = new Mon[](3);
        (t[0], t[1], t[2]) = (_slod(), _mate(move0), _mates()[0]);
    }

    function _mates() internal view returns (Mon[] memory t) {
        t = new Mon[](3);
        (t[0], t[1], t[2]) = (_mate(_word(address(hit))), _mate(_word(address(hit))), _mate(_word(address(hit))));
    }

    function _start(Mon[] memory a, Mon[] memory b) internal {
        _startWithMode(a, b, IRuleset(INLINE_STAMINA_REGEN_RULESET), BATTLE_MODE_SINGLES);
        _turn(SWAP, 0, SWAP, 0);
    }

    function _startDoublesRegen(Mon[] memory a, Mon[] memory b) internal {
        _startDoubles(a, b, IRuleset(INLINE_STAMINA_REGEN_RULESET));
        _turn0Leads();
    }

    function _turn(uint8 aMove, uint16 aExtra, uint8 bMove, uint16 bExtra) internal {
        playTurn(engine, battleKey, aMove, SALT, aExtra, bMove, SALT + 1, bExtra);
    }

    function _staminaLeft() internal view returns (int32) {
        return engine.getMonCurrentValue(battleKey, 0, 0, MonStateIndexName.Stamina);
    }

    function _ko(uint256 side, uint256 mon) internal view returns (bool) {
        return (engine.getKOBitmap(battleKey, side) >> mon) & 1 != 0;
    }

    function _assertLastFed(bool wantFed, uint256 wantMon) internal view {
        (bool fed, uint256 mon) = SlodditeLib.lastFed(IEngine(address(engine)), battleKey, 0);
        assertEq(fed, wantFed, "fed");
        assertEq(mon, wantMon, "last fed mon");
    }

    // ---- Unceasing Aura ----

    function test_auraTakesStaminaEveryTurnButNeverBelowZero() public {
        Mon[] memory a = _team(0);
        a[0].ability = _word(address(aura));
        _start(a, _mates());
        _turn(THORNS, 0, REST, 0);
        assertEq(_staminaLeft(), 3, "5 - 2, and the loss cancels the regen");
        _turn(REST, 0, REST, 0);
        assertEq(_staminaLeft(), 4, "resting still gains 1");
        _turn(REST, 0, DRAIN, 0);
        assertEq(_staminaLeft(), 1);
        _turn(FEED, NOBODY, REST, 0);
        assertEq(_staminaLeft(), 1, "nothing to take at 0, then regen");
    }

    function test_auraHitsEveryTurnWhileActive() public {
        Mon[] memory a = _team(0);
        a[0].ability = _word(address(aura));
        _start(a, _mates());
        int32 sendIn = _hp(1, 0);
        assertLt(sendIn, 0, "the turn it enters counts");
        _turn(THORNS, 0, REST, 0);
        int32 acted = _hp(1, 0);
        assertLt(acted, sendIn);
        _turn(SWAP, 1, REST, 0);
        _turn(REST, 0, REST, 0);
        assertEq(_hp(1, 0), acted, "nothing from the bench");
        _turn(SWAP, 0, REST, 0);
        _turn(REST, 0, REST, 0);
        int32 once = _hp(1, 0);
        _turn(REST, 0, REST, 0);
        assertApproxEqAbs(once - _hp(1, 0), 20, 12, "one hit a turn after returning");
    }

    function test_auraInDoublesHitsBothOpposingSlots() public {
        Mon[] memory a = _team(_word(address(new RawDamageMove(5000))));
        a[0].ability = _word(address(aura));
        _startDoublesRegen(a, _mates());
        assertLt(_hp(1, 0), 0);
        assertLt(_hp(1, 1), 0);
        assertEq(_hp(1, 2), 0, "the bench is safe");
        assertEq(_hp(0, 1), 0, "so is its ally");
        int32 before = _hp(1, 1);
        playSlotTurn(engine, battleKey, _side(REST, 0, HIT, targetBits(B0)), _side(REST, 0, REST, 0));
        assertTrue(_ko(1, 0));
        assertLt(_hp(1, 1), before, "still hit beside a KO'd ally");
    }

    // ---- Impending Doom (in the Thorns lane) ----

    uint8 constant DOOM = THORNS;

    function _doomTeam() internal returns (Mon[] memory t) {
        t = _team(_word(address(hit)));
        t[0].moves[DOOM] = _word(address(new ImpendingDoom()));
        t[0].stats.stamina = 20;
    }

    /// @dev Turns from the cast (included) until the target falls.
    function _turnsToDoom() internal returns (uint256 turns) {
        _turn(DOOM, 0, REST, 0);
        for (turns = 1; !_ko(1, 0) && turns < 10; ++turns) {
            _turn(REST, 0, REST, 0);
        }
    }

    function test_doomLandsSoonerOnceFed() public {
        _start(_doomTeam(), _mates());
        assertEq(_turnsToDoom(), 5);
        _start(_doomTeam(), _mates());
        _turn(FEED, 1, REST, 0);
        assertEq(_turnsToDoom(), 3);
    }

    function test_doomFollowsABenchedAndBlessedTarget() public {
        Mon[] memory foes = _mates();
        foes[0].ability = _word(address(chosenOne));
        _start(_doomTeam(), foes);
        _turn(DOOM, 0, REST, 0);
        _turn(REST, 0, SWAP, 1);
        for (uint256 i; i < 3; ++i) {
            _turn(REST, 0, REST, 0);
        }
        assertTrue(_ko(1, 0));
        assertFalse(_ko(1, 1));
    }

    function test_doomWorksOncePerGame() public {
        _start(_doomTeam(), _mates());
        _turnsToDoom();
        _turn(REST, 0, SWAP, 1);
        _turn(DOOM, 0, REST, 0);
        for (uint256 i; i < 6; ++i) {
            _turn(REST, 0, REST, 0);
        }
        assertFalse(_ko(1, 1));
    }

    // ---- Feed The Machine ----

    function test_feedEatsABenchedMateAndRestoresSloddite() public {
        _start(_team(0), _mates());
        _turn(THORNS, 0, HIT, 0);
        _turn(REST, 0, DRAIN, 0);
        assertEq(_hp(0, 0), -100);
        assertEq(_staminaLeft(), 2);
        _turn(FEED, 1, REST, 0);
        assertTrue(_ko(0, 1));
        assertEq(_hp(0, 0), 0);
        assertEq(_staminaLeft(), 5);
        _assertLastFed(true, 1);
        _turn(FEED, 2, REST, 0);
        _assertLastFed(true, 2);
    }

    function test_feedActsBeforeAFasterAttack() public {
        _start(_team(_word(address(hit))), _mates());
        _turn(REST, 0, HIT, 0);
        _turn(REST, 0, HIT, 0);
        _turn(FEED, 1, HIT, 0); // would be the KO
        assertTrue(_ko(0, 1));
        assertFalse(_ko(0, 0));
        assertEq(engine.getMonStateForBattle(battleKey, 0, 0, MonStateIndexName.Hp), -100, "healed, then hit");
    }

    function test_feedIgnoresInvalidFood() public {
        _start(_team(0), _mates());
        uint16[3] memory invalid = [0, 3, 4095]; // itself, past the team, past the roster
        for (uint256 i; i < invalid.length; ++i) {
            _turn(FEED, invalid[i], REST, 0);
        }
        assertEq(engine.getKOBitmap(battleKey, 0), 0);
        _assertLastFed(false, 0);
        _turn(FEED, 1, REST, 0);
        _turn(FEED, 1, HIT, 0);
        assertEq(_hp(0, 0), -100, "a KO'd mate can't be eaten again");
    }

    function test_feedEatsThroughBlessed() public {
        Mon[] memory a = _team(0);
        a[1].ability = _word(address(chosenOne));
        _start(a, _mates());
        _turn(SWAP, 1, REST, 0);
        _turn(SWAP, 0, REST, 0);
        _turn(FEED, 1, REST, 0);
        assertTrue(_ko(0, 1));
    }

    function test_feedInDoublesCannotEatTheActiveAlly() public {
        _startDoublesRegen(_team(0), _mates());
        playSlotTurn(engine, battleKey, _side(FEED, 1, REST, 0), _side(REST, 0, REST, 0));
        assertFalse(_ko(0, 1));
        playSlotTurn(engine, battleKey, _side(FEED, 2, REST, 0), _side(REST, 0, REST, 0));
        assertTrue(_ko(0, 2));
    }

    /// @dev Multi seats both partners at four mons each: ALICE's are roster 0-3 and her partner's 4-7.
    function test_feedInMultiOnlyEatsItsOwnPlayersMates() public {
        Mon[] memory team = new Mon[](4);
        (team[0], team[1], team[2], team[3]) = (_slod(), _mates()[0], _mates()[0], _mates()[0]);
        address[4] memory seats = [ALICE, BOB, address(0x3), address(0x4)];
        for (uint256 i; i < 4; ++i) {
            registry.setTeam(seats[i], team);
            _approveThisMatchmaker(seats[i]);
        }
        Battle memory battle = defaultBattle(ALICE, BOB, registry, address(this), IMatchmaker(address(this)));
        (battle.p2, battle.p3) = (seats[2], seats[3]);
        (battleKey,) = engine.computePartyKey(ALICE, BOB, battle.p2, battle.p3);
        engine.startBattleWithMode(battle, BATTLE_MODE_MULTI);
        uint256 sendIn = _side(SWAP, 0, SWAP, 4);
        playSlotTurn(engine, battleKey, sendIn, sendIn);

        playSlotTurn(engine, battleKey, _side(FEED, 5, FEED, 1), _side(REST, 0, REST, 0));
        assertEq(engine.getKOBitmap(battleKey, 0), 0, "not the partner's mates");
        playSlotTurn(engine, battleKey, _side(FEED, 1, FEED, 5), _side(REST, 0, REST, 0));
        assertEq(engine.getKOBitmap(battleKey, 0), (1 << 1) | (1 << 5), "each player's own");
    }

    // ---- Thorns And Shrapnel ----

    function test_thornsHitEntrantsHarderOnceFedAndDoNotStack() public {
        _start(_team(0), _mates());
        _turn(THORNS, 0, REST, 0);
        _turn(THORNS, 0, REST, 0);
        _turn(REST, 0, SWAP, 1);
        assertEq(_hp(1, 1), -100, "1200 / 12");
        _turn(FEED, 1, REST, 0);
        _turn(REST, 0, SWAP, 2);
        assertEq(_hp(1, 2), -200, "1200 / 6");
    }

    function test_thornsAndFeedingCountPerSide() public {
        _start(_team(_word(address(hit))), _team(_word(address(hit))));
        _turn(THORNS, 0, REST, 0);
        _turn(SWAP, 1, REST, 0);
        assertEq(_hp(0, 1), 0, "its own side is safe");
        _turn(SWAP, 0, THORNS, 0);
        _turn(FEED, 2, REST, 0);
        _turn(SWAP, 1, SWAP, 1);
        assertEq(_hp(0, 1), -100, "Bob never fed");
        assertEq(_hp(1, 1), -200, "Alice did");
    }

    // ---- Creeping Vines ----

    function _vinesDamage(uint16 food) internal returns (int32) {
        _start(_team(0), _mates());
        _turn(FEED, food, REST, 0);
        _turn(VINES, 0, REST, 0);
        return -_hp(1, 0);
    }

    function test_vinesHitHarderOnceFed() public {
        int32 plain = _vinesDamage(NOBODY);
        assertEq(vines.getMeta(engine, battleKey, 0, 0).basePower, 100);
        int32 fed = _vinesDamage(1);
        assertEq(vines.getMeta(engine, battleKey, 0, 0).basePower, 125);
        assertApproxEqAbs(fed * 100, plain * 125, 100);
    }

    function test_vinesRecoilIsAThirdOfTheHpItTakes() public {
        Mon[] memory b = _mates();
        b[1].stats.hp = 30;
        _start(_team(0), b);
        _turn(VINES, 0, REST, 0);
        int32 recoil = _hp(0, 0);
        assertEq(recoil, _hp(1, 0) / 3);
        _turn(REST, 0, SWAP, 1);
        _turn(VINES, 0, REST, 0);
        assertTrue(_ko(1, 1));
        assertEq(_hp(0, 0), recoil - 10, "overkill costs nothing");
    }

    function test_vinesHaveNoRecoilWhenBlessedAbsorbsTheHit() public {
        Mon[] memory b = _mates();
        b[0].ability = _word(address(chosenOne));
        _start(_team(0), b);
        _turn(VINES, 0, REST, 0);
        assertEq(_hp(1, 0), 0);
        assertEq(_hp(0, 0), 0);
    }

    // ---- Beyond The Pale ----

    /// @dev Same turns and salts whatever is fed, so only the copied move changes the total.
    function _paleDamage(uint256 move0, uint16 food) internal returns (int32) {
        _start(_team(move0), _mates());
        _turn(FEED, food, REST, 0);
        _turn(PALE, 0, REST, 0);
        return -_hp(1, 0);
    }

    function test_paleAddsTheFedMatesFirstMove() public {
        uint256 move0 = _word(address(hit));
        int32 alone = _paleDamage(move0, NOBODY);
        assertGt(alone, 0);
        assertEq(_paleDamage(move0, 1), alone + 100);
        assertEq(pale.getMeta(engine, battleKey, 0, 0).basePower, 0, "the CPU must simulate it");
    }

    function test_paleCopiesInlineMovesWithTheirEffect() public {
        uint256 zap90 = (90 << 248) | (uint256(MoveClass.Special) << 246) | (uint256(Type.Earth) << 240) | (2 << 236)
            | (100 << 228) | _word(address(new ZapStatus()));
        int32 alone = _paleDamage(zap90, NOBODY);
        assertApproxEqAbs(_paleDamage(zap90, 1), alone * 23 / 5, 7, "50 power, then 90 doubled by type");
        assertEq(engine.getMonStatusClass(battleKey, 1, 0), 5, "Zapped");
    }

    function test_paleStopsWhenTheCopyKOsSloddite() public {
        assertEq(_paleDamage(_word(address(new EternalGrudge())), 1), 0, "no hit of its own");
        assertTrue(_ko(0, 0));
    }

    function test_paleDoesNotCopyItself() public {
        uint256 itself = _word(address(pale));
        assertEq(_paleDamage(itself, 1), _paleDamage(itself, NOBODY));
    }

    /// @dev Sloddite is at index 1: a copied pivot picks Sloddite itself, not the mon at index 0.
    function test_paleCopiedPivotKeepsSlodditeIn() public {
        Mon[] memory a = _mates();
        a[1] = _slod();
        a[2].moves[0] = _word(address(new RoundTrip(ITypeCalculator(address(typeCalc)))));
        _start(a, _mates());
        _turn(SWAP, 1, REST, 0);
        _turn(FEED, 2, REST, 0);
        _turn(PALE, 0, REST, 0);
        assertLt(_hp(1, 0), 0);
        assertEq(engine.getBattleContext(battleKey).p0ActiveMonIndex, 1);
    }
}
