// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

// @move-context: status-lanes

import "../../Constants.sol";
import "../../Enums.sol";

import {IEngine} from "../../IEngine.sol";
import {MoveMeta} from "../../Structs.sol";
import {IEffect} from "../../effects/IEffect.sol";
import {TargetLib} from "../../lib/TargetLib.sol";
import {IMoveSet} from "../../moves/IMoveSet.sol";
import {MoveSlotLib} from "../../moves/MoveSlotLib.sol";
import {SlodditeLib} from "./SlodditeLib.sol";

contract BeyondThePale is IMoveSet {
    uint32 public constant BASE_POWER = 30;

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
        (bool fed, uint256 fedMon) = SlodditeLib.lastFed(engine, battleKey, attackerPlayerIndex);
        if (fed) {
            _copy(
                engine,
                battleKey,
                attackerPlayerIndex,
                attackerMonIndex,
                targetBits,
                activesPacked,
                engine.getMoveForMonForBattle(battleKey, attackerPlayerIndex, fedMon, 0),
                rng
            );
        }
        if ((engine.getKOBitmap(battleKey, attackerPlayerIndex) >> attackerMonIndex) & 1 != 0) {
            return;
        }
        uint256 defSlot = TargetLib.lowestSlot(targetBits);
        if (defSlot == NO_SLOT) {
            return;
        }
        uint256 defMon = TargetLib.activeAt(activesPacked, defSlot);
        if (
            defMon == EMPTY_ACTIVE_LANE || (engine.getKOBitmap(battleKey, TargetLib.sideOf(defSlot)) >> defMon) & 1 != 0
        ) {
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
            MoveClass.Special,
            DEFAULT_CRIT_RATE,
            0,
            IEffect(address(0)),
            rng
        );
    }

    /// @dev Inline words are decoded and dispatched like the Engine's inline path; deployed words are called directly.
    function _copy(
        IEngine engine,
        bytes32 battleKey,
        uint256 attackerPlayerIndex,
        uint256 attackerMonIndex,
        uint256 targetBits,
        uint256 activesPacked,
        uint256 word,
        uint256 rng
    ) internal {
        if (word == 0) {
            return;
        }
        if (MoveSlotLib.isInline(word)) {
            MoveMeta memory meta =
                MoveSlotLib.decodeMeta(word, engine, battleKey, attackerPlayerIndex, attackerMonIndex);
            engine.dispatchStandardAttack(
                attackerPlayerIndex,
                attackerMonIndex,
                targetBits,
                meta.basePower,
                DEFAULT_ACCURACY,
                DEFAULT_VOL,
                meta.moveType,
                meta.moveClass,
                DEFAULT_CRIT_RATE,
                MoveSlotLib.inlineEffectAccuracy(word),
                IEffect(address(uint160(word))),
                rng
            );
            return;
        }
        address target = address(uint160(word));
        if (target == address(this)) {
            return; // never copy itself
        }
        // Moves that pick a teammate pick the attacker itself, so a copied pivot can't switch it out.
        IMoveSet(target)
            .move(
                engine,
                battleKey,
                attackerPlayerIndex,
                attackerMonIndex,
                targetBits,
                activesPacked,
                uint16(attackerMonIndex),
                rng
            );
    }

    function stamina(IEngine, bytes32, uint256, uint256) public pure returns (uint32) {
        return 2;
    }

    function priority(IEngine, bytes32, uint256) public pure returns (uint32) {
        return DEFAULT_PRIORITY;
    }

    function moveType(IEngine, bytes32) public pure returns (Type) {
        return Type.Cosmic;
    }

    function moveClass(IEngine, bytes32) public pure returns (MoveClass) {
        return MoveClass.Special;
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
            // Real damage is conditional on the fed move, so no this-turn power is advertised.
            basePower: 0
        });
    }
}
