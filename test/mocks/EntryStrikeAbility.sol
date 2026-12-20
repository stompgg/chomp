// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {IEngine} from "../../src/IEngine.sol";
import {IAbility} from "../../src/abilities/IAbility.sol";

/// @dev On entry (after turn 0), logs the mon and hits the opposing side's slot 0 for DAMAGE.
contract EntryStrikeAbility is IAbility {
    int32 public constant DAMAGE = 10;

    /// @dev (side << 8 | mon), in activation order.
    uint256[] public log;

    function activateOnSwitch(IEngine engine, bytes32 battleKey, uint256 side, uint256 mon) external {
        if (engine.getTurnIdForBattleState(battleKey) == 0) {
            return;
        }
        log.push(side << 8 | mon);
        engine.dealDamage(side ^ 1, engine.getActiveSlots(battleKey)[(side ^ 1) << 1], DAMAGE);
    }

    function entries() external view returns (uint256[] memory) {
        return log;
    }

    function clear() external {
        delete log;
    }
}
