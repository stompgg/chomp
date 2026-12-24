// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {
    BATTLE_MODE_DOUBLES,
    BATTLE_MODE_SINGLES,
    NO_OP_MOVE_INDEX,
    SWITCH_MOVE_INDEX
} from "../src/Constants.sol";
import {IRuleset} from "../src/IRuleset.sol";
import {Mon} from "../src/Structs.sol";
import {IEffect} from "../src/effects/IEffect.sol";
import {BlessedStatus} from "../src/effects/status/BlessedStatus.sol";

import {DoublesHelper} from "./abstract/DoublesHelper.sol";
import {BenchHitMove} from "./mocks/BenchHitMove.sol";
import {EffectAbility} from "./mocks/EffectAbility.sol";
import {HookCounterEffect} from "./mocks/HookCounterEffect.sol";
import {playSlotTurn, playTurn} from "./abstract/SlotWire.sol";

/// @notice A state change runs the changed mon's own effects, on the field or the bench, in every mode.
contract BenchedMonEffectsTest is DoublesHelper {
    BenchHitMove hit;
    BlessedStatus bless;
    HookCounterEffect counter;

    function setUp() public {
        _setUpDoubles();
        hit = new BenchHitMove(30);
        bless = new BlessedStatus();
        counter = new HookCounterEffect();
    }

    /// @dev BOB's mons get `effect` when they enter, and all of them pass through the field once. Ends with
    ///      his last mon (singles) or last two (doubles) active.
    function _start(uint8 mode, IEffect effect) internal returns (uint256 benched, uint256 active) {
        uint256 size = mode == BATTLE_MODE_SINGLES ? 2 : 3;
        Mon[] memory aTeam = new Mon[](size);
        Mon[] memory bTeam = new Mon[](size);
        for (uint256 i; i < size; ++i) {
            aTeam[i] = _mkMon(100, 10, hit);
            bTeam[i] = _mkMon(100, 5, hit);
            bTeam[i].ability = uint256(uint160(address(new EffectAbility(effect))));
        }
        _startWithMode(aTeam, bTeam, IRuleset(address(0)), mode);
        if (mode == BATTLE_MODE_SINGLES) {
            _turn(SWITCH_MOVE_INDEX, 0, SWITCH_MOVE_INDEX, 0);
            _turn(NO_OP_MOVE_INDEX, 0, SWITCH_MOVE_INDEX, 1);
            return (0, 1);
        }
        _turn0Leads();
        engine.resetCallContext();
        _slotTurn(_side(NO_OP_MOVE_INDEX, 0, NO_OP_MOVE_INDEX, 0), _side(SWITCH_MOVE_INDEX, 2, NO_OP_MOVE_INDEX, 0));
        return (0, 2);
    }

    function _turn(uint8 a, uint16 ax, uint8 b, uint16 bx) internal {
        playTurn(engine, battleKey, a, 1, ax, b, 2, bx);
        engine.resetCallContext();
    }

    function _slotTurn(uint256 side0, uint256 side1) internal {
        playSlotTurn(engine, battleKey, side0, side1);
        engine.resetCallContext();
    }

    /// @dev ALICE hits BOB's roster mon `target` while he rests.
    function _hit(uint8 mode, uint256 target) internal {
        if (mode == BATTLE_MODE_SINGLES) {
            _turn(0, uint16(target), NO_OP_MOVE_INDEX, 0);
        } else {
            _slotTurn(
                _side(0, uint16(target), NO_OP_MOVE_INDEX, 0), _side(NO_OP_MOVE_INDEX, 0, NO_OP_MOVE_INDEX, 0)
            );
        }
    }

    function _checkHooks(uint8 mode) internal {
        (uint256 benched, uint256 active) = _start(mode, counter);
        uint256 activeUpdates = counter.updates(active);
        _hit(mode, benched);
        assertEq(counter.preDamage(benched), 1);
        assertEq(counter.afterDamage(benched), 1);
        assertEq(counter.updates(benched), 1);
        assertEq(counter.preDamage(active), 0);
        assertEq(counter.afterDamage(active), 0);
        assertEq(counter.updates(active), activeUpdates);

        _hit(mode, active);
        assertEq(counter.preDamage(active), 1);
        assertEq(counter.afterDamage(active), 1);
        assertEq(counter.afterDamage(benched), 1);
    }

    function test_hooksRunForTheBenchedMon_singles() public {
        _checkHooks(BATTLE_MODE_SINGLES);
    }

    function test_hooksRunForTheBenchedMon_doubles() public {
        _checkHooks(BATTLE_MODE_DOUBLES);
    }

    /// @dev Both mons are Blessed: the benched one's blessing absorbs the hit, the active one keeps its own.
    function _checkBless(uint8 mode) internal {
        (uint256 benched, uint256 active) = _start(mode, bless);
        _hit(mode, benched);
        assertEq(_hp(1, benched), 0);
        assertEq(engine.getMonStatusClass(battleKey, 1, benched), 0);
        assertEq(engine.getMonStatusClass(battleKey, 1, active), 6);
        _hit(mode, benched);
        assertEq(_hp(1, benched), -30);
    }

    function test_benchedBlessingIsTheOneSpent_singles() public {
        _checkBless(BATTLE_MODE_SINGLES);
    }

    function test_benchedBlessingIsTheOneSpent_doubles() public {
        _checkBless(BATTLE_MODE_DOUBLES);
    }
}
