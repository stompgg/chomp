// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import "../Enums.sol";
import "../IEngine.sol";
import "../Structs.sol";

abstract contract BasicEffect is IEffect {
    // Each subclass returns static metadata: lifecycle steps in the low uint16 and optional
    // fresh-context step requests in the high uint16 (see IEffect).
    function getStepsBitmap() external pure virtual returns (uint32);

    // Whether or not to add the effect if the step condition is met
    function shouldApply(IEngine, bytes32, bytes32, uint256, uint256) external virtual returns (bool) {
        return true;
    }

    // Lifecycle hooks during normal battle flow
    // p0ActiveMonIndex and p1ActiveMonIndex are passed to avoid external calls back to Engine
    function onRoundStart(IEngine, bytes32, uint256, bytes32 extraData, uint256, uint256, uint256)
        external
        virtual
        returns (bytes32 updatedExtraData, bool removeAfterRun)
    {
        return (extraData, false);
    }

    function onRoundEnd(IEngine, bytes32, uint256, bytes32 extraData, uint256, uint256, uint256)
        external
        virtual
        returns (bytes32 updatedExtraData, bool removeAfterRun)
    {
        return (extraData, false);
    }

    // NOTE: ONLY RUN ON GLOBAL EFFECTS (mons have their Ability as their own hook to apply an effect on switch in)
    function onMonSwitchIn(IEngine, bytes32, uint256, bytes32 extraData, uint256, uint256, uint256)
        external
        virtual
        returns (bytes32 updatedExtraData, bool removeAfterRun)
    {
        return (extraData, false);
    }

    // NOTE: CURRENTLY ONLY RUN LOCALLY ON MONS (global effects do not have this hook)
    function onMonSwitchOut(IEngine, bytes32, uint256, bytes32 extraData, uint256, uint256, uint256)
        external
        virtual
        returns (bytes32 updatedExtraData, bool removeAfterRun)
    {
        return (extraData, false);
    }

    // NOTE: CURRENTLY ONLY RUN LOCALLY ON MONS (global effects do not have this hook)
    function onAfterDamage(IEngine, bytes32, uint256, bytes32 extraData, uint256, uint256, uint256, int32, uint256)
        external
        virtual
        returns (bytes32 updatedExtraData, bool removeAfterRun)
    {
        return (extraData, false);
    }

    // NOTE: CURRENTLY ONLY RUN LOCALLY ON MONS (global effects do not have this hook)
    function onPreDamage(IEngine, bytes32, uint256, bytes32 extraData, uint256, uint256, uint256, uint256)
        external
        virtual
        returns (bytes32 updatedExtraData, bool removeAfterRun)
    {
        return (extraData, false);
    }

    function onAfterMove(IEngine, bytes32, uint256, bytes32 extraData, uint256, uint256, uint256)
        external
        virtual
        returns (bytes32 updatedExtraData, bool removeAfterRun)
    {
        return (extraData, false);
    }

    // NOTE: CURRENTLY ONLY RUN LOCALLY ON MONS (global effects do not have this hook)
    // WARNING: Avoid chaining this effect to prevent recursive calls
    function onUpdateMonState(
        IEngine,
        bytes32,
        uint256,
        bytes32 extraData,
        uint256,
        uint256,
        uint256,
        MonStateIndexName,
        int32
    ) external virtual returns (bytes32 updatedExtraData, bool removeAfterRun) {
        return (extraData, false);
    }

    // Lifecycle hooks when being applied or removed
    function onApply(IEngine, bytes32, uint256, bytes32, uint256, uint256, uint256)
        external
        virtual
        returns (bytes32 updatedExtraData, bool removeAfterRun)
    {
        return (updatedExtraData, removeAfterRun);
    }

    function onRemove(IEngine, bytes32, bytes32, uint256, uint256, uint256) external virtual {}

    function onComputeOrder(IEngine, bytes32, bytes32, uint256, uint256, uint256, uint256 order)
        external
        view
        virtual
        returns (uint256)
    {
        return order;
    }
}
