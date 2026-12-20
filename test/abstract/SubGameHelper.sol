// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {Test} from "forge-std/Test.sol";

import {GAME_MONS_PER_TEAM, GAME_MOVES_PER_MON} from "../../src/Constants.sol";
import {Engine} from "../../src/Engine.sol";
import {Type} from "../../src/Enums.sol";
import {MonStats} from "../../src/Structs.sol";
import {MoveStreamLib} from "../../src/lib/MoveStreamLib.sol";
import {SubGameLib} from "../../src/lib/SubGameLib.sol";

/// @dev Engine that can stop partway through a sub-game, so tests can read the state between a patch and
///      the end. `playSubGame` itself only accepts finished games.
contract SubGameEngine is Engine {
    constructor() Engine(GAME_MOVES_PER_MON) {}

    /// @dev Starts a singles sub-game and plays every turn of `moves` (possibly none).
    function playPartial(
        uint256 header,
        uint256[2] calldata rosters,
        uint256[] calldata patch,
        bytes calldata moves
    ) external returns (bytes32 battleKey) {
        battleKey = _startSubGame(header, rosters, patch);
        bytes32 storageKey = _getStorageKey(battleKey);
        for (uint256 i; i < moves.length / MoveStreamLib.SINGLES_TURN_BYTES; ++i) {
            _executeBatchedEntry(battleKey, storageKey, MoveStreamLib.singlesEntry(moves, i), false);
        }
        this.resetCallContext();
    }

    /// @dev Starts a doubles sub-game and plays its send-in.
    function playPartialSlots(
        uint256 header,
        uint256[2] calldata rosters,
        uint256[] calldata patch,
        uint256 side0,
        uint256 side1
    ) external returns (bytes32 battleKey) {
        battleKey = _startSubGame(header, rosters, patch);
        _executeBatchedSlotEntry(battleKey, _getStorageKey(battleKey), side0, side1, false);
        this.resetCallContext();
    }
}

/// @dev Builders for sub-game headers, patches and move streams.
abstract contract SubGameHelper is Test {
    address constant PLAYER = address(0xA11CE);
    uint32 constant HP = 100;

    uint256[] internal patch;
    bytes internal stream;
    uint256 private lateFrom; // Patch index where the late ops start; 0 = none

    function _header(address rewards, uint8 mode, uint256 flags, uint256 p0Size, uint256 p1Size)
        internal
        view
        returns (uint256)
    {
        uint256 lateWords = lateFrom == 0 ? 0 : patch.length - lateFrom;
        return uint256(uint160(rewards)) | (uint256(mode) << 160) | (flags << 168) | (p0Size << 176) | (p1Size << 184)
            | (lateWords << 192);
    }

    function _op(uint256 op, uint256 side, uint256 lane, uint256 payload) internal pure returns (uint256) {
        return op | (side << 8) | (lane << 16) | (payload << 24);
    }

    function _stats(uint32 hp, uint32 stamina, uint32 speed) internal pure returns (MonStats memory) {
        return MonStats({
            hp: hp,
            stamina: stamina,
            speed: speed,
            attack: 100,
            defense: 100,
            specialAttack: 100,
            specialDefense: 100,
            type1: Type.Fire,
            type2: Type.None,
            critBonus: 0
        });
    }

    function _packStats(MonStats memory s) internal pure returns (uint256) {
        return uint256(s.hp) | (uint256(s.stamina) << 32) | (uint256(s.speed) << 64) | (uint256(s.attack) << 96)
            | (uint256(s.defense) << 128) | (uint256(s.specialAttack) << 160) | (uint256(s.specialDefense) << 192)
            | (uint256(uint8(s.type1)) << 224) | (uint256(uint8(s.type2)) << 232) | (uint256(s.critBonus) << 240);
    }

    function _setMon(uint256 side, uint256 lane, MonStats memory stats, uint256 ability, uint256 move0, uint256 move1)
        internal
    {
        patch.push(_op(SubGameLib.OP_SET_MON, side, lane, 0));
        patch.push(_packStats(stats));
        patch.push(ability);
        patch.push(move0);
        patch.push(move1);
        patch.push(0);
        patch.push(0);
    }

    function _setState(uint256 side, uint256 lane, uint256 fields, int32 hpDelta, int32 staminaDelta) internal {
        uint256 payload = fields | (uint256(uint32(hpDelta)) << 8) | (uint256(uint32(staminaDelta)) << 40);
        patch.push(_op(SubGameLib.OP_SET_STATE, side, lane, payload));
    }

    /// @dev Ops added from here on are applied after the send-in.
    function _late() internal {
        lateFrom = patch.length;
    }

    function _addEffect(uint256 side, uint256 lane, address effect) internal {
        patch.push(_op(SubGameLib.OP_ADD_EFFECT, side, lane, uint256(uint160(effect))));
        patch.push(0);
    }

    function _singlesTurn(uint8 m0, uint16 e0, uint8 m1, uint16 e1) internal {
        uint104 salt = uint104(stream.length + 1);
        stream = abi.encodePacked(stream, m0, e0, salt, m1, e1);
    }

    function _slotTurn(uint256 side0, uint256 side1) internal {
        stream = abi.encodePacked(stream, uint152(side0), uint48(side1));
    }

    function _clear() internal {
        delete patch;
        delete lateFrom;
        delete stream;
    }
}
