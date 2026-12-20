// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {NO_SLOT} from "../../src/Constants.sol";
import {MonStateIndexName, MoveClass, StatBoostFlag, StatBoostType, Type} from "../../src/Enums.sol";
import {IEngine} from "../../src/IEngine.sol";
import {StatBoostToApply} from "../../src/Structs.sol";
import {BasicEffect} from "../../src/effects/BasicEffect.sol";
import {IEffect} from "../../src/effects/IEffect.sol";
import {TargetLib} from "../../src/lib/TargetLib.sol";

import {MockMove} from "./MockMove.sol";

function boostOne(MonStateIndexName stat, uint8 percent, bool up) pure returns (StatBoostToApply[] memory boosts) {
    boosts = new StatBoostToApply[](1);
    boosts[0] = StatBoostToApply({
        stat: stat, boostPercent: percent, boostType: up ? StatBoostType.Multiply : StatBoostType.Divide
    });
}

/// @dev Does something small and rng-free at every lifecycle step its bitmap names, and leaves after LIFE
///      steps. As a global effect it only counts, except for hurting whoever enters.
abstract contract ChaosEffect is BasicEffect {
    uint256 constant LIFE = 9;

    function _tick(bytes32 data) private pure returns (bytes32, bool) {
        uint256 age = uint256(data) + 1;
        return (bytes32(age), age >= LIFE);
    }

    function onRoundStart(IEngine engine, bytes32, uint256, bytes32 data, uint256 side, uint256 mon, uint256)
        external
        override
        returns (bytes32, bool)
    {
        if (side < 2) {
            engine.addStatBoost(side, mon, boostOne(MonStateIndexName.Defense, 10, true), StatBoostFlag.Temp);
        }
        return _tick(data);
    }

    function onRoundEnd(IEngine engine, bytes32, uint256, bytes32 data, uint256 side, uint256 mon, uint256)
        external
        override
        returns (bytes32, bool)
    {
        if (side < 2) {
            engine.dealDamage(side, mon, 3);
        }
        return _tick(data);
    }

    function onMonSwitchIn(IEngine engine, bytes32, uint256, bytes32 data, uint256 side, uint256 mon, uint256)
        external
        override
        returns (bytes32, bool)
    {
        engine.dealDamage(side, mon, 2);
        // Never leaves here: which of two simultaneous replacements enters first is a matter of slot order.
        (data,) = _tick(data);
        return (data, false);
    }

    function onMonSwitchOut(IEngine engine, bytes32, uint256, bytes32 data, uint256 side, uint256 mon, uint256)
        external
        override
        returns (bytes32, bool)
    {
        engine.addStatBoost(side, mon, boostOne(MonStateIndexName.Attack, 25, true), StatBoostFlag.Perm);
        return _tick(data);
    }

    function onPreDamage(IEngine engine, bytes32, uint256, bytes32 data, uint256, uint256, uint256 hookContext, uint256)
        external
        override
        returns (bytes32, bool)
    {
        int32 damage = TargetLib.hookPreDamage(hookContext);
        if (damage > 1) {
            engine.setPreDamage(damage - 1);
        }
        return _tick(data);
    }

    function onAfterDamage(
        IEngine engine,
        bytes32,
        uint256,
        bytes32 data,
        uint256 side,
        uint256 mon,
        uint256,
        int32,
        uint256
    ) external override returns (bytes32, bool) {
        engine.addStatBoost(side, mon, boostOne(MonStateIndexName.SpecialDefense, 10, true), StatBoostFlag.Perm);
        return _tick(data);
    }

    function onAfterMove(IEngine engine, bytes32, uint256, bytes32 data, uint256 side, uint256 mon, uint256)
        external
        override
        returns (bytes32, bool)
    {
        if (side < 2) {
            engine.dealDamage(side, mon, 1);
        }
        return _tick(data);
    }

    function onUpdateMonState(
        IEngine,
        bytes32,
        uint256,
        bytes32 data,
        uint256,
        uint256,
        uint256,
        MonStateIndexName,
        int32
    ) external pure override returns (bytes32, bool) {
        return _tick(data);
    }
}

/// @dev Every step but OnApply and OnRemove.
contract ChaosEverything is ChaosEffect {
    function getStepsBitmap() external pure override returns (uint32) {
        return 0x0200_83F6;
    }
}

/// @dev RoundStart, RoundEnd, AfterMove.
contract ChaosRounds is ChaosEffect {
    function getStepsBitmap() external pure override returns (uint32) {
        return 0x8086;
    }
}

/// @dev OnMonSwitchIn, OnMonSwitchOut, and shouldApply is asked.
contract ChaosSwitches is ChaosEffect {
    function getStepsBitmap() external pure override returns (uint32) {
        return 0x0030;
    }
}

/// @dev PreDamage, AfterDamage.
contract ChaosDamage is ChaosEffect {
    function getStepsBitmap() external pure override returns (uint32) {
        return 0x0200_8240;
    }
}

/// @dev One move that can do most things a move can ask of the Engine, without reading the rng. The
///      12-bit payload picks what: [op 4 | arg 8].
contract ChaosMove is MockMove {
    uint256 public constant OPS = 14;
    IEffect[] public effects;
    IEffect[] public statuses;

    constructor(IEffect[] memory effects_, IEffect[] memory statuses_, uint32 stamina_, uint32 priority_)
        MockMove(Type.Fire, MoveClass.Physical, stamina_, priority_)
    {
        effects = effects_;
        statuses = statuses_;
    }

    function move(
        IEngine engine,
        bytes32,
        uint256 side,
        uint256 mon,
        uint256 targetBits,
        uint256 activesPacked,
        uint16 payload,
        uint256
    ) external {
        uint256 slot = TargetLib.lowestSlot(targetBits);
        if (slot == NO_SLOT) {
            return;
        }
        uint256 tSide = TargetLib.sideOf(slot);
        uint256 tMon = TargetLib.activeAt(activesPacked, slot);
        uint256 arg = payload & 0xFF;
        uint256 op = (payload >> 8) % OPS;
        StatBoostFlag flag = arg & 1 == 0 ? StatBoostFlag.Temp : StatBoostFlag.Perm;
        // Speed and the four combat stats, as MonStateIndexName orders them.
        MonStateIndexName stat = MonStateIndexName(uint256(MonStateIndexName.Speed) + (arg >> 2) % 5);

        if (op == 0 || op == 1) {
            engine.dealDamage(tSide, tMon, int32(uint32(10 + arg % 40)));
        } else if (op == 2) {
            engine.dealDamage(side ^ 1, arg % 3, int32(uint32(5 + arg % 20))); // Benched or not
        } else if (op == 3) {
            engine.addStatBoost(side, mon, boostOne(stat, uint8(10 + arg % 30), arg & 2 == 0), flag);
        } else if (op == 4) {
            engine.addStatBoost(tSide, tMon, boostOne(stat, uint8(10 + arg % 30), arg & 2 == 0), flag);
        } else if (op == 5) {
            engine.addEffect(tSide, tMon, effects[arg % effects.length], 0);
        } else if (op == 6) {
            engine.addEffect(side, mon, effects[arg % effects.length], 0);
        } else if (op == 7) {
            engine.addEffect(2, 0, effects[arg % effects.length], 0);
        } else if (op == 8) {
            engine.addEffect(tSide, tMon, statuses[arg % statuses.length], 0);
        } else if (op == 9) {
            engine.switchActiveMonForSlot(tSide, slot & 1, arg % 4); // Lane 3 is past a team of three
        } else if (op == 10) {
            engine.updateMonState(tSide, tMon, MonStateIndexName.ShouldSkipTurn, 1);
        } else if (op == 11) {
            engine.clearMonStatus(tSide, tMon, 0);
        } else if (op == 12) {
            if (arg & 2 == 0) {
                engine.removeStatBoost(tSide, tMon, flag);
            } else {
                engine.clearAllStatBoosts(tSide, tMon);
            }
        } else {
            engine.updateMonState(side, mon, MonStateIndexName.Stamina, 1);
        }
    }
}
