// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {
    MOVE_INDEX_MASK,
    NO_OP_MOVE_INDEX,
    NO_SLOT,
    STATUS_CLASS_MASK,
    STATUS_CLASS_SHIFT,
    SWITCH_MOVE_INDEX
} from "../../Constants.sol";
import {IEngine} from "../../IEngine.sol";
import {MoveDecision} from "../../Structs.sol";

import {TargetLib} from "../../lib/TargetLib.sol";
import {StatusEffect} from "./StatusEffect.sol";

contract SleepStatus is StatusEffect {
    uint256 constant STATUS_CLASS = 3;

    uint256 constant DURATION = 3;

    // Steps: OnApply, RoundStart, RoundEnd
    function getStepsBitmap() external pure override returns (uint32) {
        return 0x07 | uint16(STATUS_CLASS << STATUS_CLASS_SHIFT);
    }

    // Extra apply condition beyond the Engine's lane gate (which already guarantees the mon is
    // status-free before this is called — hence no ALWAYS_APPLIES_BIT on this status).
    // Enforces one sleeper per side. A KO'd sleeper doesn't count: its Sleep can never tick down.
    function shouldApply(IEngine engine, bytes32 battleKey, bytes32, uint256 targetIndex, uint256)
        public
        view
        override
        returns (bool)
    {
        (uint256 statusLanes, uint256 koBitmap) = engine.getSideStatus(battleKey, targetIndex);
        while (statusLanes != 0) {
            if (statusLanes & STATUS_CLASS_MASK == STATUS_CLASS && koBitmap & 1 == 0) {
                return false;
            }
            statusLanes >>= 4;
            koBitmap >>= 1;
        }
        return true;
    }

    function _applySleep(
        IEngine engine,
        bytes32 battleKey,
        uint256 targetIndex,
        uint256 monIndex,
        uint256 activesPacked
    ) internal {
        // Rewrite the sleeper's own slot; a benched sleeper (possible mid-pass in 2-slot
        // battles) has no pending move to overwrite.
        uint256 slot = TargetLib.slotOfMon(activesPacked, targetIndex, monIndex);
        if (slot == NO_SLOT) {
            return;
        }
        MoveDecision memory moveDecision = engine.getMoveDecisionForSlot(battleKey, targetIndex, slot & 1);
        uint8 moveIndex = moveDecision.packedMoveIndex & MOVE_INDEX_MASK;
        if (moveIndex != SWITCH_MOVE_INDEX) {
            engine.setMoveForSlot(battleKey, targetIndex, slot & 1, NO_OP_MOVE_INDEX, 0);
        }
    }

    // At the start of the turn, check to see if we should apply sleep or end early
    function onRoundStart(
        IEngine engine,
        bytes32 battleKey,
        uint256 rng,
        bytes32 extraData,
        uint256 targetIndex,
        uint256 monIndex,
        uint256 activesPacked
    ) external override returns (bytes32, bool) {
        rng = uint256(keccak256(abi.encode(rng, targetIndex, monIndex)));
        bool wakeEarly = rng % 3 == 0;
        if (!wakeEarly) {
            _applySleep(engine, battleKey, targetIndex, monIndex, activesPacked);
        }
        return (extraData, wakeEarly);
    }

    // On apply, cancels the target's pending move and sets the extraData to be the duration
    function onApply(
        IEngine engine,
        bytes32 battleKey,
        uint256 rng,
        bytes32 data,
        uint256 targetIndex,
        uint256 monIndex,
        uint256 activesPacked
    ) public override returns (bytes32 updatedExtraData, bool removeAfterRun) {
        // If the target hasn't acted yet this turn, also cancel its pending move.
        uint256 slot = TargetLib.slotOfMon(activesPacked, targetIndex, monIndex);
        if (slot != NO_SLOT && !engine.hasSlotActedThisTurn(slot)) {
            _applySleep(engine, battleKey, targetIndex, monIndex, activesPacked);
        }
        return (bytes32(DURATION), false);
    }

    function onRoundEnd(IEngine, bytes32, uint256, bytes32 extraData, uint256, uint256, uint256)
        external
        pure
        override
        returns (bytes32, bool removeAfterRun)
    {
        uint256 turnsLeft = uint256(extraData);
        if (turnsLeft == 1) {
            return (extraData, true);
        } else {
            return (bytes32(turnsLeft - 1), false);
        }
    }
}
