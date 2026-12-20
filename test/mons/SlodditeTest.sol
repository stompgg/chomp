// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import "../../src/Constants.sol";
import "../../src/Enums.sol";
import "../../src/Structs.sol";

import {IEngine} from "../../src/IEngine.sol";
import {IRuleset} from "../../src/IRuleset.sol";
import {BlessedStatus} from "../../src/effects/status/BlessedStatus.sol";
import {BurnStatus} from "../../src/effects/status/BurnStatus.sol";
import {SleepStatus} from "../../src/effects/status/SleepStatus.sol";
import {ZapStatus} from "../../src/effects/status/ZapStatus.sol";
import {TargetLib} from "../../src/lib/TargetLib.sol";
import {IMoveSet} from "../../src/moves/IMoveSet.sol";
import {ITypeCalculator} from "../../src/types/ITypeCalculator.sol";

import {FrostbiteStatus} from "../../src/effects/status/FrostbiteStatus.sol";
import {GildedRecovery} from "../../src/mons/aurox/GildedRecovery.sol";
import {VolatilePunch} from "../../src/mons/aurox/VolatilePunch.sol";
import {BubbleBop} from "../../src/mons/ekineki/BubbleBop.sol";
import {HoneyBribe} from "../../src/mons/embursa/HoneyBribe.sol";
import {EternalGrudge} from "../../src/mons/ghouliath/EternalGrudge.sol";
import {InfernalFlame} from "../../src/mons/ghouliath/InfernalFlame.sol";
import {RiseFromTheGrave} from "../../src/mons/ghouliath/RiseFromTheGrave.sol";
import {ChosenOne} from "../../src/mons/glob/ChosenOne.sol";
import {HolyMolt} from "../../src/mons/glob/HolyMolt.sol";
import {RockPull} from "../../src/mons/gorillax/RockPull.sol";
import {ChainExpansion} from "../../src/mons/inutia/ChainExpansion.sol";
import {HitAndDip} from "../../src/mons/inutia/HitAndDip.sol";
import {Initialize} from "../../src/mons/inutia/Initialize.sol";
import {TripleThink} from "../../src/mons/malalien/TripleThink.sol";
import {Adaptor} from "../../src/mons/nirvamma/Adaptor.sol";
import {HardReset} from "../../src/mons/nirvamma/HardReset.sol";
import {BeyondThePale} from "../../src/mons/sloddite/BeyondThePale.sol";
import {CreepingVines} from "../../src/mons/sloddite/CreepingVines.sol";
import {FeedTheMachine} from "../../src/mons/sloddite/FeedTheMachine.sol";
import {SlodditeLib} from "../../src/mons/sloddite/SlodditeLib.sol";
import {ThornsAndShrapnel} from "../../src/mons/sloddite/ThornsAndShrapnel.sol";
import {UnceasingAura} from "../../src/mons/sloddite/UnceasingAura.sol";
import {Gachachacha} from "../../src/mons/sofabbi/Gachachacha.sol";
import {GuestFeature} from "../../src/mons/sofabbi/GuestFeature.sol";
import {RoundTrip} from "../../src/mons/volthare/RoundTrip.sol";
import {ContagiousSlumber} from "../../src/mons/xmon/ContagiousSlumber.sol";
import {VitalSiphon} from "../../src/mons/xmon/VitalSiphon.sol";

import {IMatchmaker} from "../../src/matchmaker/IMatchmaker.sol";
import {DoublesHelper} from "../abstract/DoublesHelper.sol";
import {defaultBattle, sideWord, targetBits} from "../abstract/SlotWire.sol";
import {RawDamageMove} from "../mocks/RawDamageMove.sol";

/// @dev Drains up to `amount` stamina from the targeted opposing mon.
contract StaminaDrainMove is IMoveSet {
    int32 immutable AMOUNT;

    constructor(int32 amount) {
        AMOUNT = amount;
    }

    function move(IEngine engine, bytes32 battleKey, uint256, uint256, uint256 tb, uint256 actives, uint16, uint256)
        external
    {
        uint256 slot = TargetLib.lowestSlot(tb);
        uint256 side = TargetLib.sideOf(slot);
        uint256 mon = TargetLib.activeAt(actives, slot);
        int32 cur = engine.getMonCurrentValue(battleKey, side, mon, MonStateIndexName.Stamina);
        int32 take = cur < AMOUNT ? cur : AMOUNT;
        if (take > 0) {
            engine.updateMonState(side, mon, MonStateIndexName.Stamina, -take);
        }
    }

    function priority(IEngine, bytes32, uint256) public pure returns (uint32) {
        return DEFAULT_PRIORITY;
    }

    function stamina(IEngine, bytes32, uint256, uint256) public pure returns (uint32) {
        return 0;
    }

    function moveType(IEngine, bytes32) public pure returns (Type) {
        return Type.Fire;
    }

    function moveClass(IEngine, bytes32) public pure returns (MoveClass) {
        return MoveClass.Other;
    }

    function getMeta(IEngine engine, bytes32 battleKey, uint256 p, uint256 m) external pure returns (MoveMeta memory) {
        return MoveMeta({
            moveType: moveType(engine, battleKey),
            moveClass: moveClass(engine, battleKey),
            priority: priority(engine, battleKey, p),
            stamina: stamina(engine, battleKey, p, m),
            basePower: 0
        });
    }
}

contract SlodditeTest is DoublesHelper {
    uint8 constant FEED = 0;
    uint8 constant THORNS = 1;
    uint8 constant PALE = 2;
    uint8 constant VINES = 3;
    uint8 constant HIT = 0; // foe lane 0: 100 raw damage
    uint8 constant DRAIN = 1; // foe lane 1: drains 4 stamina
    uint8 constant SLOW_HIT = 2; // foe lane 2: 30 raw damage
    uint104 constant S = 7;

    FeedTheMachine feed;
    ThornsAndShrapnel thorns;
    BeyondThePale pale;
    CreepingVines vines;
    UnceasingAura aura;
    // Off by default, so each move's exact damage and cost is tested without the aura's.
    bool withAura;
    RawDamageMove hit100;
    RawDamageMove hit30;
    StaminaDrainMove drain4;
    BlessedStatus blessed;
    ChosenOne chosenOne;
    Adaptor adaptor;
    RiseFromTheGrave rise;
    EternalGrudge grudge;
    BubbleBop bubbleBop;
    ZapStatus zap;

    function setUp() public {
        _setUpDoubles();
        feed = new FeedTheMachine();
        thorns = new ThornsAndShrapnel();
        pale = new BeyondThePale();
        vines = new CreepingVines(ITypeCalculator(address(typeCalc)));
        aura = new UnceasingAura();
        hit100 = new RawDamageMove(100);
        hit30 = new RawDamageMove(30);
        drain4 = new StaminaDrainMove(4);
        blessed = new BlessedStatus();
        chosenOne = new ChosenOne(blessed);
        adaptor = new Adaptor();
        rise = new RiseFromTheGrave();
        grudge = new EternalGrudge();
        bubbleBop = new BubbleBop(ITypeCalculator(address(typeCalc)));
        zap = new ZapStatus();
    }

    // ---- builders ----

    function _slod() internal view returns (Mon memory m) {
        uint256[] memory mv = new uint256[](4);
        mv[0] = uint256(uint160(address(feed)));
        mv[1] = uint256(uint160(address(thorns)));
        mv[2] = uint256(uint160(address(pale)));
        mv[3] = uint256(uint160(address(vines)));
        m = Mon({
            stats: MonStats({
                hp: 351,
                stamina: 5,
                speed: 155,
                attack: 120,
                defense: 175,
                specialAttack: 245,
                specialDefense: 175,
                type1: Type.Nature,
                type2: Type.Metal,
                critBonus: 0
            }),
            moves: mv,
            ability: withAura ? uint256(uint160(address(aura))) : 0
        });
    }

    function _plain(uint32 hp, uint32 speed, uint256 move0, uint256 ability) internal pure returns (Mon memory) {
        uint256[] memory mv = new uint256[](1);
        mv[0] = move0;
        return Mon({stats: _real(hp, speed), moves: mv, ability: ability});
    }

    function _food(uint256 move0, uint256 ability) internal pure returns (Mon memory) {
        return _plain(200, 10, move0, ability);
    }

    function _foe(uint32 hp, uint32 speed) internal view returns (Mon memory m) {
        uint256[] memory mv = new uint256[](3);
        mv[0] = uint256(uint160(address(hit100)));
        mv[1] = uint256(uint160(address(drain4)));
        mv[2] = uint256(uint160(address(hit30)));
        m = Mon({stats: _real(hp, speed), moves: mv, ability: 0});
    }

    function _real(uint32 hp, uint32 speed) internal pure returns (MonStats memory st) {
        st = _stats(hp, speed);
        st.attack = 100;
        st.defense = 175;
        st.specialDefense = 175;
    }

    function _a(address x) internal pure returns (uint256) {
        return uint256(uint160(x));
    }

    /// @dev Inline word: power, class, type, stamina, effect accuracy, effect.
    function _inline(uint256 power, MoveClass cls, Type t, uint256 cost, uint256 effAcc, address eff)
        internal
        pure
        returns (uint256)
    {
        return (power << 248) | (uint256(uint8(cls)) << 246) | (uint256(uint8(t)) << 240) | (cost << 236)
            | (effAcc << 228) | uint256(uint160(eff));
    }

    function _noFood() internal view returns (Mon memory) {
        return _food(_a(address(hit30)), 0);
    }

    function _singles(Mon[] memory a, Mon[] memory b, IRuleset ruleset) internal {
        _startWithMode(a, b, ruleset, BATTLE_MODE_SINGLES);
        engine.executeWithMoves(battleKey, SWITCH_MOVE_INDEX, S, 0, SWITCH_MOVE_INDEX, S, 0);
    }

    function _regen() internal pure returns (IRuleset) {
        return IRuleset(INLINE_STAMINA_REGEN_RULESET);
    }

    /// @dev Sloddite + 3 plain food mons vs one foe.
    function _basicSingles(uint32 foeHp, uint32 foeSpeed, IRuleset ruleset) internal {
        Mon[] memory a = new Mon[](4);
        a[0] = _slod();
        a[1] = _noFood();
        a[2] = _noFood();
        a[3] = _noFood();
        Mon[] memory b = new Mon[](1);
        b[0] = _foe(foeHp, foeSpeed);
        _singles(a, b, ruleset);
    }

    function _t(uint8 aMove, uint16 aExtra, uint8 bMove, uint16 bExtra) internal {
        engine.executeWithMoves(battleKey, aMove, S, aExtra, bMove, S + 1, bExtra);
    }

    function _stam(uint256 side, uint256 mon) internal view returns (int32) {
        return engine.getMonCurrentValue(battleKey, side, mon, MonStateIndexName.Stamina);
    }

    function _ko(uint256 side, uint256 mon) internal view returns (bool) {
        return (engine.getKOBitmap(battleKey, side) >> mon) & 1 != 0;
    }

    function _forcedSwitchAs(uint256 monIdx) internal {
        engine.executeWithSingleMove(battleKey, SWITCH_MOVE_INDEX, S, uint16(monIdx));
    }

    // =====================================================================
    // Unceasing Aura
    // =====================================================================

    /// @dev Foe is faster than Sloddite so its drain lands before Sloddite acts.
    function _restFrom(uint256 drainTurns) internal returns (int32 before_, int32 after_) {
        _basicSingles(5000, 200, _regen());
        for (uint256 i; i < drainTurns; ++i) {
            _t(FEED, 99, DRAIN, 0); // invalid feed: pays only its cost
        }
        before_ = _stam(0, 0);
        _t(NO_OP_MOVE_INDEX, 0, NO_OP_MOVE_INDEX, 0);
        after_ = _stam(0, 0);
    }

    function test_aura_restFromFullStaminaNetsZero() public {
        withAura = true;
        (int32 b, int32 a) = _restFrom(0);
        assertEq(b, 5);
        assertEq(a, 5, "full stamina rest: -1 then regen back to full");
    }

    function test_aura_restNetsPlusOneFromMiddlingStamina() public {
        withAura = true;
        _basicSingles(5000, 200, _regen());
        _t(FEED, 99, DRAIN, 0); // 5 -> drained to 1 -> feed cost -> 0 -> regen 1
        assertEq(_stam(0, 0), 1);
        // Foe rests too, so only Sloddite's own rest moves its stamina.
        _t(NO_OP_MOVE_INDEX, 0, NO_OP_MOVE_INDEX, 0);
        assertEq(_stam(0, 0), 2, "1 -> 2 (not 3)");
        _t(NO_OP_MOVE_INDEX, 0, NO_OP_MOVE_INDEX, 0);
        assertEq(_stam(0, 0), 3);
        _t(NO_OP_MOVE_INDEX, 0, NO_OP_MOVE_INDEX, 0);
        assertEq(_stam(0, 0), 4);
        _t(NO_OP_MOVE_INDEX, 0, NO_OP_MOVE_INDEX, 0);
        assertEq(_stam(0, 0), 5, "4 -> 5");
        _t(NO_OP_MOVE_INDEX, 0, NO_OP_MOVE_INDEX, 0);
        assertEq(_stam(0, 0), 5, "full stays full");
    }

    function test_aura_restFromZeroNetsPlusOneAndNeverGoesNegative() public {
        withAura = true;
        _basicSingles(5000, 200, _regen());
        _t(FEED, 99, DRAIN, 0);
        assertEq(_stam(0, 0), 1);
        // Foe drains Sloddite to 0 before Sloddite rests.
        _t(NO_OP_MOVE_INDEX, 0, DRAIN, 0);
        assertEq(_stam(0, 0), 1, "0 -> rest nets +1");
        assertGe(_stam(0, 0), 0);
    }

    function test_aura_hitsEveryTurnWhateverSlodditeDoes() public {
        withAura = true;
        _basicSingles(5000, 10, _regen());
        int32 last = _hp(1, 0);
        assertLt(last, 0, "the send-in turn counts");
        assertGt(last, -300, "damage is light");
        uint8[3] memory acts = [NO_OP_MOVE_INDEX, THORNS, NO_OP_MOVE_INDEX];
        for (uint256 i; i < acts.length; ++i) {
            _t(acts[i], 0, NO_OP_MOVE_INDEX, 0);
            assertLt(_hp(1, 0), last, "hit again");
            last = _hp(1, 0);
        }
    }

    /// @dev The loss cancels the turn's regen, so a move costs its full price.
    function test_aura_actingPaysFullPrice() public {
        withAura = true;
        _basicSingles(5000, 10, _regen());
        _t(THORNS, 0, NO_OP_MOVE_INDEX, 0);
        assertEq(_stam(0, 0), 3, "5 - 2 - 1 + 1");
    }

    function test_aura_onlyWhileActive() public {
        withAura = true;
        _basicSingles(5000, 10, _regen());
        _t(SWITCH_MOVE_INDEX, 1, NO_OP_MOVE_INDEX, 0);
        int32 hp = _hp(1, 0);
        int32 st = _stam(0, 0);
        _t(NO_OP_MOVE_INDEX, 0, NO_OP_MOVE_INDEX, 0);
        assertEq(_hp(1, 0), hp, "benched: no damage");
        assertEq(_stam(0, 0), st, "benched: no loss");
        _t(SWITCH_MOVE_INDEX, 0, NO_OP_MOVE_INDEX, 0);
        assertLt(_hp(1, 0), hp, "the turn it enters counts");
    }

    function test_aura_koedSlodditeDoesNothing() public {
        withAura = true;
        Mon[] memory a = new Mon[](2);
        a[0] = _slod();
        a[1] = _noFood();
        Mon[] memory b = new Mon[](1);
        b[0] = _plain(5000, 200, _a(address(new RawDamageMove(1000))), 0);
        _singles(a, b, _regen());
        int32 hp = _hp(1, 0);
        _t(NO_OP_MOVE_INDEX, 0, 0, 0);
        assertTrue(_ko(0, 0));
        assertEq(_hp(1, 0), hp, "no hit from a KO'd Sloddite");
    }

    function test_aura_canKoAtRoundEnd() public {
        withAura = true;
        Mon[] memory a = new Mon[](1);
        a[0] = _slod();
        Mon[] memory b = new Mon[](2);
        b[0] = _foe(45, 10);
        b[1] = _foe(5000, 10);
        _singles(a, b, _regen());
        assertFalse(_ko(1, 0), "survives the send-in hit");
        _t(NO_OP_MOVE_INDEX, 0, NO_OP_MOVE_INDEX, 0);
        assertTrue(_ko(1, 0), "worn down by the aura alone");
        int32 st = _stam(0, 0);
        _forcedSwitchAs(1);
        assertEq(_hp(1, 1), 0, "replacement turns run no effects");
        assertEq(_stam(0, 0), st);
    }

    function test_aura_doubles_hitsMirrorSlotThenFallsBackToLiveSlot() public {
        withAura = true;
        Mon[] memory a = new Mon[](2);
        a[0] = _slod();
        a[1] = _noFood();
        Mon[] memory b = new Mon[](3);
        b[0] = _plain(5000, 10, _a(address(hit30)), 0);
        b[1] = _plain(5000, 10, _a(address(hit30)), 0);
        b[2] = _plain(5000, 10, _a(address(hit30)), 0);
        _startDoubles(a, b, _regen());
        _turn0Leads();
        uint8 N = NO_OP_MOVE_INDEX;
        engine.executeWithSlotMoves(battleKey, _side(N, 0, N, 0), _side(N, 0, N, 0));
        assertLt(_hp(1, 0), 0, "slot directly across is hit");
        assertEq(_hp(1, 1), 0, "the other slot is untouched");
        assertEq(_stam(0, 0), 5, "full stamina rest nets zero");
    }

    function test_aura_doubles_fallbackWhenMirrorSlotDead() public {
        withAura = true;
        RawDamageMove killer = new RawDamageMove(100000);
        Mon[] memory a = new Mon[](2);
        a[0] = _slod();
        a[1] = _plain(1000, 200, _a(address(killer)), 0); // ally kills B0 first
        Mon[] memory b = new Mon[](2);
        b[0] = _plain(5000, 10, _a(address(hit30)), 0);
        b[1] = _plain(5000, 10, _a(address(hit30)), 0);
        _startDoubles(a, b, _regen());
        _turn0Leads();
        uint8 N = NO_OP_MOVE_INDEX;
        // Ally (slot 1, faster) kills B0; then Sloddite rests.
        engine.executeWithSlotMoves(battleKey, _side(N, 0, 0, targetBits(2)), _side(N, 0, N, 0));
        assertTrue(_ko(1, 0));

        assertLt(_hp(1, 1), 0, "mirror slot dead: the rest hit the other live slot");
    }

    // =====================================================================
    // Feed The Machine
    // =====================================================================

    function test_feed_koHealsAndRefills() public {
        _basicSingles(5000, 10, _regen());
        // Foe is slower: Sloddite takes a hit on turn 1 (feed invalid), then feeds on turn 2.
        _t(FEED, 99, HIT, 0);
        assertEq(_hp(0, 0), -100);
        _t(THORNS, 0, DRAIN, 0); // spend/drain stamina
        int32 st = _stam(0, 0);
        assertLt(st, 5);
        _t(FEED, 1, NO_OP_MOVE_INDEX, 0);
        assertTrue(_ko(0, 1), "food KO'd");
        assertEq(_hp(0, 0), 0, "Sloddite healed to full");
        assertEq(_stam(0, 0), 5, "stamina refilled to max");
        assertFalse(_ko(0, 0));
        (bool fed, uint256 m) = SlodditeLib.lastFed(IEngine(address(engine)), battleKey, 0);
        assertTrue(fed);
        assertEq(m, 1);
    }

    function test_feed_costsStaminaAndInvalidFeedOnlyPaysCost() public {
        _basicSingles(5000, 10, _regen());
        _t(FEED, 0, NO_OP_MOVE_INDEX, 0); // food = Sloddite itself
        assertFalse(_ko(0, 0));
        assertEq(_stam(0, 0), 5, "cost 1, regen +1");
        (bool fed,) = SlodditeLib.lastFed(IEngine(address(engine)), battleKey, 0);
        assertFalse(fed);
    }

    function test_feed_cannotBeUsedAtZeroStamina() public {
        _basicSingles(5000, 200, _regen());
        _t(FEED, 99, DRAIN, 0);
        assertEq(_stam(0, 0), 1);
        _t(FEED, 1, DRAIN, 0); // foe drains Sloddite to 0 first, then Feed is unaffordable
        assertFalse(_ko(0, 1), "feed fizzled");
        (bool fed,) = SlodditeLib.lastFed(IEngine(address(engine)), battleKey, 0);
        assertFalse(fed);
    }

    function test_feed_rejectsInvalidFood() public {
        Mon[] memory a = new Mon[](3);
        a[0] = _slod();
        a[1] = _noFood();
        a[2] = _noFood();
        Mon[] memory b = new Mon[](1);
        b[0] = _foe(5000, 10);
        _singles(a, b, _regen());
        // Self, out-of-team index, huge index.
        _t(FEED, 0, NO_OP_MOVE_INDEX, 0);
        _t(FEED, 3, NO_OP_MOVE_INDEX, 0);
        _t(FEED, 7, NO_OP_MOVE_INDEX, 0);
        _t(FEED, 4095, NO_OP_MOVE_INDEX, 0);
        assertFalse(_ko(0, 0));
        assertFalse(_ko(0, 1));
        assertFalse(_ko(0, 2));
        // Already-KO'd food gives nothing the second time.
        _t(FEED, 1, HIT, 0);
        assertTrue(_ko(0, 1));
        _t(THORNS, 0, HIT, 0); // take damage
        int32 hp = _hp(0, 0);
        assertLt(hp, 0);
        _t(FEED, 1, NO_OP_MOVE_INDEX, 0);
        assertEq(_hp(0, 0), hp, "KO'd food is invalid: no heal");
    }

    function test_feed_doesNotOverhealOrCleanse() public {
        // Foe burns Sloddite with an inline attack carrying a certain Burn.
        BurnStatus burn = new BurnStatus();
        Mon[] memory a = new Mon[](2);
        a[0] = _slod();
        a[1] = _noFood();
        Mon[] memory b = new Mon[](1);
        b[0] = _plain(5000, 10, _inline(20, MoveClass.Physical, Type.Fire, 0, 100, address(burn)), 0);
        _singles(a, b, _regen());
        _t(THORNS, 0, 0, 0);
        assertTrue(engine.getMonStatusClass(battleKey, 0, 0) != 0, "burned");
        _t(FEED, 1, NO_OP_MOVE_INDEX, 0);
        assertTrue(_ko(0, 1));
        assertTrue(engine.getMonStatusClass(battleKey, 0, 0) != 0, "status kept");
        assertLe(_hp(0, 0), 0, "never above max HP");
    }

    function test_feed_twice_updatesLastFedAndKeepsFlag() public {
        _basicSingles(5000, 10, _regen());
        _t(FEED, 1, NO_OP_MOVE_INDEX, 0);
        _t(FEED, 2, NO_OP_MOVE_INDEX, 0);
        assertTrue(_ko(0, 1));
        assertTrue(_ko(0, 2));
        (bool fed, uint256 m) = SlodditeLib.lastFed(IEngine(address(engine)), battleKey, 0);
        assertTrue(fed);
        assertEq(m, 2, "most recent food");
    }

    /// @dev Food that started Blessed (switched in once, then benched): Feed still KOs it.
    function _blessedFoodSetup(Mon memory foe) internal {
        Mon[] memory a = new Mon[](2);
        a[0] = _slod();
        a[1] = _food(_a(address(hit30)), _a(address(chosenOne)));
        Mon[] memory b = new Mon[](1);
        b[0] = foe;
        _singles(a, b, _regen());
        _t(SWITCH_MOVE_INDEX, 1, NO_OP_MOVE_INDEX, 0);
        _t(SWITCH_MOVE_INDEX, 0, NO_OP_MOVE_INDEX, 0);
        assertEq(engine.getMonStatusClass(battleKey, 0, 1), 6, "food is Blessed");
    }

    /// @dev Blessed absorbs the first hit and is spent; the retry lands.
    function test_feed_singles_blessedFoodAbsorbsFirstHitThenIsKOd() public {
        _blessedFoodSetup(_foe(5000, 10));
        _t(FEED, 1, NO_OP_MOVE_INDEX, 0);
        assertTrue(_ko(0, 1), "Blessed food is still KO'd");
        assertEq(engine.getMonStatusClass(battleKey, 0, 1), 0, "its Blessed was spent");
    }

    function test_feed_singles_slodditesOwnBlessedIsKept() public {
        _blessedFoodSetup(_plain(5000, 10, _inline(20, MoveClass.Physical, Type.Fire, 0, 100, address(blessed)), 0));
        _t(THORNS, 0, 0, 0);
        assertEq(engine.getMonStatusClass(battleKey, 0, 0), 6, "Sloddite is Blessed");
        _t(FEED, 1, NO_OP_MOVE_INDEX, 0);
        assertTrue(_ko(0, 1));
        assertEq(engine.getMonStatusClass(battleKey, 0, 0), 6, "kept");
    }

    function test_feed_kosFoodWithAdaptor() public {
        Mon[] memory a = new Mon[](2);
        a[0] = _slod();
        a[1] = _food(_a(address(hit30)), _a(address(adaptor)));
        Mon[] memory b = new Mon[](1);
        b[0] = _foe(5000, 10);
        _singles(a, b, _regen());
        _t(SWITCH_MOVE_INDEX, 1, NO_OP_MOVE_INDEX, 0);
        _t(SWITCH_MOVE_INDEX, 0, NO_OP_MOVE_INDEX, 0);
        _t(FEED, 1, NO_OP_MOVE_INDEX, 0);
        assertTrue(_ko(0, 1));
    }

    function test_feed_singles_riseFoodStillRevives() public {
        Mon[] memory a = new Mon[](2);
        a[0] = _slod();
        a[1] = _food(_a(address(hit30)), _a(address(rise)));
        Mon[] memory b = new Mon[](1);
        b[0] = _foe(5000, 10);
        _singles(a, b, _regen());
        _t(SWITCH_MOVE_INDEX, 1, NO_OP_MOVE_INDEX, 0);
        _t(SWITCH_MOVE_INDEX, 0, NO_OP_MOVE_INDEX, 0);
        _t(FEED, 1, NO_OP_MOVE_INDEX, 0);
        assertTrue(_ko(0, 1), "fed");
        for (uint256 i; i < 3; ++i) {
            _t(NO_OP_MOVE_INDEX, 0, NO_OP_MOVE_INDEX, 0);
        }
        assertFalse(_ko(0, 1), "revived");
        assertEq(_hp(0, 1), -199, "at 1 HP");
    }

    function test_feed_doubles_activeAllyIsInvalidBenchedIsValid() public {
        Mon[] memory a = new Mon[](3);
        a[0] = _slod();
        a[1] = _noFood();
        a[2] = _noFood();
        Mon[] memory b = new Mon[](2);
        b[0] = _plain(5000, 10, _a(address(hit30)), 0);
        b[1] = _plain(5000, 10, _a(address(hit30)), 0);
        _startDoubles(a, b, _regen());
        _turn0Leads();
        uint8 N = NO_OP_MOVE_INDEX;
        engine.executeWithSlotMoves(battleKey, _side(FEED, 1, N, 0), _side(N, 0, N, 0));
        assertFalse(_ko(0, 1), "active ally cannot be fed");
        engine.executeWithSlotMoves(battleKey, _side(FEED, 2, N, 0), _side(N, 0, N, 0));
        assertTrue(_ko(0, 2), "benched mon fed");
        assertFalse(_ko(0, 1));
        (bool fed, uint256 m) = SlodditeLib.lastFed(IEngine(address(engine)), battleKey, 0);
        assertTrue(fed);
        assertEq(m, 2);
    }

    /// @dev Doubles: mon 1 (with `ability`) leads in slot 1, is benched by a swap to mon 2, then fed.
    function _doublesFoodBenched(uint256 ability) internal {
        Mon[] memory a = new Mon[](3);
        a[0] = _slod();
        a[1] = _food(_a(address(hit30)), ability);
        a[2] = _noFood();
        Mon[] memory b = new Mon[](2);
        b[0] = _plain(5000, 10, _a(address(hit30)), 0);
        b[1] = _plain(5000, 10, _a(address(hit30)), 0);
        _startDoubles(a, b, _regen());
        _turn0Leads();
        uint8 N = NO_OP_MOVE_INDEX;
        engine.executeWithSlotMoves(battleKey, _side(N, 0, SWITCH_MOVE_INDEX, 2), _side(N, 0, N, 0));
    }

    function test_feed_doubles_blessedFoodAbsorbsFirstHitThenIsKOd() public {
        _doublesFoodBenched(_a(address(chosenOne)));
        assertEq(engine.getMonStatusClass(battleKey, 0, 1), 6, "benched food is Blessed");
        uint8 N = NO_OP_MOVE_INDEX;
        engine.executeWithSlotMoves(battleKey, _side(FEED, 1, N, 0), _side(N, 0, N, 0));
        assertTrue(_ko(0, 1), "Blessed food KO'd");
        assertEq(engine.getMonStatusClass(battleKey, 0, 1), 0, "Blessed was consumed by the first hit");
        assertEq(_hp(0, 0), 0);
    }

    function test_feed_doubles_riseFoodStillRevives() public {
        _doublesFoodBenched(_a(address(rise)));
        uint8 N = NO_OP_MOVE_INDEX;
        engine.executeWithSlotMoves(battleKey, _side(FEED, 1, N, 0), _side(N, 0, N, 0));
        assertTrue(_ko(0, 1), "fed");
        for (uint256 i; i < 3; ++i) {
            engine.executeWithSlotMoves(battleKey, _side(N, 0, N, 0), _side(N, 0, N, 0));
        }
        assertFalse(_ko(0, 1), "Rise From The Grave revived the fed mon");
        assertEq(_hp(0, 1), -199, "at 1 HP");
    }

    function test_feed_doubles_slodditesOwnBlessedIsKept() public {
        Mon[] memory a = new Mon[](3);
        a[0] = _slod();
        a[1] = _noFood();
        a[2] = _noFood();
        Mon[] memory b = new Mon[](2);
        b[0] = _plain(5000, 10, _inline(20, MoveClass.Physical, Type.Fire, 0, 100, address(blessed)), 0);
        b[1] = _plain(5000, 10, _a(address(hit30)), 0);
        _startDoubles(a, b, _regen());
        _turn0Leads();
        uint8 N = NO_OP_MOVE_INDEX;
        engine.executeWithSlotMoves(battleKey, _side(THORNS, 0, N, 0), _side(0, targetBits(0), N, 0));
        assertEq(engine.getMonStatusClass(battleKey, 0, 0), 6, "Sloddite is Blessed");
        engine.executeWithSlotMoves(battleKey, _side(FEED, 2, N, 0), _side(N, 0, N, 0));
        assertTrue(_ko(0, 2));
        assertEq(engine.getMonStatusClass(battleKey, 0, 0), 6, "kept");
    }

    /// @dev Multi: only the caster's own seat quarter is valid food.
    function test_feed_multi_onlyOwnSeatsMonsAreFood() public {
        address p0 = address(0x11);
        address p1 = address(0x12);
        address p2 = address(0x13);
        address p3 = address(0x14);
        address[4] memory seats = [p0, p1, p2, p3];
        for (uint256 i; i < 4; ++i) {
            _approveThisMatchmaker(seats[i]);
        }
        Mon[] memory t0 = new Mon[](4);
        t0[0] = _slod();
        t0[1] = _noFood();
        t0[2] = _noFood();
        t0[3] = _noFood();
        Mon[] memory t2 = new Mon[](4);
        for (uint256 i; i < 4; ++i) {
            t2[i] = _noFood();
        }
        Mon[] memory foes = new Mon[](4);
        for (uint256 i; i < 4; ++i) {
            foes[i] = _plain(5000, 10, _a(address(hit30)), 0);
        }
        registry.setTeam(p0, t0);
        registry.setTeam(p2, t2);
        registry.setTeam(p1, foes);
        registry.setTeam(p3, foes);
        Battle memory battle = defaultBattle(p0, p1, registry, address(this), IMatchmaker(address(this)));
        battle.p2 = p2;
        battle.p3 = p3;
        (battleKey,) = engine.computePartyKey(p0, p1, p2, p3);
        engine.startBattleWithMode(battle, BATTLE_MODE_MULTI);
        vm.warp(vm.getBlockTimestamp() + 1);
        engine.executeWithSlotMoves(
            battleKey,
            sideWord(SWITCH_MOVE_INDEX, 0, SWITCH_MOVE_INDEX, 4, S),
            sideWord(SWITCH_MOVE_INDEX, 0, SWITCH_MOVE_INDEX, 4, S)
        );
        uint8 N = NO_OP_MOVE_INDEX;
        engine.executeWithSlotMoves(battleKey, sideWord(FEED, 5, N, 0, S), sideWord(N, 0, N, 0, S));
        assertFalse(_ko(0, 5), "the other seat's mon is not food");
        engine.executeWithSlotMoves(battleKey, sideWord(FEED, 1, N, 0, S), sideWord(N, 0, N, 0, S));
        assertTrue(_ko(0, 1), "own seat's benched mon is food");
    }

    /// @dev Slot-0 moves that construct cheaply: copying never reverts, pays nothing, and the light hit lands.
    function _copySweep(uint256 word) internal {
        _paleSetup(word);
        _t(FEED, 1, NO_OP_MOVE_INDEX, 0);
        int32 stam = _stam(0, 0);
        _t(PALE, 0, NO_OP_MOVE_INDEX, 0);
        assertEq(_stam(0, 0), stam - 2 + 1, "only the move's own cost");
    }

    function test_beyondThePale_realSlot0Sweep() public {
        ITypeCalculator tc = ITypeCalculator(address(typeCalc));
        _copySweep(_a(address(new RockPull(tc))));
        _copySweep(_a(address(new Gachachacha(tc))));
        _copySweep(_a(address(new HoneyBribe())));
        _copySweep(_a(address(new TripleThink())));
        _copySweep(_a(address(new HardReset())));
        _copySweep(_a(address(new ContagiousSlumber(new SleepStatus()))));
        _copySweep(_a(address(new HolyMolt(blessed))));
        _copySweep(_a(address(new ChainExpansion(tc))));
        _copySweep(_a(address(new VolatilePunch(tc, new BurnStatus(), new FrostbiteStatus()))));
        _copySweep(_a(address(bubbleBop)));
        _copySweep(_inline(80, MoveClass.Physical, Type.Math, 2, 15, address(zap)));
    }

    /// @dev Loadouts can put any of a mon's moves in slot 0.
    function test_beyondThePale_realSecondMoveSweep() public {
        ITypeCalculator tc = ITypeCalculator(address(typeCalc));
        _copySweep(_a(address(new InfernalFlame(tc, new BurnStatus()))));
        _copySweep(_a(address(new Initialize())));
        _copySweep(_a(address(new GuestFeature(tc))));
        _copySweep(_a(address(new RoundTrip(tc))));
        _copySweep(_a(address(new GildedRecovery())));
        _paleSetup(_a(address(new VitalSiphon(tc))));
        _t(FEED, 1, NO_OP_MOVE_INDEX, 0);
        _t(PALE, 0, NO_OP_MOVE_INDEX, 0);
        assertLt(_hp(1, 0), 0);
    }

    /// @dev Teammate-picking moves have no teammate to pick when copied, so they pick Sloddite.
    function test_beyondThePale_copiedPivotKeepsSlodditeIn() public {
        ITypeCalculator tc = ITypeCalculator(address(typeCalc));
        _copiedPivot(address(new RoundTrip(tc)));
        _copiedPivot(address(new HitAndDip(tc)));
    }

    function _copiedPivot(address pivot) internal {
        Mon[] memory a = new Mon[](3);
        a[0] = _noFood();
        a[1] = _slod();
        a[2] = _food(_a(pivot), 0);
        Mon[] memory b = new Mon[](1);
        b[0] = _plain(50000, 10, _a(address(hit30)), 0);
        _startWithMode(a, b, _regen(), BATTLE_MODE_SINGLES);
        engine.executeWithMoves(battleKey, SWITCH_MOVE_INDEX, S, 1, SWITCH_MOVE_INDEX, S, 0);
        _t(FEED, 2, NO_OP_MOVE_INDEX, 0);
        assertTrue(_ko(0, 2));
        _t(PALE, 0, NO_OP_MOVE_INDEX, 0);
        assertEq(engine.getBattleContext(battleKey).p0ActiveMonIndex, 1, "Sloddite stays in");
        assertLt(_hp(1, 0), 0, "the copied hit landed");
    }

    // =====================================================================
    // Thorns and Shrapnel
    // =====================================================================

    function _foes(uint32 hp0, uint32 hp1, uint32 hp2) internal view returns (Mon[] memory b) {
        b = new Mon[](3);
        b[0] = _plain(hp0, 10, _a(address(hit30)), 0);
        b[1] = _plain(hp1, 10, _a(address(hit30)), 0);
        b[2] = _plain(hp2, 10, _a(address(hit30)), 0);
    }

    function _aliceTwo() internal view returns (Mon[] memory a) {
        a = new Mon[](3);
        a[0] = _slod();
        a[1] = _noFood();
        a[2] = _noFood();
    }

    function test_thorns_castDoesNoDamageAndCosts2() public {
        _basicSingles(5000, 10, _regen());
        _t(THORNS, 0, NO_OP_MOVE_INDEX, 0);
        assertEq(_hp(1, 0), 0);
        assertEq(_stam(0, 0), 4, "2 stamina, +1 regen");
    }

    function test_thorns_damagesSwitchInsOnceAndDoesNotStack() public {
        _singles(_aliceTwo(), _foes(1200, 1200, 1200), _regen());
        _t(THORNS, 0, NO_OP_MOVE_INDEX, 0);
        _t(THORNS, 0, NO_OP_MOVE_INDEX, 0); // recast does nothing
        (bool exists,, bytes32 mask) = engine.getEffectData(battleKey, 2, 2, address(thorns));
        assertTrue(exists);
        assertEq(uint256(mask), 1, "only side 0 owns it");
        _t(FEED, 99, SWITCH_MOVE_INDEX, 1);
        assertEq(_hp(1, 1), -100, "1200 / 12 once");
        _t(FEED, 99, SWITCH_MOVE_INDEX, 0);
        assertEq(_hp(1, 0), -100, "returning mon is hit once as well");
    }

    function test_thorns_upgradesLiveOnceFed() public {
        _singles(_aliceTwo(), _foes(1200, 1200, 1200), _regen());
        _t(THORNS, 0, NO_OP_MOVE_INDEX, 0);
        _t(FEED, 99, SWITCH_MOVE_INDEX, 1);
        assertEq(_hp(1, 1), -100, "1/12 before any feed");
        _t(FEED, 2, NO_OP_MOVE_INDEX, 0);
        _t(FEED, 99, SWITCH_MOVE_INDEX, 2);
        assertEq(_hp(1, 2), -200, "1/6 once fed, same hazard instance");
    }

    function test_thorns_bothSidesOwnTheirOwnHazard() public {
        Mon[] memory a = new Mon[](2);
        a[0] = _slod();
        a[1] = _plain(1200, 10, _a(address(hit30)), 0);
        Mon[] memory b = new Mon[](2);
        b[0] = _slod();
        b[0].stats.speed = 100;
        b[1] = _plain(1200, 10, _a(address(hit30)), 0);
        _singles(a, b, _regen());
        _t(THORNS, 0, THORNS, 0);
        (,, bytes32 mask) = engine.getEffectData(battleKey, 2, 2, address(thorns));
        assertEq(uint256(mask), 3, "both sides own one");
        _t(FEED, 99, SWITCH_MOVE_INDEX, 1);
        assertEq(_hp(1, 1), -100, "Bob's switch-in takes Alice's hazard");
        _t(SWITCH_MOVE_INDEX, 1, FEED, 99);
        assertEq(_hp(0, 1), -130, "Alice's switch-in takes Bob's hazard (100) plus Bob's mon-1 hit (30)");
    }

    function test_thorns_koOnEntryForcesSwitchAndReplacementIsHit() public {
        _singles(_aliceTwo(), _foes(60, 60, 600), _regen());
        _t(THORNS, 0, NO_OP_MOVE_INDEX, 0);
        _t(FEED, 1, NO_OP_MOVE_INDEX, 0); // hazard is now 1/6
        uint256 target;
        for (uint256 i; i < 12; ++i) {
            target = i % 2 == 0 ? 1 : 0;
            _t(FEED, 99, SWITCH_MOVE_INDEX, uint16(target));
            if (_ko(1, target)) {
                break;
            }
        }
        assertTrue(_ko(1, target), "the hazard KO'd the entrant");
        assertEq(engine.getBattleContext(battleKey).playerSwitchForTurnFlag, 1, "Bob must replace it");
        _forcedSwitchAs(2);
        assertEq(_hp(1, 2), -100, "the replacement takes 600 / 6");
    }

    // =====================================================================
    // Creeping Vines
    // =====================================================================

    function test_creepingVines_recoilIsAThirdOfMaxHp() public {
        _basicSingles(50000, 10, _regen());
        _t(VINES, 0, NO_OP_MOVE_INDEX, 0);
        assertEq(_hp(0, 0), -117);
        assertLt(_hp(1, 0), 0);
    }

    /// @dev Same battle and rng either way, so only the feed separates the two hits.
    function _vinesHit(uint256 foodIndex) internal returns (int32 damage) {
        Mon[] memory a = new Mon[](2);
        a[0] = _slod();
        a[1] = _noFood();
        Mon[] memory b = new Mon[](1);
        b[0] = _plain(50000, 10, _a(address(hit30)), 0);
        _singles(a, b, _regen());
        _t(FEED, uint16(foodIndex), NO_OP_MOVE_INDEX, 0);
        uint256 quoted = IMoveSet(address(vines)).getMeta(IEngine(address(engine)), battleKey, 0, 0).basePower;
        assertEq(quoted, foodIndex == 1 ? vines.FED_BASE_POWER() : vines.basePower(battleKey), "quote matches the cast");
        int32 hp = _hp(1, 0);
        _t(VINES, 0, NO_OP_MOVE_INDEX, 0);
        damage = hp - _hp(1, 0);
    }

    function test_creepingVines_hitsHarderOnceFed() public {
        int32 plain = _vinesHit(99); // invalid feed
        int32 fed = _vinesHit(1);
        assertApproxEqAbs(fed * 100, plain * int32(vines.FED_BASE_POWER()), 200, "power is the only difference");
        assertGt(fed, plain);
        assertEq(_hp(0, 0), -117, "recoil is unchanged");
    }

    function test_creepingVines_thirdUseKosSloddite() public {
        _basicSingles(50000, 10, _regen());
        _t(VINES, 0, NO_OP_MOVE_INDEX, 0);
        _t(VINES, 0, NO_OP_MOVE_INDEX, 0);
        assertFalse(_ko(0, 0));
        assertEq(_hp(0, 0), -234);
        _t(VINES, 0, NO_OP_MOVE_INDEX, 0);
        assertTrue(_ko(0, 0), "351 / 3 * 3 = 351");
    }

    function test_creepingVines_recoilOnKillingBlow() public {
        Mon[] memory a = new Mon[](2);
        a[0] = _slod();
        a[1] = _noFood();
        Mon[] memory b = new Mon[](2);
        b[0] = _plain(50, 10, _a(address(hit30)), 0);
        b[1] = _plain(5000, 10, _a(address(hit30)), 0);
        _singles(a, b, _regen());
        _t(VINES, 0, NO_OP_MOVE_INDEX, 0);
        assertTrue(_ko(1, 0));
        assertEq(_hp(0, 0), -117, "recoil still applies on a KO");
    }

    function test_creepingVines_recoilWhenBlessedAbsorbs() public {
        Mon[] memory a = new Mon[](1);
        a[0] = _slod();
        Mon[] memory b = new Mon[](1);
        b[0] = _plain(5000, 10, _a(address(hit30)), _a(address(chosenOne)));
        _singles(a, b, _regen());
        assertEq(engine.getMonStatusClass(battleKey, 1, 0), 6);
        _t(VINES, 0, NO_OP_MOVE_INDEX, 0);
        assertEq(_hp(1, 0), 0, "damage absorbed");
        assertEq(_hp(0, 0), -117, "recoil still paid");
    }

    // =====================================================================
    // Beyond The Pale
    // =====================================================================

    function _paleSetup(uint256 foodMove) internal {
        Mon[] memory a = new Mon[](2);
        a[0] = _slod();
        a[1] = _food(foodMove, 0);
        Mon[] memory b = new Mon[](2);
        b[0] = _plain(50000, 10, _a(address(hit30)), 0);
        b[1] = _plain(50000, 10, _a(address(hit30)), 0);
        _singles(a, b, _regen());
    }

    function test_beyondThePale_withoutFeedIsOnlyTheLightHit() public {
        _paleSetup(_a(address(bubbleBop)));
        _t(PALE, 0, NO_OP_MOVE_INDEX, 0);
        int32 light = _hp(1, 0);
        assertLt(light, 0);
        // A second Sloddite game with feeding to compare.
        _paleSetup(_a(address(bubbleBop)));
        _t(FEED, 1, NO_OP_MOVE_INDEX, 0);
        _t(PALE, 0, NO_OP_MOVE_INDEX, 0);
        assertLt(_hp(1, 0), light, "copy adds damage on top of the light hit");
    }

    function test_beyondThePale_copiesDeployedMoveWithoutItsCostAndKeepsLightHit() public {
        _paleSetup(_a(address(bubbleBop)));
        _t(FEED, 1, NO_OP_MOVE_INDEX, 0);
        assertEq(_stam(0, 0), 5);
        _t(PALE, 0, NO_OP_MOVE_INDEX, 0);
        assertEq(_stam(0, 0), 4, "paid Beyond The Pale's 2, not Bubble Bop's 3 (plus regen)");
        assertLt(_hp(1, 0), -50);
    }

    function test_beyondThePale_copiesInlineMoveIncludingEffect() public {
        uint256 word = _inline(90, MoveClass.Special, Type.Lightning, 2, 100, address(new BurnStatus()));
        _paleSetup(word);
        _t(FEED, 1, NO_OP_MOVE_INDEX, 0);
        _t(PALE, 0, NO_OP_MOVE_INDEX, 0);
        assertEq(engine.getMonStatusClass(battleKey, 1, 0), 1, "inline effect applied (Burn)");
        assertLt(_hp(1, 0), 0);
    }

    function test_beyondThePale_copyUsesSlodditesStats() public {
        // 90-power Special copy: Sloddite's SpA 245 drives it, not the food's.
        uint256 word = _inline(90, MoveClass.Special, Type.Lightning, 2, 0, address(0));
        _paleSetup(word);
        _t(PALE, 0, NO_OP_MOVE_INDEX, 0);
        int32 light = _hp(1, 0);
        _paleSetup(word);
        _t(FEED, 1, NO_OP_MOVE_INDEX, 0);
        _t(PALE, 0, NO_OP_MOVE_INDEX, 0);
        // Same stats, 90 vs 30 power: the total is about 4x the light hit alone.
        assertLt(int256(_hp(1, 0)) * 10, int256(light) * 35, "copy is ~3x the light hit");
    }

    function test_beyondThePale_selfKoCopySkipsLightHit() public {
        _paleSetup(_a(address(grudge)));
        _t(FEED, 1, NO_OP_MOVE_INDEX, 0);
        _t(PALE, 0, NO_OP_MOVE_INDEX, 0);
        assertTrue(_ko(0, 0), "Eternal Grudge KO'd Sloddite");
        assertEq(_hp(1, 0), 0, "no light hit");
        assertEq(engine.getMonStateForBattle(battleKey, 1, 0, MonStateIndexName.Attack), -50, "debuff landed");
    }

    function test_beyondThePale_copyThatKosTargetSkipsLightHit() public {
        uint256 word = _inline(255, MoveClass.Special, Type.Lightning, 2, 0, address(0));
        Mon[] memory a = new Mon[](2);
        a[0] = _slod();
        a[1] = _food(word, 0);
        Mon[] memory b = new Mon[](2);
        b[0] = _plain(100, 10, _a(address(hit30)), 0);
        b[1] = _plain(5000, 10, _a(address(hit30)), 0);
        _singles(a, b, _regen());
        _t(FEED, 1, NO_OP_MOVE_INDEX, 0);
        _t(PALE, 0, NO_OP_MOVE_INDEX, 0);
        assertTrue(_ko(1, 0));
        assertEq(_hp(1, 1), 0);
    }

    function test_beyondThePale_doesNotRecurseThroughItself() public {
        Mon[] memory a = new Mon[](2);
        a[0] = _slod();
        a[1] = _slod();
        a[1].moves[0] = _a(address(pale));
        Mon[] memory b = new Mon[](1);
        b[0] = _foe(50000, 10);
        _singles(a, b, _regen());
        _t(FEED, 1, NO_OP_MOVE_INDEX, 0);
        _t(PALE, 0, NO_OP_MOVE_INDEX, 0);
        assertLt(_hp(1, 0), 0, "only the light hit");
    }

    function test_beyondThePale_reportsZeroBasePower() public view {
        MoveMeta memory m = pale.getMeta(IEngine(address(engine)), battleKey, 0, 0);
        assertEq(m.basePower, 0);
        assertEq(uint256(m.moveType), uint256(Type.Cosmic));
        assertEq(uint256(m.moveClass), uint256(MoveClass.Special));
        assertEq(m.stamina, 2);
    }
}
