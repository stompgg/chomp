// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import "../../src/Constants.sol";

import {IEngine} from "../../src/IEngine.sol";
import {BasicEffect} from "../../src/effects/BasicEffect.sol";
import {IEffect} from "../../src/effects/IEffect.sol";
import {TargetLib} from "../../src/lib/TargetLib.sol";
import {OrderLog, OrderProbeMove} from "./OrderProbeMove.sol";

/// OnComputeOrder mock: every non-exempt action on SIDE gets +1 priority.
contract SidePriorityEffect is BasicEffect {
    uint256 immutable SIDE;

    constructor(uint256 side) {
        SIDE = side;
    }

    function getStepsBitmap() external pure override returns (uint32) {
        return ORDER_HOOK_REQUEST | ALWAYS_APPLIES_BIT;
    }

    function onComputeOrder(IEngine, bytes32, bytes32, uint256, uint256, uint256, uint256 order)
        external
        view
        override
        returns (uint256)
    {
        for (uint256 s = SIDE << 1; s < (SIDE << 1) + 2; ++s) {
            if (!TargetLib.orderExempt(order, s)) {
                order = TargetLib.withOrderPriority(order, s, TargetLib.orderPriority(order, s) + 1);
            }
        }
        return order;
    }
}

/// Installs EFFECT: globally, or on the acting mon.
contract InstallEffectMove is OrderProbeMove {
    IEffect immutable EFFECT;
    bool immutable GLOBAL;

    constructor(IEffect effect, bool global) OrderProbeMove(DEFAULT_PRIORITY, OrderLog(address(0))) {
        EFFECT = effect;
        GLOBAL = global;
    }

    function move(
        IEngine engine,
        bytes32,
        uint256 attackerPlayerIndex,
        uint256 attackerMonIndex,
        uint256,
        uint256,
        uint16,
        uint256
    ) external override {
        if (GLOBAL) {
            engine.addEffect(2, 2, EFFECT, bytes32(0));
        } else {
            engine.addEffect(attackerPlayerIndex, attackerMonIndex, EFFECT, bytes32(0));
        }
    }
}
