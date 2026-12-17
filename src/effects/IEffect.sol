// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import "../Enums.sol";
import "../IEngine.sol";
import "../Structs.sol";

interface IEffect {
    // Returns static metadata: lifecycle steps in bits 0-15 and requested fresh-context steps in
    // bits 16-31. Storage collapses any nonzero context half to one capability bit; opted-in effects
    // receive all context types supported for the hook currently running. Lifecycle layout:
    // OnApply=0x01, RoundStart=0x02, RoundEnd=0x04,
    // OnRemove=0x08, OnMonSwitchIn=0x10, OnMonSwitchOut=0x20, AfterDamage=0x40,
    // AfterMove=0x80, OnUpdateMonState=0x100, PreDamage=0x200. OnComputeOrder has no low bit and is
    // subscribed by its context request alone (ORDER_HOOK_REQUEST = 0x0400_0000). Legacy deployed
    // effects returning only the low uint16 remain EVM-compatible and simply request no fresh context.
    function getStepsBitmap() external view returns (uint32);

    // Whether or not to add the effect if some condition is met
    function shouldApply(IEngine engine, bytes32 battleKey, bytes32 extraData, uint256 targetIndex, uint256 monIndex)
        external
        returns (bool);

    // Lifecycle hooks during normal battle flow.
    // `activesPacked` carries every slot's active roster index in its low 32 bits (one 8-bit lane
    // per absolute slot, EMPTY_ACTIVE_LANE = no mon there). Opted-in AfterMove hooks also receive
    // fresh 24-bit move lanes at bits 32..127 and the acted-slot mask at bits 128..131. Opted-in
    // OnApply hooks receive target max HP at bits 32..63. RoundEnd hooks receive fresh 4-bit status
    // lanes at bits 132..195. Opted-in AfterDamage hooks receive the target KO bit at bit 32.
    // Opted-in OnUpdateMonState hooks receive target max HP at bits 32..63 and normalized signed HP
    // delta at bits 64..95. Context layouts are hook-specific; existing effects remain compatible
    // and opt-in readers decode the high context via TargetLib.
    function onRoundStart(
        IEngine engine,
        bytes32 battleKey,
        uint256 rng,
        bytes32 extraData,
        uint256 targetIndex,
        uint256 monIndex,
        uint256 activesPacked
    ) external returns (bytes32 updatedExtraData, bool removeAfterRun);

    function onRoundEnd(
        IEngine engine,
        bytes32 battleKey,
        uint256 rng,
        bytes32 extraData,
        uint256 targetIndex,
        uint256 monIndex,
        uint256 activesPacked
    ) external returns (bytes32 updatedExtraData, bool removeAfterRun);

    function onMonSwitchIn(
        IEngine engine,
        bytes32 battleKey,
        uint256 rng,
        bytes32 extraData,
        uint256 targetIndex,
        uint256 monIndex,
        uint256 activesPacked
    ) external returns (bytes32 updatedExtraData, bool removeAfterRun);

    function onMonSwitchOut(
        IEngine engine,
        bytes32 battleKey,
        uint256 rng,
        bytes32 extraData,
        uint256 targetIndex,
        uint256 monIndex,
        uint256 activesPacked
    ) external returns (bytes32 updatedExtraData, bool removeAfterRun);

    // NOTE: CURRENTLY ONLY RUN LOCALLY ON MONS (global effects do not have this hook)
    // `source` is the originator of the damage (low 160 bits = address for external dealDamage
    // callers; full uint256 = packed move slot for the inline-StandardAttack path — detect with
    // `source >> 160 != 0`). `damage` is the final post-PreDamage value actually applied.
    function onAfterDamage(
        IEngine engine,
        bytes32 battleKey,
        uint256 rng,
        bytes32 extraData,
        uint256 targetIndex,
        uint256 monIndex,
        uint256 activesPacked,
        int32 damage,
        uint256 source
    ) external returns (bytes32 updatedExtraData, bool removeAfterRun);

    // NOTE: CURRENTLY ONLY RUN LOCALLY ON MONS (global effects do not have this hook)
    // Runs before damage is applied; effects can mutate the in-flight damage by calling
    // `engine.setPreDamage(int32)`. Effects read the fresh current running damage via
    // `TargetLib.hookPreDamage(activesPacked)`, which requires opting into PreDamage context.
    // Multiple subscribed effects compose sequentially in effect-array order, each observing
    // the post-mutation value from prior effects.
    function onPreDamage(
        IEngine engine,
        bytes32 battleKey,
        uint256 rng,
        bytes32 extraData,
        uint256 targetIndex,
        uint256 monIndex,
        uint256 activesPacked,
        uint256 source
    ) external returns (bytes32 updatedExtraData, bool removeAfterRun);

    // Subscribe with ORDER_HOOK_REQUEST. Runs once per full turn when the Engine fixes the turn order
    // (singles: before the first move; 2-slot: when priorities lock), on global effects in list order,
    // then on the actives' mon-local effects in absolute-slot order, each receiving the previous
    // output. `order` holds one 64-bit lane per absolute slot, read and written via TargetLib.order*:
    // speed bits 0-31 (read-only), priority bits 32-47, slower-first bit 48, exempt bit 49 (switch,
    // empty slot or switch-tier action: the Engine ignores outputs there). Priorities stay below
    // SWITCH_PRIORITY. Read-only (STATICCALL): state changes belong in the other hooks.
    function onComputeOrder(
        IEngine engine,
        bytes32 battleKey,
        bytes32 extraData,
        uint256 targetIndex,
        uint256 monIndex,
        uint256 activesPacked,
        uint256 order
    ) external view returns (uint256);

    function onAfterMove(
        IEngine engine,
        bytes32 battleKey,
        uint256 rng,
        bytes32 extraData,
        uint256 targetIndex,
        uint256 monIndex,
        uint256 activesPacked
    ) external returns (bytes32 updatedExtraData, bool removeAfterRun);

    // NOTE: CURRENTLY ONLY RUN LOCALLY ON MONS (global effects do not have this hook)
    // WARNING: Avoid chaining this effect to prevent recursive calls
    // (e.g., an effect that mutates state triggering another effect that mutates state)
    function onUpdateMonState(
        IEngine engine,
        bytes32 battleKey,
        uint256 rng,
        bytes32 extraData,
        uint256 targetIndex,
        uint256 monIndex,
        uint256 activesPacked,
        MonStateIndexName stateVarIndex,
        int32 valueToAdd
    ) external returns (bytes32 updatedExtraData, bool removeAfterRun);

    // Lifecycle hooks when being applied or removed
    function onApply(
        IEngine engine,
        bytes32 battleKey,
        uint256 rng,
        bytes32 extraData,
        uint256 targetIndex,
        uint256 monIndex,
        uint256 activesPacked
    ) external returns (bytes32 updatedExtraData, bool removeAfterRun);

    function onRemove(
        IEngine engine,
        bytes32 battleKey,
        bytes32 extraData,
        uint256 targetIndex,
        uint256 monIndex,
        uint256 activesPacked
    ) external;
}
