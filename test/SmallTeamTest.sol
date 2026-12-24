// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {BATTLE_MODE_SINGLES, SWITCH_MOVE_INDEX} from "../src/Constants.sol";
import {Type} from "../src/Enums.sol";
import {IRuleset} from "../src/IRuleset.sol";
import {Mon} from "../src/Structs.sol";

import {DoublesHelper} from "./abstract/DoublesHelper.sol";
import {playTurn} from "./abstract/SlotWire.sol";
import {ForceSwitchMove} from "./mocks/ForceSwitchMove.sol";

/// @notice Singles with two mons a side: no switch path may reach a lane past the team.
contract SmallTeamTest is DoublesHelper {
    function setUp() public {
        _setUpDoubles();
        ForceSwitchMove drag =
            new ForceSwitchMove(ForceSwitchMove.Args({TYPE: Type.Fire, STAMINA_COST: 0, PRIORITY: 3}));
        Mon[] memory team = new Mon[](2);
        team[0] = _mkMon(100, 10, drag);
        team[1] = team[0];
        _startWithMode(team, team, IRuleset(address(0)), BATTLE_MODE_SINGLES);
        playTurn(engine, battleKey, SWITCH_MOVE_INDEX, 1, 0, SWITCH_MOVE_INDEX, 2, 0);
        engine.resetCallContext();
    }

    function test_switchPastTheTeamIsInvalid() public {
        assertTrue(engine.validatePlayerMoveForBattle(battleKey, SWITCH_MOVE_INDEX, 0, 1));
        assertFalse(engine.validatePlayerMoveForBattle(battleKey, SWITCH_MOVE_INDEX, 0, 2));
    }

    function test_forcedSwitchPastTheTeamIsIgnored() public {
        // ForceSwitchMove payload: bit 0 = side, bits 1+ = target lane. Alice drags Bob to lane 2.
        playTurn(engine, battleKey, 0, 1, uint16(1 | (2 << 1)), 0, 2, uint16(1 | (2 << 1)));
        assertEq(engine.getActiveSlots(battleKey)[2], 0);
    }
}
