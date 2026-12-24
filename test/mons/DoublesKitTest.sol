// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import "forge-std/Test.sol";

import "../../src/Constants.sol";
import "../../src/Enums.sol";
import "../../src/Structs.sol";

import {IMoveSet} from "../../src/moves/IMoveSet.sol";

import {Q5} from "../../src/mons/embursa/Q5.sol";
import {Angery} from "../../src/mons/gorillax/Angery.sol";
import {RockPull} from "../../src/mons/gorillax/RockPull.sol";
import {HitAndDip} from "../../src/mons/inutia/HitAndDip.sol";
import {Initialize} from "../../src/mons/inutia/Initialize.sol";
import {Interweaving} from "../../src/mons/inutia/Interweaving.sol";
import {CarrotHarvest} from "../../src/mons/sofabbi/CarrotHarvest.sol";
import {Somniphobia} from "../../src/mons/xmon/Somniphobia.sol";

import {DoublesHelper} from "../abstract/DoublesHelper.sol";
import {playSlotTurn, sideWord, targetBits} from "../abstract/SlotWire.sol";
import {CustomAttack} from "../mocks/CustomAttack.sol";

/// @notice Doubles rulings on real kits (see docs/DOUBLES_KIT_RULINGS.md): Q5's slot-bound
///         detonation, pivot moves vacating the caster's slot, and mirror-slot ability debuffs.
contract DoublesKitTest is DoublesHelper {
    uint8 constant REST = NO_OP_MOVE_INDEX;

    function setUp() public {
        _setUpDoubles();
    }

    function _sideSalt() internal pure override returns (uint104) {
        return uint104(0xC0FFEE);
    }

    /// @dev Three copies of a 1000 HP mon with `move0`.
    function _three(IMoveSet move0) internal pure returns (Mon[] memory team) {
        team = new Mon[](3);
        for (uint256 i; i < 3; ++i) {
            team[i] = _mon(_stats(1000, 10), _moves(move0), 0);
        }
    }

    function _begin(Mon[] memory a, Mon[] memory b) internal {
        _startDoubles(a, b);
        _turn0Leads();
    }

    function _turn(uint256 a, uint256 b) internal {
        playSlotTurn(engine, battleKey, a, b);
    }

    function _rest() internal pure returns (uint256) {
        return _side(REST, 0, REST, 0);
    }

    function _atk(uint256 side, uint256 mon) internal view returns (int32) {
        return engine.getMonStateForBattle(battleKey, side, mon, MonStateIndexName.Attack);
    }

    /// @dev The marked slot's occupant takes the blast, at the caster's SpAtk, after both have switched.
    function test_q5_isBoundToTheSlotAndItsCastersStats() public {
        Q5 q5 = new Q5(typeCalc);
        Mon[] memory a = _three(q5);
        a[1].stats.specialAttack = 50;
        _begin(a, _three(q5));
        _turn(_side(REST, 0, 0, targetBits(B1)), _rest());
        _turn(_side(REST, 0, SWITCH_MOVE_INDEX, 2), _side(REST, 0, SWITCH_MOVE_INDEX, 2));
        for (uint256 i; i < 4; ++i) {
            _turn(_rest(), _rest());
        }
        assertApproxEqAbs(_hp(1, 2), -750, 75, "150 power at 50 SpAtk into 10 SpDef");
        assertEq(_hp(1, 1), 0, "left in time");
        assertEq(_hp(1, 0), 0, "not targeted");
    }

    function test_hitAndDip_pivotsTheCastersSlot() public {
        HitAndDip hitAndDip = new HitAndDip(typeCalc);
        Mon[] memory a = _three(hitAndDip);
        a[1].moves[0] |= MOVE_META_TAG | MOVE_RESOLVER_TAG | (uint256(2) << 236) | (DEFAULT_PRIORITY << 244);
        _begin(a, _three(hitAndDip));
        _turn(_side(REST, 0, 0, targetBits(B0) | 2), _rest());
        uint256[4] memory slots = engine.getActiveSlots(battleKey);
        assertEq(slots[0], 0);
        assertEq(slots[1], 2);
        assertLt(_hp(1, 0), 0);
    }

    function test_rockPull_selfHitUsesTheCastersStats() public {
        RockPull rockPull = new RockPull(typeCalc);
        Mon[] memory a = _three(rockPull);
        a[1].stats.attack = 120;
        _begin(a, _three(rockPull));
        _turn(_side(REST, 0, 0, targetBits(B0)), _rest());
        assertLe(_hp(0, 1), -300, "the slot-0 ally's 10 Atk would deal about 30");
        assertEq(_hp(0, 0), 0);
        assertEq(_hp(1, 0), 0, "it didn't switch");
    }

    function test_somniphobia_tagsBothOpponentsWhateverItsTarget() public {
        Somniphobia somni = new Somniphobia();
        _begin(_three(somni), _three(somni));
        _turn(_side(0, targetBits(B0), REST, 0), _rest());
        (bool target,,) = engine.getEffectData(battleKey, 1, 0, address(somni));
        (bool other,,) = engine.getEffectData(battleKey, 1, 1, address(somni));
        (bool ally,,) = engine.getEffectData(battleKey, 0, 1, address(somni));
        assertTrue(target && other);
        assertFalse(ally);
    }

    /// @dev Four hits in two rounds jump past Angery's three-charge trigger, which must still fire.
    function test_angery_healsWhenHitsOvershootItsTrigger() public {
        CustomAttack atk100 = new CustomAttack(
            typeCalc,
            CustomAttack.Args({
                TYPE: Type.Fire, BASE_POWER: 100, ACCURACY: 100, STAMINA_COST: 2, PRIORITY: DEFAULT_PRIORITY
            })
        );
        Mon[] memory a = _three(atk100);
        a[0].ability = uint256(uint160(address(new Angery())));
        a[0].stats.hp = 600;
        _begin(a, _three(atk100));
        uint256 bothHitA0 = _side(0, targetBits(A0), 0, targetBits(A0));
        _turn(_rest(), bothHitA0);
        assertEq(_hp(0, 0), -200);
        _turn(_rest(), bothHitA0);
        assertEq(_hp(0, 0), -300, "healed 600 / 6");
    }

    /// @dev Precomputed salts: turn 0 (0xC0FFEE) and turn 1 (side-0 salt 12) both proc mon 0 only.
    function test_carrotHarvest_alliesRollIndependently() public {
        Mon[] memory a = _three(IMoveSet(address(0)));
        a[0].ability = a[1].ability = uint256(uint160(address(new CarrotHarvest())));
        _begin(a, _three(IMoveSet(address(0))));
        _turn(sideWord(REST, 0, REST, 0, 12), _rest());
        assertEq(_stamina(0, 0), 2);
        assertEq(_stamina(0, 1), 0);
    }

    function test_interweaving_debuffsTheMirrorSlot() public {
        Mon[] memory a = _three(IMoveSet(address(0)));
        a[1].ability = uint256(uint160(address(new Interweaving())));
        _begin(a, _three(IMoveSet(address(0))));
        assertLt(_atk(1, 1), 0);
        assertEq(_atk(1, 0), 0);
    }

    // ---- Initialize ----

    function test_initializePassesToTheMonThatReplacesTheCaster() public {
        Initialize initialize = new Initialize();
        Mon[] memory team = new Mon[](4);
        for (uint256 i; i < 4; ++i) {
            team[i] = _mon(_stats(1000, 10), _moves(initialize), 0);
        }
        _begin(team, team);
        _turn(_side(0, 0, REST, 0), _rest());
        assertEq(_atk(0, 0), 5);
        _turn(_side(REST, 0, SWITCH_MOVE_INDEX, 2), _rest());
        assertEq(_atk(0, 2), 0, "its mate's replacement gets nothing");
        _turn(_side(SWITCH_MOVE_INDEX, 3, REST, 0), _rest());
        assertEq(_atk(0, 3), 5);
    }
}
