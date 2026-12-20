// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {DEFAULT_PRIORITY, NO_OP_MOVE_INDEX, SWITCH_MOVE_INDEX} from "../../src/Constants.sol";
import {MonStateIndexName, MoveClass, Type} from "../../src/Enums.sol";
import {Mon, MonStats} from "../../src/Structs.sol";
import {IEffect} from "../../src/effects/IEffect.sol";
import {ATTACK_PARAMS} from "../../src/moves/StandardAttackStructs.sol";

import {SinglesHelper} from "./SinglesHelper.sol";

/// @dev Base for the per-mon suites (singles, ALICE is side 0). A test builds mons with `_mon` and overrides
///      only the fields it is about, then plays turns and reads state without repeating the battle key.
abstract contract MonTestHelper is SinglesHelper {
    uint8 constant REST = NO_OP_MOVE_INDEX;
    uint8 constant SWAP = SWITCH_MOVE_INDEX;

    bytes32 battleKey;

    // ---- builders ----

    /// @dev Every combat stat and the speed are `stat`, so between two such mons a hit deals about its power.
    function _mon(uint32 hp, uint32 stat, uint256[] memory moves) internal pure returns (Mon memory) {
        return Mon({
            stats: MonStats({
                hp: hp,
                stamina: 10,
                speed: stat,
                attack: stat,
                defense: stat,
                specialAttack: stat,
                specialDefense: stat,
                type1: Type.Yin,
                type2: Type.None,
                critBonus: 0
            }),
            moves: moves,
            ability: 0
        });
    }

    function _word(address deployed) internal pure returns (uint256) {
        return uint256(uint160(deployed));
    }

    function _moves(address a) internal pure returns (uint256[] memory moves) {
        moves = new uint256[](1);
        moves[0] = _word(a);
    }

    function _moves(address a, address b) internal pure returns (uint256[] memory moves) {
        moves = new uint256[](2);
        (moves[0], moves[1]) = (_word(a), _word(b));
    }

    function _moves(address a, address b, address c) internal pure returns (uint256[] memory moves) {
        moves = new uint256[](3);
        (moves[0], moves[1], moves[2]) = (_word(a), _word(b), _word(c));
    }

    function _moves(address a, address b, address c, address d) internal pure returns (uint256[] memory moves) {
        moves = new uint256[](4);
        (moves[0], moves[1], moves[2], moves[3]) = (_word(a), _word(b), _word(c), _word(d));
    }

    /// @dev A plain Physical hit: 1 stamina, never misses, crits or varies. Edit a copy for anything else.
    function _params(uint32 power) internal pure returns (ATTACK_PARAMS memory) {
        return ATTACK_PARAMS({
            BASE_POWER: power,
            STAMINA_COST: 1,
            ACCURACY: 100,
            PRIORITY: DEFAULT_PRIORITY,
            MOVE_TYPE: Type.Fire,
            EFFECT_ACCURACY: 0,
            MOVE_CLASS: MoveClass.Physical,
            CRIT_RATE: 0,
            VOLATILITY: 0,
            NAME: "Test",
            EFFECT: IEffect(address(0))
        });
    }

    function _attack(ATTACK_PARAMS memory params) internal returns (address) {
        return address(attackFactory.createAttack(params));
    }

    function _attack(uint32 power) internal returns (address) {
        return _attack(_params(power));
    }

    /// @dev Deals no damage and always applies `status`.
    function _inflict(IEffect status) internal returns (address) {
        ATTACK_PARAMS memory params = _params(0);
        (params.EFFECT, params.EFFECT_ACCURACY) = (status, 100);
        return _attack(params);
    }

    // ---- turns ----

    /// @dev Starts the battle and sends in both leads.
    function _begin(Mon[] memory alice, Mon[] memory bob) internal {
        battleKey = _start(alice, bob);
        _sendIn(battleKey);
    }

    function _turn(uint8 aliceMove, uint8 bobMove) internal {
        _turn(battleKey, aliceMove, bobMove, 0, 0);
    }

    function _turn(uint8 aliceMove, uint16 aliceExtra, uint8 bobMove, uint16 bobExtra) internal {
        _turn(battleKey, aliceMove, bobMove, aliceExtra, bobExtra);
    }

    /// @dev The forced switch after a KO, played by the side that lost its mon.
    function _replace(uint256 side, uint16 mon) internal {
        assertEq(engine.getBattleContext(battleKey).playerSwitchForTurnFlag, side);
        _playForcedSwitch(engine, battleKey, mon);
    }

    // ---- reads (deltas from base unless named otherwise) ----

    function _state(uint256 side, uint256 mon, MonStateIndexName what) internal view returns (int32) {
        return engine.getMonStateForBattle(battleKey, side, mon, what);
    }

    function _hp(uint256 side, uint256 mon) internal view returns (int32) {
        return _state(side, mon, MonStateIndexName.Hp);
    }

    function _stamina(uint256 side, uint256 mon) internal view returns (int32) {
        return _state(side, mon, MonStateIndexName.Stamina);
    }

    function _ko(uint256 side, uint256 mon) internal view returns (bool) {
        return (engine.getKOBitmap(battleKey, side) >> mon) & 1 != 0;
    }

    function _active(uint256 side) internal view returns (uint256) {
        return side == 0
            ? engine.getBattleContext(battleKey).p0ActiveMonIndex
            : engine.getBattleContext(battleKey).p1ActiveMonIndex;
    }

    /// @dev `side` 2 is the battlefield.
    function _has(uint256 side, uint256 mon, address effect) internal view returns (bool exists) {
        (exists,,) = engine.getEffectData(battleKey, side, mon, effect);
    }
}
