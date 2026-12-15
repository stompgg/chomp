// SPDX-License-Identifier: AGPL-3.0

pragma solidity ^0.8.0;

import {DEFAULT_PRIORITY} from "../../Constants.sol";
import {MoveClass, Type} from "../../Enums.sol";
import {IEngine} from "../../IEngine.sol";
import {BasicEffect} from "../../effects/BasicEffect.sol";
import {IEffect} from "../../effects/IEffect.sol";
import {Adaptor} from "../../mons/nirvamma/Adaptor.sol";
import {CandidateMove} from "../CandidateMove.sol";

/// Math Self, 1 stamina. Resets Adaptor so it adapts to the next damage source anew, and heals 1/4
/// of max HP. Once per switch-in (a marker effect cleared on switch-out).
contract RecalibratePlus is CandidateMove, BasicEffect {
    int32 public constant HEAL_DENOM = 4;

    Adaptor immutable ADAPTOR;

    constructor(Adaptor _ADAPTOR) CandidateMove(Type.Math, MoveClass.Self, DEFAULT_PRIORITY, 1, 0) {
        ADAPTOR = _ADAPTOR;
    }

    function move(
        IEngine engine,
        bytes32 battleKey,
        uint256 attackerPlayerIndex,
        uint256 attackerMonIndex,
        uint256,
        uint256,
        uint16,
        uint256
    ) external {
        (bool used,,) = engine.getEffectData(battleKey, attackerPlayerIndex, attackerMonIndex, address(this));
        if (used) return;
        engine.addEffect(attackerPlayerIndex, attackerMonIndex, IEffect(address(this)), bytes32(0));
        (bool exists, uint256 idx,) = engine.getEffectData(battleKey, attackerPlayerIndex, attackerMonIndex, address(ADAPTOR));
        if (exists) {
            engine.editEffect(attackerPlayerIndex, idx, bytes32(0));
        }
        _heal(engine, battleKey, attackerPlayerIndex, attackerMonIndex, _maxHp(engine, battleKey, attackerPlayerIndex, attackerMonIndex) / HEAL_DENOM);
    }

    // ALWAYS_APPLIES | OnMonSwitchOut: the marker lasts until Nirvamma leaves.
    function getStepsBitmap() external pure override returns (uint32) {
        return 0x00008020;
    }

    function onMonSwitchOut(IEngine, bytes32, uint256, bytes32 extraData, uint256, uint256, uint256)
        external
        pure
        override
        returns (bytes32, bool)
    {
        return (extraData, true);
    }
}
