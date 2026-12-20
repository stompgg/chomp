// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import "../../../src/Constants.sol";
import {MonStateIndexName} from "../../../src/Enums.sol";
import {EffectInstance} from "../../../src/Structs.sol";
import {SwitchInEffect} from "../../../src/effects/battlefield/SwitchInEffect.sol";
import {BurnStatus} from "../../../src/effects/status/BurnStatus.sol";
import {ZapStatus} from "../../../src/effects/status/ZapStatus.sol";
import {MoveStreamLib} from "../../../src/lib/MoveStreamLib.sol";
import {SubGameLib} from "../../../src/lib/SubGameLib.sol";

import {sideWord, targetBits} from "../../abstract/SlotWire.sol";
import {SubGameEngine, SubGameHelper} from "../../abstract/SubGameHelper.sol";
import {RawDamageMove} from "../../mocks/RawDamageMove.sol";

/// @dev Plays any number of doubles turns of a sub-game and stops.
contract SlotSubGameEngine is SubGameEngine {
    function playPartialSlotTurns(uint256 header, uint256[] calldata patch, bytes calldata moves)
        external
        returns (bytes32 battleKey)
    {
        battleKey = _startSubGame(header, patch);
        bytes32 storageKey = _getStorageKey(battleKey);
        for (uint256 i; i < moves.length / MoveStreamLib.SLOT_TURN_BYTES; ++i) {
            (uint256 side0, uint256 side1) = MoveStreamLib.slotEntry(moves, i);
            _executeBatchedSlotEntry(battleKey, storageKey, side0, side1, false);
            _resetBatchedTurnTransients();
        }
        this.resetCallContext();
    }
}

contract SwitchInEffectTest is SubGameHelper {
    uint256 constant ZAP = 5;
    uint256 constant BURN = 1;
    uint8 constant SW = SWITCH_MOVE_INDEX;
    uint8 constant NOOP = NO_OP_MOVE_INDEX;
    uint256 constant RESET = SubGameLib.FLAG_RESET;
    uint256 constant SIDE_0 = 1;

    SlotSubGameEngine engine;
    SwitchInEffect switchIn;
    ZapStatus zap;
    BurnStatus burn;
    uint256 ko;
    uint256 chip;

    function setUp() public {
        engine = new SlotSubGameEngine();
        switchIn = new SwitchInEffect();
        zap = new ZapStatus();
        burn = new BurnStatus();
        ko = uint256(uint160(address(new RawDamageMove(int32(HP)))));
        chip = uint256(uint160(address(new RawDamageMove(30))));
        vm.startPrank(PLAYER);
    }

    // --- config -------------------------------------------------------------

    function _zapConfig(uint256 sides) internal view returns (uint256) {
        return sides | (uint256(uint160(address(zap))) << 96);
    }

    function _addSwitchIn(uint256 config) internal {
        patch.push(_op(SubGameLib.OP_ADD_EFFECT, 2, 0, uint256(uint160(address(switchIn)))));
        patch.push(config);
    }

    /// @dev Player mons are faster; every mon has [ko, chip].
    function _teams(uint256 p0, uint256 p1) internal {
        for (uint256 i; i < p0; ++i) {
            _setMon(0, i, _stats(HP, 5, 20), 0, ko, chip);
        }
        for (uint256 i; i < p1; ++i) {
            _setMon(1, i, _stats(HP, 5, 10), 0, ko, chip);
        }
    }

    function _singles(uint256 flags, uint256 p0Size, uint256 p1Size) internal returns (bytes32 key) {
        key = engine.playPartial(_header(address(0), BATTLE_MODE_SINGLES, flags, p0Size, p1Size), patch, stream);
        _clear();
    }

    function _doubles(uint256 p0Size, uint256 p1Size) internal returns (bytes32 key) {
        key =
            engine.playPartialSlotTurns(_header(address(0), BATTLE_MODE_DOUBLES, RESET, p0Size, p1Size), patch, stream);
        _clear();
    }

    function _status(bytes32 key, uint256 side, uint256 lane) internal view returns (uint256) {
        return engine.getMonStatusClass(key, side, lane);
    }

    function _delta(bytes32 key, uint256 side, uint256 lane, MonStateIndexName f) internal view returns (int32) {
        return engine.getMonStateForBattle(key, side, lane, f);
    }

    // --- singles ------------------------------------------------------------

    /// @dev Lead send-in, a voluntary switch on both sides, then the player's switch-in is knocked out and replaced.
    function _singlesScript(uint256 turns) internal returns (bytes32) {
        _teams(3, 2);
        _addSwitchIn(_zapConfig(SIDE_0));
        _singlesTurn(SW, 0, SW, 0);
        if (turns > 1) {
            _singlesTurn(SW, 1, SW, 1);
        }
        if (turns > 2) {
            _singlesTurn(NOOP, 0, 0, targetBits(0));
        }
        if (turns > 3) {
            _singlesTurn(SW, 2, NOOP, 0);
        }
        return _singles(RESET, 3, 2);
    }

    function test_singlesLeadIsZapped() public {
        bytes32 key = _singlesScript(1);
        assertEq(_status(key, 0, 0), ZAP);
        assertEq(_status(key, 1, 0), 0, "side 1 lead untouched");
    }

    function test_singlesVoluntarySwitchIsZapped() public {
        bytes32 key = _singlesScript(2);
        assertEq(_status(key, 0, 1), ZAP);
        assertEq(_status(key, 1, 1), 0, "side 1 switch-in untouched");
    }

    function test_singlesForcedReplacementIsZapped() public {
        bytes32 key = _singlesScript(4);
        assertTrue(_delta(key, 0, 1, MonStateIndexName.IsKnockedOut) == 1, "the switch-in was knocked out");
        assertEq(engine.getActiveSlots(key)[0], 2);
        assertEq(_status(key, 0, 2), ZAP);
    }

    function test_alreadyStatusedArrivalKeepsItsStatus() public {
        _teams(2, 1);
        _addEffect(0, 1, address(burn));
        _addSwitchIn(_zapConfig(SIDE_0));
        _singlesTurn(SW, 0, SW, 0);
        _singlesTurn(SW, 1, NOOP, 0);
        bytes32 key = _singles(RESET, 2, 1);
        assertEq(_status(key, 0, 0), ZAP);
        assertEq(_status(key, 0, 1), BURN);
        (EffectInstance[] memory effects,) = engine.getEffects(key, 0, 1);
        assertEq(effects.length, 1, "no second entry");
    }

    function test_sideOneFilter() public {
        _teams(1, 2);
        _addSwitchIn(_zapConfig(2));
        _singlesTurn(SW, 0, SW, 0);
        _singlesTurn(NOOP, 0, SW, 1);
        bytes32 key = _singles(RESET, 1, 2);
        assertEq(_status(key, 0, 0), 0);
        assertEq(_status(key, 1, 0), ZAP);
        assertEq(_status(key, 1, 1), ZAP);
    }

    // --- doubles ------------------------------------------------------------

    function _doublesScript(uint256 turns) internal returns (bytes32) {
        return _doublesScriptWith(_zapConfig(SIDE_0), turns);
    }

    function _doublesScriptWith(uint256 config, uint256 turns) internal returns (bytes32) {
        _teams(3, 3);
        _addSwitchIn(config);
        _slotTurn(sideWord(SW, 0, SW, 1, 1), sideWord(SW, 0, SW, 1, 0));
        // The foe knocks out player slot 0; the Zapped player mons lose this turn.
        if (turns > 1) {
            _slotTurn(sideWord(NOOP, 0, NOOP, 0, 2), sideWord(0, targetBits(0), NOOP, 0, 0));
        }
        if (turns > 2) {
            _slotTurn(sideWord(SW, 2, NOOP, 0, 3), sideWord(NOOP, 0, NOOP, 0, 0));
        }
        // Player slot 1, no longer Zapped, knocks out foe slot 0, which the foe replaces.
        if (turns > 3) {
            _slotTurn(sideWord(NOOP, 0, 0, targetBits(2), 4), sideWord(NOOP, 0, NOOP, 0, 0));
        }
        if (turns > 4) {
            _slotTurn(sideWord(NOOP, 0, NOOP, 0, 5), sideWord(SW, 2, NOOP, 0, 0));
        }
        return _doubles(3, 3);
    }

    function test_doublesLeadsOnSideZeroAreZapped() public {
        bytes32 key = _doublesScript(1);
        assertEq(_status(key, 0, 0), ZAP);
        assertEq(_status(key, 0, 1), ZAP);
        assertEq(_status(key, 1, 0), 0);
        assertEq(_status(key, 1, 1), 0);
    }

    function test_doublesReplacementIsZapped() public {
        bytes32 key = _doublesScript(3);
        assertTrue(_delta(key, 0, 0, MonStateIndexName.IsKnockedOut) == 1, "slot 0 was knocked out");
        assertEq(engine.getActiveSlots(key)[0], 2);
        assertEq(_status(key, 0, 2), ZAP);
    }

    function test_doublesSideOneReplacementIsUntouched() public {
        bytes32 key = _doublesScript(5);
        assertTrue(_delta(key, 1, 0, MonStateIndexName.IsKnockedOut) == 1, "foe slot 0 was knocked out");
        assertEq(engine.getActiveSlots(key)[2], 2);
        assertEq(_status(key, 1, 2), 0);
    }

    // --- stat boost and state delta -----------------------------------------

    /// @dev Attack x1.5 and Speed / (100 - 25)% (lane 0 divides) on the lead, then a switch to mon 1.
    function _boostScript(uint256 permBit) internal returns (bytes32) {
        _teams(2, 1);
        _addSwitchIn(SIDE_0 | (1 << 8) | permBit | (25 << 16) | (50 << 24));
        _singlesTurn(SW, 0, SW, 0);
        _singlesTurn(SW, 1, NOOP, 0);
        return _singles(RESET, 2, 1);
    }

    function test_tempStatBoostOnArrival() public {
        bytes32 key = _boostScript(0);
        assertEq(_delta(key, 0, 1, MonStateIndexName.Attack), 50);
        assertEq(_delta(key, 0, 1, MonStateIndexName.Speed), -5);
        assertEq(_delta(key, 0, 0, MonStateIndexName.Attack), 0, "Temp boost left with the mon");
        assertEq(_delta(key, 0, 0, MonStateIndexName.Speed), 0, "Temp boost left with the mon");
        assertEq(_delta(key, 1, 0, MonStateIndexName.Attack), 0, "side 1 untouched");
    }

    function test_permStatBoostOnArrival() public {
        bytes32 key = _boostScript(1 << 15);
        assertEq(_delta(key, 0, 0, MonStateIndexName.Attack), 50, "Perm boost stays");
        assertEq(_delta(key, 0, 0, MonStateIndexName.Speed), -5, "Perm boost stays");
        assertEq(_delta(key, 0, 1, MonStateIndexName.Attack), 50);
        assertEq(_delta(key, 0, 1, MonStateIndexName.Speed), -5);
    }

    function test_stateDeltaDrainsOnArrival() public {
        // HP -10%, stamina -2.
        uint256 config = SIDE_0 | (uint256(uint8(int8(-10))) << 56) | (uint256(uint8(int8(-2))) << 64);
        _teams(1, 1);
        _addSwitchIn(config);
        _singlesTurn(SW, 0, SW, 0);
        bytes32 key = _singles(RESET | SubGameLib.FLAG_REST_REGEN_ONLY, 1, 1);
        assertEq(_delta(key, 0, 0, MonStateIndexName.Hp), -10);
        assertEq(_delta(key, 0, 0, MonStateIndexName.Stamina), -2);
        assertEq(_delta(key, 1, 0, MonStateIndexName.Hp), 0, "side 1 untouched");
    }

    function test_stateDeltaRestoresUpToMax() public {
        // HP +20%, stamina +5: the hurt mon gets 20 HP and its 3 missing stamina, the healthy one nothing.
        uint256 config = SIDE_0 | (uint256(20) << 56) | (uint256(5) << 64);
        _teams(2, 1);
        _setState(0, 1, SubGameLib.STATE_HP | SubGameLib.STATE_STAMINA, -50, -3);
        _addSwitchIn(config);
        _singlesTurn(SW, 0, SW, 0);
        _singlesTurn(SW, 1, NOOP, 0);
        bytes32 key = _singles(RESET | SubGameLib.FLAG_REST_REGEN_ONLY, 2, 1);
        assertEq(_delta(key, 0, 0, MonStateIndexName.Hp), 0);
        assertEq(_delta(key, 0, 0, MonStateIndexName.Stamina), 0);
        assertEq(_delta(key, 0, 1, MonStateIndexName.Hp), -30);
        assertEq(_delta(key, 0, 1, MonStateIndexName.Stamina), 0);
    }

    // --- once per mon ---------------------------------------------------------

    uint256 constant ONCE = 1 << 13;

    function _seenMask(bytes32 key) internal view returns (uint256) {
        (EffectInstance[] memory globals,) = engine.getEffects(key, 2, 0);
        return (uint256(globals[0].data) >> 72) & 0xFFFF;
    }

    /// @dev Perm Attack x1.5 and stamina -1 on side 0; mon 0 and mon 1 each arrive twice.
    function _reArrivalScript(uint256 onceBit) internal returns (bytes32) {
        _teams(2, 1);
        _addSwitchIn(SIDE_0 | onceBit | (1 << 15) | (50 << 24) | (uint256(uint8(int8(-1))) << 64));
        _singlesTurn(SW, 0, SW, 0);
        _singlesTurn(SW, 1, NOOP, 0);
        _singlesTurn(SW, 0, NOOP, 0);
        _singlesTurn(SW, 1, NOOP, 0);
        return _singles(RESET | SubGameLib.FLAG_REST_REGEN_ONLY, 2, 1);
    }

    function test_onceActsOnEachMonsFirstArrivalOnly() public {
        bytes32 key = _reArrivalScript(ONCE);
        for (uint256 mon; mon < 2; ++mon) {
            assertEq(_delta(key, 0, mon, MonStateIndexName.Attack), 50, "one Perm stack");
            assertEq(_delta(key, 0, mon, MonStateIndexName.Stamina), -1, "stamina once");
        }
        assertEq(_seenMask(key), 0x3);
    }

    function test_withoutOnceEveryArrivalActs() public {
        bytes32 key = _reArrivalScript(0);
        for (uint256 mon; mon < 2; ++mon) {
            assertEq(_delta(key, 0, mon, MonStateIndexName.Attack), 125, "two Perm stacks");
            assertEq(_delta(key, 0, mon, MonStateIndexName.Stamina), -2);
        }
        assertEq(_seenMask(key), 0, "nothing tracked");
    }

    function test_onceMarksABlockedArrival() public {
        _teams(2, 1);
        _addEffect(0, 1, address(burn));
        _addSwitchIn(_zapConfig(SIDE_0) | ONCE);
        _singlesTurn(SW, 0, SW, 0);
        _singlesTurn(SW, 1, NOOP, 0);
        bytes32 key = _singles(RESET, 2, 1);
        assertEq(_status(key, 0, 1), BURN);
        assertEq(_seenMask(key), 0x3, "the gated arrival counts");
    }

    function test_onceMarksDoublesReplacement() public {
        bytes32 key = _doublesScriptWith(_zapConfig(SIDE_0) | ONCE, 3);
        assertEq(_status(key, 0, 2), ZAP);
        assertEq(_seenMask(key), 0x7, "side 0 mons 0-2; side 1 is filtered before marking");
    }

    // --- campaign usage -----------------------------------------------------

    function test_campaignBuffLastsOneSubGame() public {
        uint256[2] memory rosters;
        bytes32 key = bytes32(uint256(uint160(PLAYER)));

        // The Zapped lead loses turn 1, so the player's KO lands on turn 2.
        _teams(1, 1);
        _addSwitchIn(_zapConfig(SIDE_0));
        _singlesTurn(SW, 0, SW, 0);
        _singlesTurn(0, targetBits(2), NOOP, 0);
        _singlesTurn(0, targetBits(2), NOOP, 0);
        engine.playSubGame(_header(address(0), BATTLE_MODE_SINGLES, RESET, 1, 1), rosters, patch, stream);
        _clear();
        assertEq(engine.getWinner(key), PLAYER);
        assertEq(engine.getTurnIdForBattleState(key), 2);

        // The next sub-game's patch has no buff: the boundary dropped it.
        _setMon(1, 0, _stats(HP, 5, 10), 0, ko, chip);
        _singlesTurn(SW, 0, SW, 0);
        key = _singles(0, 1, 1);
        (EffectInstance[] memory globals,) = engine.getEffects(key, 2, 0);
        assertEq(globals.length, 0);
        assertEq(_status(key, 0, 0), 0);
    }
}
