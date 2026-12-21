// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import "../../Constants.sol";
import "../../Enums.sol";
import {MoveMeta, StatBoostToApply} from "../../Structs.sol";

import {IEngine} from "../../IEngine.sol";
import {BasicEffect} from "../../effects/BasicEffect.sol";
import {IEffect} from "../../effects/IEffect.sol";
import {TargetLib} from "../../lib/TargetLib.sol";
import {IMoveSet} from "../../moves/IMoveSet.sol";

/// @notice Hit the target and call its committed action (extraData: move slot 0-3, 4 Swap, 5 Rest). A correct
///         call cancels it and boosts Rubikid's ATK, then locks Preordain until Rubikid switches out.
contract Preordain is IMoveSet, BasicEffect {
    uint32 public constant BASE_POWER = 15;
    uint8 public constant BOOST_PERCENT = 50;

    uint16 public constant CALL_SWAP = 4;
    uint16 public constant CALL_REST = 5;

    /// @notice The call a committed move index answers to: its move slot, CALL_SWAP or CALL_REST.
    function actionOf(uint8 packedMoveIndex) public pure returns (uint16) {
        uint8 stored = packedMoveIndex & MOVE_INDEX_MASK;
        if (stored == SWITCH_MOVE_INDEX) {
            return CALL_SWAP;
        }
        if (stored == NO_OP_MOVE_INDEX || stored == 0) {
            return CALL_REST;
        }
        return stored - MOVE_INDEX_OFFSET;
    }

    function move(
        IEngine engine,
        bytes32 battleKey,
        uint256 attackerPlayerIndex,
        uint256 attackerMonIndex,
        uint256 targetBits,
        uint256 activesPacked,
        uint16 extraData,
        uint256 rng
    ) external {
        uint256 targetSlot = TargetLib.lowestSlot(targetBits);
        if (targetSlot == NO_SLOT) {
            return;
        }
        (bool locked,,) = engine.getEffectData(battleKey, attackerPlayerIndex, attackerMonIndex, address(this));
        if (locked) {
            return;
        }
        engine.dispatchStandardAttack(
            attackerPlayerIndex,
            attackerMonIndex,
            targetBits,
            BASE_POWER,
            DEFAULT_ACCURACY,
            DEFAULT_VOL,
            Type.Cosmic,
            MoveClass.Physical,
            DEFAULT_CRIT_RATE,
            0,
            IEffect(address(0)),
            rng
        );
        uint256 defSide = TargetLib.sideOf(targetSlot);
        uint16 actual = actionOf(engine.getMoveDecisionForSlot(battleKey, defSide, targetSlot & 1).packedMoveIndex);
        if ((extraData & EXTRA_DATA_PAYLOAD_MASK) != actual) {
            return;
        }
        uint256 defMon = TargetLib.activeAt(activesPacked, targetSlot);
        if (engine.getMonStateForBattle(battleKey, defSide, defMon, MonStateIndexName.IsKnockedOut) == 1) {
            return;
        }

        if (!engine.hasSlotActedThisTurn(targetSlot)) {
            // An out-of-lane index is a silent no-op, and not a rest, so a cancelled rest regens nothing.
            engine.setMoveForSlot(battleKey, defSide, targetSlot & 1, uint8(MOVE_LANES_PER_MON), 0);
        }

        engine.addEffect(attackerPlayerIndex, attackerMonIndex, IEffect(address(this)), bytes32(0));
        StatBoostToApply[] memory boosts = new StatBoostToApply[](1);
        boosts[0] = StatBoostToApply({
            stat: MonStateIndexName.Attack, boostPercent: BOOST_PERCENT, boostType: StatBoostType.Multiply
        });
        engine.addStatBoost(attackerPlayerIndex, attackerMonIndex, boosts, StatBoostFlag.Temp);
    }

    // Steps: OnMonSwitchOut, ALWAYS_APPLIES
    function getStepsBitmap() external pure override returns (uint32) {
        return 0x8020;
    }

    function onMonSwitchOut(IEngine, bytes32, uint256, bytes32 extraData, uint256, uint256, uint256)
        external
        pure
        override
        returns (bytes32, bool)
    {
        return (extraData, true);
    }

    function stamina(IEngine, bytes32, uint256, uint256) public pure returns (uint32) {
        return 1;
    }

    // SWITCH_PRIORITY + 1: acts before switches, and order hooks (Time Flip) leave it alone.
    function priority(IEngine, bytes32, uint256) public pure returns (uint32) {
        return DEFAULT_PRIORITY + 4;
    }

    function moveType(IEngine, bytes32) public pure returns (Type) {
        return Type.Cosmic;
    }

    function moveClass(IEngine, bytes32) public pure returns (MoveClass) {
        return MoveClass.Physical;
    }

    function getMeta(IEngine engine, bytes32 battleKey, uint256 attackerPlayerIndex, uint256 attackerMonIndex)
        external
        pure
        returns (MoveMeta memory)
    {
        return MoveMeta({
            moveType: moveType(engine, battleKey),
            moveClass: moveClass(engine, battleKey),
            priority: priority(engine, battleKey, attackerPlayerIndex),
            stamina: stamina(engine, battleKey, attackerPlayerIndex, attackerMonIndex),
            basePower: BASE_POWER
        });
    }
}
