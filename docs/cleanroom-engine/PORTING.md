# Porting a mon to the clean-room engine

How to re-express a legacy mon (`src/mons/<mon>/`) as a clean-room kit and prove it equivalent.
The kernel is `src/cleanroom/SinglesKernel.sol`; read `FrameLib.sol`, `Cmd.sol` and
`kits/KitBase.sol` first, then an existing kit (`EmbursaKit`, `InutiaKit`, `StatusKit`).

## The model in one page

- **A kit is one contract per mon** holding its moves, ability and private effects behind a local-id
  dispatcher (`_resolve(c)`). The kernel reaches it only by STATICCALL. Calldata is the CALL word
  followed by the 69-word (2208-byte) frame (and, for OnComputeOrder, one extra word; layouts in
  `FrameLib`). A kit is a **pure function
  of the frame**: it never calls the engine and never reads storage. It returns a header and up to
  seven commands.
- **Ids.** Kit id = mon id + 1 (`RosterData.kitOf`). Moves take local ids 1..n in `moves.csv` order.
  The ability takes n + 1, and private effects and markers take n + 2 onward. The constants are
  generated in `src/cleanroom/RosterData.sol`; private ids go in `kits/KitIds.sol`. Mechanic id =
  kit << 6 | local.
- **Records.** `RosterData.pool(monId)` holds every move's record, generated from the CSV:
  - kind 0 is an in-lane attack (moves with a `.json`; no kit code);
  - kind 1 is a kit mechanic;
  - priority 7 is dynamic (the kit answers `HOOK_MOVE_ORDER` with `_setInflight(priority)`);
  - stamina 7 is dynamic (the kit answers `HOOK_MOVE_STAMINA` with `_setInflight(cost)`).

  A kit reads its own tunables from `Cmd.callRecord(c)`: power, accuracy, effect chance, type,
  class.
- **Abilities.** A legacy inline singleton ability (registry word tagged `1 << 248`) becomes a
  kind-0 ability record: the kernel registers the instance itself, with the legacy steps, and never
  calls `activateOnSwitch`. Any other ability is kind 1: the kernel calls `HOOK_ABILITY` on
  switch-in.
- **Lanes and targets.**
  - lane = side * 4 + mon;
  - effect targets: 0-7 a mon lane, 16 global, 17 + side a side marker;
  - absolute slot = side * 2 (singles);
  - the implied target is `_oppSlot(self)` and the opposing active is `_oppLane(self)`.
- **Effect instances.** id 16 | steps 12 | target 5 | data 30. Each target holds up to 12 instances
  (one legacy per-mon list each; side markers share the global bucket).
  - Data is 30 bits. Legacy code that stores wide words must pack them: drop what the frame already
  has (max HP, addresses).
  - **Markers** are instances with steps 0, never invoked. Use them for every legacy
    `setGlobalKV`/`getGlobalKV`. A per-mon key becomes a lane marker; a per-side key a side marker;
    a per-battle key a global marker. Read them with `_findEffect(id, target)`. Write them with
    `Cmd.effectUpsert` (set), `effectRemove` (zero) or `effectEdit`.
  - Legacy KV reads of a key never written return 0; a missing marker is the same.
- **Hooks.** `Cmd.callHook(c)`:
  - `HOOK_MOVE` (payload = the move's 12-bit extraData);
  - `HOOK_ABILITY`;
  - `HOOK_MOVE_ORDER`;
  - `HOOK_MOVE_STAMINA`;
  - `HOOK_STEP_BASE + step` for effect steps (`Cmd.STEP_*`).

  `Cmd.callSelfLane(c)` is the effect's owner lane (local effects), or the subject mon for global
  effects (the switching mon at switch-in/out, the acting side's active at AfterMove; 15 = none
  for round-level global passes). `Cmd.callData(c)` is the instance data. `Cmd.callPrior(c)` (int32)
  carries:
  - the damage dealt, for AfterDamage;
  - the in-flight damage, for PreDamage;
  - the value added, for OnUpdateMonState (whose payload is the state-variable id, legacy
    `MonStateIndexName`);
  - the last ATTACK's damage, for a Move continuation.

  `Cmd.callSource(c)` is the damage source of a PreDamage / AfterDamage hook (legacy `source`): an
  in-lane move's record, or `Cmd.mechanicSource(id)` of the mechanic whose ATTACK or DAMAGE dealt it
  (built-in Burn and Frostbite use their status id). It keeps legacy identity (one per move contract,
  one per inline move word) as long as each legacy contract maps to one mechanic id.
- **Return header.**
  - `_setData(o, d)` writes new instance data;
  - `_removeSelf(o)` removes the instance (on OnApply: refuse to apply, which is the legacy
    `shouldApply` false);
  - `_setInflight(o, v)` sets the PreDamage value, priority or stamina;
  - `_setContinuation(o, k)` makes the kernel apply the commands, then call the same hook again
    with continuation k and the prior result (the last ATTACK's damage). Use it when legacy code
    reads the result of its own attack, or reads state after a write that can fire other hooks (Hard
    Reset reads HP after its stamina change, which Dreamcatcher may have healed). It works for
    `HOOK_MOVE` and for effect step hooks; an effect's data and removal come from the last header.
    Use one whenever legacy code reads state after one of its own writes could have changed it (a
    stamina gain fires Somniphobia's punisher, a heal fires Dreamcatcher): a value computed from the
    frame before the write is stale. Hard Reset (Nirvamma kit) is the model;
  - `_returnWord(o, w)` returns the transformed order word, for OnComputeOrder.
- **Commands** (`Cmd.*`). Each fires the hooks the legacy call fired:
  - `attack`: legacy `dispatchStandardAttack` / `dispatchCustomAttack`. Explicit attacker lane and
    target slot; effect id + chance for a status rider. The kernel hashes the damage rolls as
    `keccak(abi.encode(rng, attackerSide))`. When legacy's damage hash differs (it passes its own rng:
    Bubble Bop's second hit, Preemptive Shock; Storm's per-slot `keccak(keccak(rng, side), slot)`;
    a hash with no attacker mix, `keccak(abi.encode(rng))`), compute that hash in the kit and wrap
    the command in `Cmd.withRolls(cmd, hash)`; a pre-rolled attack carries no effect rider. OR in
    `Cmd.ATTACK_TARGET_LANE` and pass a lane as the target to hit a benched mon or the attacker
    itself (Sneak Attack, Rock Pull's self-hit): the kernel's damage formula and stat fold apply,
    so never re-implement them in a kit.
  - `damage`: `dealDamage`.
  - `hpDelta`, `stamina`, `setSkip`, `setKo`: `updateMonState` for Hp / Stamina / ShouldSkipTurn /
    IsKnockedOut.
  - `boostAdd`, `boostRemove`, `boostClear`: `addStatBoost`, `removeStatBoost`,
    `clearAllStatBoosts`. Sources are keyed by the issuing mechanic id, so the move and the effect
    that legacy implemented as one contract must share one id.
  - `effectAdd`, `effectUpsert`, `effectRemove`, `effectEdit`: `addEffect`, `editEffect`,
    `removeEffect`. A status is `effectAdd(Cmd.BURN..BLESSED, 0, lane, 0)`; exclusivity and
    escalation are the kernel's.
  - `statusClear(lane, class)`: `clearMonStatus`. The kit decides from the frame whether it
    succeeds, because the status nibble is in CORE.
  - `switchMon`: `switchActiveMonForSlot`.
  - `setMoveSlot`: `setMoveForSlot`.
- **Reading state.**
  - `_lane(l)` gives HP delta (`FrameLib.hpDeltaOf`, signed; overheal is positive), stamina, status
    class, KO and skip.
  - `_staticS(l)` gives base stats, types, max HP and mon id. The PvP shell loads STATIC words
    lazily: both of a mon's words when it is active or switches in, and its STATIC_S word whenever
    its effect bucket loads. A bucket loads when the mon takes damage, is the subject of an
    OnUpdateMonState pass (the changed mon, possibly benched) or gets an effect. A word that is not
    loaded reads as 0 (max HP 0, base stamina 0), with no error. If a move or ability reads a party
    member other than these (benched STATIC_S words), add it to `CAP_ALL_STATICS` in
    `processing/cleanroom/generateRoster.py`: the PvP shell then loads every STATIC_S word (not
    STATIC_M) before the call.
  - The submitted moves are `_moveLimb(slot)` (index 8 | extraData 16; 125 switch, 126 rest); the
    acted-this-turn bits are at `FrameLib.ACTED_BIT`.
  - Turn id, flag and winner are in CORE; effective stats in EFFSTAT; the rng in RNG (0 on a
    forced-switch turn).
- **Rng parity.** Copy every legacy hash input byte for byte. `abi.encode` with a string literal is
  dynamic (offset, length, padded bytes); see the Carrot Harvest kit. Where legacy hashes
  `address(this)`, give the kit an immutable `RNG_DOMAIN` set in tests to the legacy contract's
  address (see `EmbursaKit`, and pass it in `CleanroomReplayBase._setUpCleanroom`).

## Doubles (2-slot)

`TwoSlotKernel` drives doubles turns over the same applier, effects and damage code. A kit serves
both modes; put 2-slot behaviour behind `_twoSlot()` where singles semantics differ.

- **Lanes and slots.** 4 mons per side (lane = side * 4 + mon), absolute slot = side * 2 + slot index.
  Legacy doubles starts with mon 0 in each side's slot 0 and slot 1 empty. `_activeAt(slot)` is a
  slot's mon (`EMPTY_SLOT` when vacant; singles keeps its slot-1 lanes `EMPTY_SLOT` for good, so a
  slot-1 read needs no `_twoSlot()` guard). A kit's own slot is `_slotOfMon(side, mon)`: use it for
  `Cmd.switchMon(side, slot & 1, mon)`, `Cmd.setMoveSlot(slot, ...)`, `_moveLimb(slot)` and the
  slot's EFFSTAT half (`W_EFFSTAT + side`, shifted by `(slot & 1) << 7`). Never assume slot 0 or
  `_active(side)`.
- **Targets.** A move's CALL word carries its chosen `targetBits`. `_oppSlot` / `_oppLane` in a move
  hook return the lowest chosen slot (it may be an ally or the caster itself), else `NO_SLOT` /
  `NO_LANE` (legacy `TargetLib.lowestSlot`). In ability and effect hooks they apply legacy
  `mirrorOpposingSlot`. Never put `NO_LANE` into a command: legacy moves that resolve a defender
  return early on `NO_SLOT` (`if (targetSlot == NO_SLOT) return;`), before any other write (Q5 and
  Honey Bribe keep the Heat Beacon, Mega Star Blast keeps Overclock). An ATTACK to slot `NO_SLOT`
  is a miss, matching `dispatchStandardAttack` with no target bits. Legacy code that names a slot
  directly is copied as is (Preemptive Shock always hits `impliedSinglesTargetBits`, the opposing
  slot 0).
- **Every opposing / own active.** Legacy 2-slot code often loops both slots: Somniphobia tags both
  opposing actives, Overclock boosts and unboosts the summoner's partner, Storm's
  `dispatchCustomAttackMulti` sweeps all four slots, Rock Pull's priority checks both opposing
  slots, Alchemize checks both opposing decisions and skips both own actives, and the
  `findRandomNonKOed` callers (Pistol Squat, Preordain, Hard Reset) exclude the target slot's
  partner and switch that slot.
- **Self-targets.** A move may target its own slot, so legacy reads that follow a write to the
  caster see it (Honey Bribe heals the target after the self heal).
- **Pass actives.** Legacy builds one actives word per effect pass, so a hook's slot of its subject
  is fixed for the pass even after an earlier hook switched that mon out. 2-slot effect hooks get
  that slot as `Cmd.callSelfSlot(c)` (the subject's slot when the pass began; side * 2 when the
  subject was benched, and always in singles).
- **Rng.** Odd slots run their move and its commands on `keccak(rng, slot, "SLOT_ACTION")`; effect
  hooks and abilities fired during the action see the turn rng (legacy `tempRNG`).
- **Pipelines.** PreDamage, AfterDamage and OnUpdateMonState run on the changed mon's own list, so
  `callSelfLane` is that mon.
- **Scheduler caches.** As legacy, the action scheduler reads each slot's speed at the first pick
  and re-reads only slots whose active's speed changed since (a switch alone keeps the old value),
  and a slot effect pass rescans its candidates, speeds and listeners only after a switch, a KO or
  an active's speed change. The kernel tracks both in TMP.

Prove a kit in doubles with:

```bash
CLEANROOM_DIFF_FOCUS=<monId+1> FOUNDRY_PROFILE=fast forge test --match-path test/cleanroom/CleanroomDoublesDifferential.t.sol --fuzz-runs 500
```

`CLEANROOM_DIFF_LOG=true` with `-vv` prints each turn's per-slot active, move, extra and record and
both engines' HP, stamina, status and stat deltas after it.

## Representational limits

The frame is narrower than legacy storage in a few places. These are the known non-equivalences.
Each one is out of reach of normal play, and none is worth widening a CORE lane for:

- **HP delta: 15 signed bits** (`FrameLib.HP_MIN` / `HP_MAX`, -16384..16383). Max HP fits in 12
  bits, so only a KO'd mon's overkill leaves the lane: one hit over about 16,000 (legacy caps a hit
  at int32 max). The lane saturates at HP_MIN, and later HP changes to that KO'd mon (Dreamcatcher's
  heal on a stamina gain, a heal cap) apply from HP_MIN, not from the true value. Revives (Rise From
  The Grave sets HP to 1) and heal caps are relative to the current value, so they reach the same
  result. The difference shows only in a KO'd mon's stored HP. There is one exception: a mechanic
  that reads a KO'd mon's absolute HP (Equilibrium against an opposing active KO'd earlier in the
  same turn) after a hit of more than 16,000. The differential exempts a KO'd lane's HP once legacy
  leaves the range, until a revive. A lane that dips past HP_MIN and comes back within one turn is
  not exempted; that needs a hit that lands within one heal of the edge.
- **Effective stats: 24 bits per stat** (`FrameLib.EFFSTAT_BITS`; legacy clamps a boosted stat at
  int32 max). Five stats take 120 bits, so the two slots of a side still share one EFFSTAT word. The
  lane was 16 bits, which 15 Deadlifts saturated (attack 212 times 1.5^15). At 24 bits it takes 28
  (`test_deadliftStacking`). 32-bit lanes (160 bits per slot) would not fit two slots per word.
- **Stamina: 4 bits per lane**, clamped to 0..15. Legacy keeps a signed 32-bit delta. To pass 15, a
  mon has to bank about ten stamina over its base (base stamina is 5). Regen, rest and Hard Reset
  stop at base. The uncapped sources are small and random: Carrot Harvest (+1 on half of Sofabbi's
  round ends), Vital Siphon's steal, Alchemize (benched mates, past base only once all of them are
  at base), Gilded Recovery and Post Workout (+1 with a status clear). And every move spends stamina.
  CORE has no spare bits (eight 24-bit lanes plus turn, elapsed, flag, winner and boost count fill
  all four limbs), so a wider lane means a new frame word and a second read on every stamina access.

## Procedure

1. Read the legacy move, ability and effect contracts and the Engine paths they call. Note every
   storage read between writes and every KV key.
2. Write `src/cleanroom/kits/<Mon>Kit.sol` (extend `KitBase`).
3. Publish it in `CleanroomReplayBase._setUpCleanroom` (`cr.publishKit(kitId, creationCode)`) and
   enable its ported pool positions in `CleanroomDifferential._allowed`.
4. Prove it against the legacy Engine with the mon in every game:

   ```bash
   CLEANROOM_DIFF_FOCUS=<monId+1> FOUNDRY_PROFILE=fast forge test --match-path test/cleanroom/CleanroomDifferential.t.sol --fuzz-runs 3000
   ```

   Reproduce a failure with `CLEANROOM_DIFF_SEED=<seed>` and `-vvvv`; the legacy call trace shows
   what ran. Then run without the focus at 3,000 runs.
5. Do not change the kernel, `FrameLib` or `Cmd` unless a legacy primitive truly has no
   equivalent. If one is missing, make the smallest general change (no mon-specific kernel code),
   keep the replay and the differential green, and report it.
