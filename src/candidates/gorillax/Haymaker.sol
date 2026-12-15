// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import {DEFAULT_PRIORITY, NO_SLOT} from "../../Constants.sol";
import {MoveClass, Type} from "../../Enums.sol";
import {IEngine} from "../../IEngine.sol";
import {TargetLib} from "../../lib/TargetLib.sol";
import {CandidateMove} from "../CandidateMove.sol";

/// Earth Physical, 150 BP, 3 stamina. Only connects if the target chose neither a damaging move
/// nor a switch this turn (setup, status, or rest); otherwise it whiffs.
contract Haymaker is CandidateMove {
    uint32 public constant BASE_POWER = 150;

    constructor() CandidateMove(Type.Earth, MoveClass.Physical, DEFAULT_PRIORITY, 3, 0) {}

    function move(
        IEngine engine,
        bytes32 battleKey,
        uint256 attackerPlayerIndex,
        uint256 attackerMonIndex,
        uint256 targetBits,
        uint256 activesPacked,
        uint16,
        uint256 rng
    ) external {
        uint256 slot = TargetLib.lowestSlot(targetBits);
        if (slot == NO_SLOT) return;
        uint256 defMon = TargetLib.activeAt(activesPacked, slot);
        if (_choseSwitch(engine, battleKey, slot) || _choseDamagingMove(engine, battleKey, slot, defMon)) {
            return;
        }
        _attack(engine, attackerPlayerIndex, attackerMonIndex, targetBits, BASE_POWER, rng);
    }
}
