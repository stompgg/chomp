// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import "../../Constants.sol";
import "../../Enums.sol";
import {MoveMeta, StatBoostToApply} from "../../Structs.sol";

import {IEngine} from "../../IEngine.sol";
import {BasicEffect} from "../../effects/BasicEffect.sol";
import {IEffect} from "../../effects/IEffect.sol";
import {SwitchTargetLib} from "../../lib/SwitchTargetLib.sol";
import {TargetLib} from "../../lib/TargetLib.sol";
import {IMoveSet} from "../../moves/IMoveSet.sol";

/// @notice Call the target's committed action (extraData: 0 Move, 1 Swap, 2 Rest) and hit it; a correct
///         call adds that action's prize. Once per switch-in, tracked by a self-marker removed on switch-out.
contract Preordain is IMoveSet, BasicEffect {
    uint32 public constant BASE_POWER = 30;
    uint8 public constant DEBUFF_PERCENT = 25;

    uint16 public constant CALL_MOVE = 0;
    uint16 public constant CALL_SWAP = 1;
    uint16 public constant CALL_REST = 2;

    /// @notice The action class a committed move index belongs to (CALL_MOVE / CALL_SWAP / CALL_REST).
    function actionOf(uint8 packedMoveIndex) public pure returns (uint16) {
        uint8 stored = packedMoveIndex & MOVE_INDEX_MASK;
        if (stored == SWITCH_MOVE_INDEX) {
            return CALL_SWAP;
        }
        if (stored == NO_OP_MOVE_INDEX) {
            return CALL_REST;
        }
        return CALL_MOVE;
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
        (bool used,,) = engine.getEffectData(battleKey, attackerPlayerIndex, attackerMonIndex, address(this));
        if (used) {
            return;
        }
        engine.addEffect(attackerPlayerIndex, attackerMonIndex, IEffect(address(this)), bytes32(0));

        uint256 defSide = TargetLib.sideOf(targetSlot);
        uint16 actual = actionOf(engine.getMoveDecisionForSlot(battleKey, defSide, targetSlot & 1).packedMoveIndex);
        _hit(engine, attackerPlayerIndex, attackerMonIndex, targetBits, rng);
        if (extraData != actual) {
            return;
        }

        uint256 defMon = TargetLib.activeAt(activesPacked, targetSlot);
        if (engine.getMonStateForBattle(battleKey, defSide, defMon, MonStateIndexName.IsKnockedOut) == 1) {
            return;
        }
        if (actual == CALL_MOVE) {
            StatBoostToApply[] memory boosts = new StatBoostToApply[](2);
            boosts[0] = StatBoostToApply({
                stat: MonStateIndexName.Attack, boostPercent: DEBUFF_PERCENT, boostType: StatBoostType.Divide
            });
            boosts[1] = StatBoostToApply({
                stat: MonStateIndexName.SpecialAttack, boostPercent: DEBUFF_PERCENT, boostType: StatBoostType.Divide
            });
            engine.addStatBoost(defSide, defMon, boosts, StatBoostFlag.Temp);
        } else if (actual == CALL_SWAP) {
            int32 next = SwitchTargetLib.findRandomNonKOed(
                engine,
                battleKey,
                defSide,
                targetSlot & 1,
                defMon,
                TargetLib.activeAt(activesPacked, targetSlot ^ 1),
                rng
            );
            if (next != -1) {
                engine.switchActiveMonForSlot(defSide, targetSlot & 1, uint256(uint32(next)));
                _hit(engine, attackerPlayerIndex, attackerMonIndex, targetBits, rng);
            }
        } else {
            int32 defStamina = int32(engine.getMonValueForBattle(battleKey, defSide, defMon, MonStateIndexName.Stamina))
                + _delta(engine.getMonStateForBattle(battleKey, defSide, defMon, MonStateIndexName.Stamina));
            if (defStamina <= 0) {
                return;
            }
            engine.updateMonState(defSide, defMon, MonStateIndexName.Stamina, -1);
            if (
                _delta(
                        engine.getMonStateForBattle(
                            battleKey, attackerPlayerIndex, attackerMonIndex, MonStateIndexName.Stamina
                        )
                    ) < 0
            ) {
                engine.updateMonState(attackerPlayerIndex, attackerMonIndex, MonStateIndexName.Stamina, 1);
            }
        }
    }

    function _delta(int32 raw) internal pure returns (int32) {
        return raw == CLEARED_MON_STATE_SENTINEL ? int32(0) : raw;
    }

    function _hit(
        IEngine engine,
        uint256 attackerPlayerIndex,
        uint256 attackerMonIndex,
        uint256 targetBits,
        uint256 rng
    ) internal {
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

    function priority(IEngine, bytes32, uint256) public pure returns (uint32) {
        return DEFAULT_PRIORITY;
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
