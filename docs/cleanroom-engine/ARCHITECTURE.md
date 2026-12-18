# Clean-room engine: architecture plan

Written 2026-12-16. Follows `PLAN_CLEANROOM_ENGINE.md` (measurements, floor model, levers).
Nothing here is built or measured; every gas figure is an estimate derived from the baseline
in that file unless marked "measured".

Revised 2026-12-17, twice, after Owen's answers to two rounds of questions: see section 10
(Decisions) and sections 11-18, which hold the detail behind them. Sections 2-9 are updated to
match.

Decisions already taken by Owen and assumed below:

- A CPU game is one stateless transaction: start, play, settle. No battle state persists
  beyond what rewards and progression write. PvP stays one transaction per turn.
- The end-of-game event does not re-emit the turns.
- Salts stay unique per turn, in PvP and in CPU games. Entries may be byte-packed.

Units: "std" is standard EVM gas per transaction including the 21k intrinsic; "Mega" is the
same transaction at MegaETH prices.

---

## 1. Shape of the system

```
                 +--------------------------- Kernel (libraries, pure over memory) ---+
PvP shell  ----> |  SinglesKernel.turn(frame)      TwoSlotKernel.turn(frame)          |
(storage, sigs)  |  CommandLib.apply(frame, cmds)  Tier0Lib.run(frame, descriptor)    |
CPU shell  ----> |  ResolverCall.invoke(frame, kit, call) -> staticcall               |
(stateless)      +---------------------------------------------------------------------+
                         |                                   |
                  FrameLib accessors                 kits (one bundle per roster version)
                  (shared with resolvers,            pure resolvers: frame in, commands out
                   transpiled to Rust/TS)
```

- **The kernel never touches storage.** It reads and writes a fixed-layout memory frame.
- **Two thin shells own the transaction shape.** The PvP shell loads words from a battle
  region, verifies the signature, runs one turn, commits dirty words. The CPU shell builds the
  frame from registry data and calldata, loops over the entries, and settles.
- **Two kernels**, singles and 2-slot (doubles and multi). They share the command applier, the
  damage pipeline, the effect runner and the frame accessors. They differ in turn sequencing.
- **Mechanics never call the engine** on the default path. They are data (Tier 0) or pure
  static-call resolvers (Tier 1). Tier 2 keeps a callback interface behind a flush/reload.

---

## 2. Frame layout

All words are built from four 64-bit limbs, and no field crosses a limb boundary. That is for
the Rust and TS sims (section 8): a limb lowers to a native `u64`.

### 2.1 CORE word (volatile state; the only word most turns write)

Each limb holds two mon lanes and 16 bits of battle-wide state.

| Limb | Bits 0-23 | Bits 24-47 | Bits 48-63 |
|---|---|---|---|
| 0 | mon lane 0 | mon lane 1 | `turnId` (16) |
| 1 | mon lane 2 | mon lane 3 | `elapsed` (16): seconds since battle start at last execute |
| 2 | mon lane 4 | mon lane 5 | `flags` (16): switch flag 8, winner 2, spare 6 |
| 3 | mon lane 6 | mon lane 7 | `counts` (16): live effect count 6, boost source count 4, buffered turns 6 |

Mon lane, 24 bits:

| Field | Bits | Note |
|---|---:|---|
| `hpLost` | 14 | damage taken, 0..16383; overheal is clamped as today |
| `stamina` | 4 | current stamina, absolute, 0..15 |
| `status` | 4 | exclusive status class nibble (today's `monStatusLanes`) |
| `ko` | 1 | |
| `skipTurn` | 1 | |

The KO bitmap is derived from the eight `ko` bits. Stat deltas are not stored; effective stats
are folded from boost sources when a mon becomes active (section 2.5).

Lane numbering:

- **Singles and doubles (4 mons per side):** lane = `side * 4 + mon`. One CORE word.
- **Multi (8 mons per side):** lane = `side * 8 + mon`. Two CORE words, `CORE_A` for side 0
  and `CORE_B` for side 1. The battle-wide limb fields live in `CORE_A`; `CORE_B`'s four
  16-bit fields hold the per-mon effect-step union hints for multi and are otherwise spare.

Actives live in `P1` (2.2), not in CORE, so CORE's battle-wide fields keep some spare bits.
The cost is that a switch turn dirties `P1` as well.

### 2.2 Player words (read every PvP turn, written only at start)

| Word | Contents |
|---|---|
| `P0` | p0 address 160, generation 16, mode 2, start timestamp 40, team index 16, spare 22 |
| `P1` | p1 address 160, actives 16 (four 4-bit lanes, `0xF` empty), rule bits 16, hook-steps union 16, spare 48 |

`P1` is written when a switch changes the actives. That is the one extra dirty word on switch
turns. Multi adds `P2` and `P3` (seat address 160, team index 16, CPU-seat mask 4).

### 2.3 STATIC words (two per mon, read-only in battle)

Second revision: every move carries its tunables as data, so a mon's static data is two words.

`STATIC_S`, read for every active mon every turn:

| Field | Bits |
|---|---:|
| hp 14, attack 12, defense 12, spAtk 12, spDef 12, speed 12 | 74 |
| base stamina 4, type1 4, type2 4 | 12 |
| ability record (same format as a move record; id and params are what matter) | 64 |
| mon id | 8 |
| spare | 98 |

`STATIC_M`, read only for a mon that uses a move this turn: four 64-bit **move records**, one
per limb, for the four selected moves.

Move record, 64 bits:

| Field | Bits | Note |
|---|---:|---|
| kind | 2 | 0 in-lane attack, 1 mechanic with inline params, 2 empty or retired, 3 mechanic with a params word |
| id | 16 | mechanic id (kinds 1, 3), or attached-effect table index (kind 0) |
| base power | 8 | |
| stamina | 3 | |
| type | 4 | |
| class | 2 | |
| priority | 3 | absolute; 7 means dynamic (`MoveOrder` hook) |
| accuracy | 7 | 0-100 |
| effect chance | 7 | 0-100 |
| params | 12 | kind 1: the move's own constants. Kind 3: revision number of its params word |

Stat ceilings today are HP 420 and 322 for the rest, so 14 and 12 bits leave 10x to 40x room
after facets. Boosted values are never stored here.

Every number a balance pass touches is in the record. A kind-0 record can now express
non-100 accuracy and any priority, so more of the roster qualifies as an in-lane attack than
under today's inline rules. Tier 2 kits are recognised by a reserved kit-id range, not a flag.

A **params word** is one write-once 256-bit word per `(mon id, pool position, revision)`, for
resolvers that need more than 12 bits of constants. It is read only when that move is used.

The record has no spare bits. Headroom is in `STATIC_S` (98 bits) and in the params word.

### 2.4 MOVES word (per-turn; one limb per absolute slot)

| Bits in limb | Field |
|---|---|
| 0-23 | submitted move: index 8, extraData 16 (top nibble target bits, low 12 payload) |
| 24-27 | locked priority |
| 28-43 | speed used for ordering (after `OnComputeOrder`) |
| 44 | acted |
| 45 | order-dirty |
| 46-63 | spare |

Singles uses limbs 0 and 2. The word is rebuilt each turn and never stored. Resolvers always
receive the live word, so a mid-turn rewrite (Sleep turning a move into a no-op) is visible to
later hooks without any caching rule.

### 2.5 Derived words (memory only)

- `EFFSTAT[slot]`, 128 bits per active slot: attack, defense, spAtk, spDef, speed at 16 bits
  each, max HP 14, types 8, boost-dirty 1. Folded from the `STATIC_S` word and the boost sources
  when a slot's occupant changes or a boost command touches it. One word in singles, two in
  2-slot.
- `RNG`, `INFLIGHT` (damage in flight, or priority and speed during `OnComputeOrder`),
  `DIRTY` and `LOADED` bitmaps, `SALTS`.

### 2.6 EFFECT words (four instances per word, one battle-wide list)

Instance, 64 bits (one limb):

| Field | Bits | Note |
|---|---:|---|
| mechanic id | 16 | kit id 10, local id 6; 0 is a tombstone |
| steps | 12 | lifecycle bitmap: the ten current steps, `OnComputeOrder`, one spare |
| target | 5 | lane 0-15, or 16 = global, 17/18 = side 0/1 |
| wide | 1 | data continues in the next lane (94 bits total) |
| data | 30 | see section 12 for why 30 is enough and what wide costs |

One list replaces `globalEffects`, `p0Effects`, `p1Effects` and the global KV store. Filtering
by target preserves today's per-target insertion order. Live count is the 6-bit field in CORE
(cap 63 lanes, 16 words). A step-union over the loaded words is computed in memory once per
load, and gates every pass.

An instance with `steps == 0` is a **marker**: never invoked, readable by its kit. Markers
replace the once-per-battle guards and flags that use `setGlobalKV` today.

### 2.7 BOOST words (two sources per word, one battle-wide list)

> **Superseded (2026-12-18).** Boost sources are no longer a battle-wide list: each source is up to three
> *boost instances* in its lane's EFFECT bucket (`FrameLib` "boost instance"), so a bench mon's sources
> load with its bucket and never before it. The BOOST words, the 5-bit count in CORE and `R_BOOST` are
> gone. What follows is the original design, kept for history.

Source, 128 bits (two limbs). Limb 0: source mechanic id 16, target lane 4, perm 1, the fifth
stat lane 16, spare 27. Limb 1: stat lanes 0-3 at 16 bits each. A stat lane is today's
`StatBoostLib` lane unchanged (percent 8, count 7, multiply 1). Same multiplicative per-source
semantics, same 127-stack ceiling, keyed by mechanic id instead of `msg.sender`. Count is the 5-bit field in CORE (cap
31, 16 words): a KO'd mon keeps its Temp sources (only a live switch-out drops them), so a long
game with several boosting mechanics outgrew the first draft's 15. Temp sources on a lane are dropped by the switch-out path as today.

Three sources per word was the first draft. It needs 4-bit stack counts (cap 15), which a
stacking ability such as Up Only can exceed in a long game. Two per word keeps exact parity and
limb alignment, at the cost of one more word in battles with three or four live sources.

### 2.8 Memory frame offsets

Fixed offsets from a frame pointer, same for both kernels:

| Offset (words) | Contents |
|---|---|
| 0-1 | `CORE_A`, `CORE_B` |
| 2-5 | `P0..P3` |
| 6 | `MOVES` |
| 7-8 | `EFFSTAT` |
| 9-12 | `RNG`, `INFLIGHT`, `DIRTY|LOADED`, `SALTS` |
| 13-28 | `STATIC_S[0..15]` |
| 29-44 | `STATIC_M[0..15]` |
| 45-60 | `EFFECT[0..15]` |
| 61-68 | `BOOST[0..7]` |

69 words, 2.2 KB. STATIC, EFFECT and BOOST words are loaded lazily in the PvP shell and
eagerly (they are all in memory anyway) in the CPU shell.

---

## 3. Extension interface

### 3.1 Tiers

| Tier | What it is | Where it lives | Cost per invocation |
|---|---|---|---:|
| 0a | In-lane standard attack | a move record in the mon's `STATIC_M` word | ~0.3-0.6k |
| 0b | Descriptor program: up to six 32-bit micro-ops (attack with riders: recoil, drain, self or target boost, status, stamina) | `descriptors[id]`, one word; the core statuses are kernel constants | ~0.5-1.0k, +2.1k cold per distinct id per tx |
| 1 | Pure resolver in the mon's kit | the battle's roster version (one contract: kit bundle + rows, 13.11) | ~0.6-1.2k; the roster is the turn's one cold account |
| 2 | Callback mechanic | registered address | ~3-10k plus frame flush and reload |

Mechanic id is 16 bits: kit id 10, local id 6 (the split is argued in 13.10). Kit 0 is the kernel's built-in set (the core
statuses, stamina regen). A kit id names one immutable piece of code: a new code version of a
mon's kit gets a new kit id (section 13). Kit code is published inside a roster version: one
contract per version holding a bundle of every kit the version's records name, dispatched on the
kit id, followed by the version's rows (13.11). The roster's address is two keccaks from
(catalog, version), so no id-to-address SLOAD exists.

### 3.2 Resolver ABI

One entry point per kit, raw calldata, static call:

```
selector(4) | CALL | RNG | CORE_A | CORE_B | MOVES | EFFSTAT0 | EFFSTAT1 | STATIC_S(self) | STATIC_S(target)
            | [params word, for a kind-3 record]
            | [EFFECT words, if the mechanic's capability bit asks]
            | [all STATIC_S and STATIC_M words, if asked]
```

`CALL` word:

| Field | Bits |
|---|---:|
| hook id | 5 |
| local mechanic id | 6 |
| self: side 1, mon 3, slot 2 | 6 |
| target bits | 4 |
| move payload | 12 |
| instance data | 94 |
| continuation | 4 |
| prior result (damage dealt, KO bit, hit bit) | 32 |
| effect instance index | 6 |
| move or ability record (the caller's own tunables) | 64 |

Return data: one header word, then up to seven command words.

| Header field | Bits |
|---|---:|
| command count | 3 |
| remove self | 1 |
| has new data | 1 |
| new instance data | 94 |
| in-flight value (PreDamage damage, or OnComputeOrder priority 4 + speed 16) | 32 |
| in-flight changed | 1 |
| continuation | 4 |

The CALL word is 233 bits used. Carrying the record in it is what lets resolvers read their
parameters instead of hard-coding them, at no extra calldata word (13.3).

Hook ids: `Move`, `AbilityOnSwitchIn`, the ten effect steps, `OnComputeOrder`, `MoveOrder`
(dynamic priority for a move flagged dynamic).

The kernel builds the calldata from the live frame immediately before each call, so resolvers
see the effects of earlier hooks in the same pass. Building it is a handful of `mstore`s into
already-expanded memory.

Authors do not see raw calldata. `FrameLib` gives typed accessors (`hpLost(lane)`,
`moveAt(slot)`, `effStat(slot, stat)`, `findOwn(effects, localId, target)`) and `Cmd` gives
builders. `TypeCalcLib` stays a pure library, so resolvers compute type effectiveness
themselves.

### 3.3 Command set

Every state change goes through a command, so lifecycle hooks fire exactly where they do today.

| Op | Arguments | Hooks it triggers |
|---|---|---|
| `ATTACK` | attacker lane, target slot, power, accuracy, volatility, type, class, crit, effect id + chance | PreDamage, AfterDamage, OnUpdateMonState, KO handling |
| `DAMAGE` | lane, amount, or fraction of max/current HP | AfterDamage, OnUpdateMonState, KO handling |
| `HP_DELTA` | lane, signed amount or fraction, clamp | OnUpdateMonState only (heals, Withering Field) |
| `STAMINA` | lane, signed delta | OnUpdateMonState |
| `BOOST_ADD` / `BOOST_REMOVE` / `BOOST_CLEAR` | lane, perm, five stat lanes | OnUpdateMonState per changed stat |
| `EFFECT_ADD` / `EFFECT_UPSERT` | mechanic id, target, data | OnApply, status exclusivity and reapply |
| `EFFECT_EDIT` / `EFFECT_REMOVE` | instance index or (mechanic id, target) | OnRemove |
| `STATUS_CLEAR` | lane, class | OnRemove |
| `SWITCH` | side, slot, mon | SwitchOut, SwitchIn, ability |
| `REVIVE` | lane, hp | OnUpdateMonState |
| `SET_SKIP` | lane, bool | |
| `SET_MOVE` | slot, move word | marks order-dirty |
| `CONTINUE` | continuation id | resolver is called again with the prior result |

A new mechanic that composes these needs no kernel change. A new hook point or a new primitive
does. `OnComputeOrder` is the worked example of adding one (3.5).

### 3.4 How current mechanics map

The Engine API calls made by mechanics under `src/mons` and `src/effects` today (count of call
sites) and what replaces each:

| Today | Sites | Replacement |
|---|---:|---|
| `addEffect`, `editEffect`, `removeEffect`, `clearMonStatus` | 56 | `EFFECT_*`, `STATUS_CLEAR` |
| `updateMonState`, `dealDamage`, `setPreDamage` | 44 | `HP_DELTA`, `STAMINA`, `DAMAGE`, `REVIVE`, `SET_SKIP`, in-flight return |
| `setGlobalKV`, `getGlobalKV` | 38 | marker instances and instance data |
| `dispatchStandardAttack`, `AttackCalculator.*`, `dispatchCustomAttackMulti` | 32 | `ATTACK` (one per target) |
| `addStatBoost`, `removeStatBoost`, `clearAllStatBoosts` | 25 | `BOOST_*` |
| `getEffectData`, `getEffects` | 27 | EFFECT words in the frame |
| `getMonStateForBattle`, `getMonValueForBattle`, `getMonHpState`, `getMonCurrentValue`, `getMonStatsForBattle`, `getKOBitmap` | 51 | CORE, EFFSTAT, STATIC in the frame |
| `getMoveDecisionForSlot`, `hasSlotActedThisTurn`, `getActiveSlots`, `getTurnIdForBattleState`, `setMoveForSlot` | 16 | MOVES, CORE; `SET_MOVE` |
| `switchActiveMonForSlot` | 5 | `SWITCH` |
| `getMoveForMonForBattle` (Old Vengeance) | 1 | STATIC of the other mon (all-static capability) |
| `tempRNG` (Preemptive Shock) | 1 | RNG word |

Hard cases:

**Q5 (delayed slot bomb).**
- `Move`: scan EFFECT words for an own global instance whose data names this side. If present,
  return nothing. Otherwise `EFFECT_ADD(global, Q5, {turn 1, side, mon, target slot})`, plus
  `EFFECT_REMOVE(HeatBeacon marker, own side)` when it is set. The instance is its own guard, so
  the guard KV key goes away.
- `RoundStart`: below the delay, return new data with the counter incremented. At the delay,
  `ATTACK(attacker lane = stored mon, target slot = stored slot, 150, ...)` and remove self.
- The stored attacker may be on the bench. `ATTACK` takes an explicit attacker lane, and the
  kernel loads that mon's `STATIC_S` word and folds its boosts on demand: one extra cold read in a
  PvP turn, paid only on the detonation turn.
- Target resolution is by slot at fire time, as today.
- The 150 comes from the record's base-power field at cast time and is copied into the instance
  data, so a later retune does not change a bomb already in flight.
- The off-chain CPU's "damage this turn" quote for Q5 stays 0. That quote is client metadata
  generated from the CSV, separate from the record's base power.

**Chain Expansion (switch-in field).**
- `Move`: if no own global instance, `EFFECT_ADD(global, {charges 4, owner side})`.
- `OnMonSwitchIn` (global instances receive every switch-in; `self` in the CALL word is the
  incoming mon, and its STATIC word is the "self" static in the frame): on the owner's side,
  `HP_DELTA(lane, +maxHp/8, clamp)`. On the other side, compute the Faith type scale with
  `TypeCalcLib` from the types in STATIC and return `DAMAGE(lane, maxHp/denominator)`.
- Decrement charges through new data, or remove self at the last charge.

**Rise From The Grave.**
- `AbilityOnSwitchIn`: if no own instance or marker on this lane, `EFFECT_ADD(lane, armed)`
  with step `AfterDamage`.
- `AfterDamage`: the CALL word's prior-result field carries the KO bit. On KO, remove self and
  `EFFECT_ADD(global, {turns 3, lane})` with step `RoundEnd`. A lane-targeted instance only runs
  while its mon is active, so the retarget to global is required, same as today.
- `RoundEnd`: count down; at 1, `REVIVE(lane, hp 1)`, remove self, and `EFFECT_ADD(lane, spent
  marker)` so the ability cannot re-arm. The marker replaces the per-mon KV flag.
- Game-over is still decided at the KO site, so a revive can never undo a finished game.

**Invoke Taboo.**
- `Move`: read the target slot's submitted move index from MOVES. If it is a real move,
  `EFFECT_UPSERT(Taboo, target lane, move index)` with steps `AfterMove | OnMonSwitchOut`.
- `AfterMove`: compare the holder's live MOVES limb with the stored index; on a match
  `EFFECT_ADD(lane, Sleep)`. The kernel applies status exclusivity and reapply rules.
- `OnMonSwitchOut`: remove self.
- This is the class of "read" callback that a command alone could not replace; the frame does.

**`OnComputeOrder` (turn-order hook).**
- The kernel computes each acting slot's base `(priority, speed)` from its move lane and
  EFFSTAT, writes it to that slot's MOVES limb, then runs every instance whose steps include
  `OnComputeOrder` and whose target covers the slot. Each receives the pair as the in-flight
  value and returns a transformed pair.
- Singles runs it once per turn for both slots. The 2-slot kernel runs it when priorities lock
  at turn start, and again for a slot's speed whenever that slot is order-dirty before a pick.
- The step-union gate means a battle with no such effect pays one bit test.
- A simple field (reverse speed order, flat priority shift for a type) is a Tier 0b descriptor
  with `ORDER_*` micro-ops, so the turn-order reversal field costs no call at all. Anything
  conditional is a Tier 1 hook.

**Dynamic priority (Rock Pull, Heat Beacon).**
- The move's lane has the dynamic-order flag. Only then does the kernel call the kit with hook
  `MoveOrder` before `OnComputeOrder` effects run.
- Rock Pull: read both opposing MOVES limbs; return switch priority + 1 if either is a switch.
- Heat Beacon: the move adds a side-targeted marker. The Embursa moves that honour it are
  flagged dynamic, and their `MoveOrder` hook returns base + 1 when the marker is present.
- Rock Pull's self-damage branch is `ATTACK` with the target set to its own lane.

### 3.5 What still needs callbacks

Nothing in the current roster, going by the Engine call sites tabulated in 3.4. That is a
reading of the API surface, not a port; milestone 1 and the content port will test it.
Tier 2 remains for:

- a mechanic that must chain more than seven commands or more than fifteen continuations;
- a mechanic that reads state outside the frame (another contract's storage, an oracle);
- third-party content written against the old interface that has not been ported.

Engine hooks (`OnBattleEnd` for rewards and progression) are ordinary calls made by the shell
once per game and are not part of this tiering.

Tier 2 costs: the shell writes the frame's dirty words to transient storage, makes the call,
serves engine getters and mutators from transient storage, then reloads. Roughly 1-2k of
flush and reload plus the callbacks themselves, charged only to battles that use such content.

---

## 4. Storage layout and recycling (PvP)

### 4.1 Battle regions

`REGION_BASE + index * 96` gives a region; a word's slot is base plus a constant, with no
hashing per access.

| Offset | Word | Written |
|---:|---|---|
| 0 | `P0` | start |
| 1 | `P1` | start, and on switch turns |
| 2 | `CORE_A` | every turn |
| 3 | `CORE_B` | multi only |
| 4-5 | `P2`, `P3` | multi start |
| 8-23 | `STATIC_S[0..15]` | start |
| 24-39 | `STATIC_M[0..15]` | start |
| 40-55 | `EFFECT[0..15]` | when effects change |
| 56-63 | `BOOST[0..7]` | when boosts change |
| 64-79 | `BUFFER[0..15]`: staged turns, a ring indexed by turn id (one word per singles turn, two per 2-slot turn) | when staging |

A typical singles PvP turn touches `P0`, `P1`, `CORE_A`, two `STATIC_S` words, two `STATIC_M`
words and one EFFECT word: eight cold reads, one or two writes.

**Compact team descriptors over versioned rosters (prototype, 2026-12-17).** The implemented region
no longer stores the STATIC words (`FrameLib.R_*`): offset 4 holds one match descriptor, 32 bits per
mon (row 12, facet 4, four 4-bit pool picks; `TeamDescLib`), and P0 bits 218-233 pin the roster
version the battle started under. A roster is a data contract (`RosterLib` layout, read with
EXTCODECOPY) at a CREATE3 address derived from (catalog, version): per row, its STATIC_S word for
each facet (precomputed) and its pool of up to 15 move records. Rows are arbitrary mons, so a
rebalance or a kit upgrade is a new version and battles in flight (and replays) keep theirs. The
shell decodes a lane's STATIC words in memory when the turn first needs them. A start writes 4
words instead of 20 and a singles turn reads one descriptor word instead of four STATIC words, for
one cold roster account (about -4.4k per singles PvP turn, -11k per doubles turn, -39k to -78k per
start against stored STATIC words).

**Header slots and the per-turn write (implemented, 2026-12-17).** Measured over the singles and
doubles PvP corpora, every turn read four header slots (P0, P1, CORE, descriptor) and wrote CORE;
P1 changed on 42% of singles turns and 48% of doubles turns (actives 32% / 35%, bucket word
counts 27% / 34%), so those turns wrote a second header slot. The region now holds:

- `HDR` (offset 0): the low 160 bits of `keccak256(abi.encode(p0, p1))`, then P0's generation,
  mode, start and roster version at their frame bits, the end-hook bit, the implied-debuff bits and
  the staged-turn count. A turn checks the committer (`msg.sender`) and the recovered revealer
  against the pair hash in turn order, so neither address needs a slot; `forfeitPvp` takes the
  opponent's address. Written at start and when staging, draining or an implied debuff changes.
- `STATE` (offset 2): everything a turn changes. The mon lanes, turn id and boost count keep their
  CORE bits; the top 16 bits of each limb carry the flag (5 bits), winner, both sides' actives and
  the bucket word counts. CORE's elapsed field is not stored: the turn's block timestamp has it.
- the descriptor (offset 4), unchanged.

A turn reads three header slots and writes one (the frame's CORE and P1 are unpacked from them and
packed back), and a start writes three. `FrameLib.HDR_*` and `ST_*` hold the layouts.

**Boost sources in lane buckets (implemented, 2026-12-18).** A source (issuer, perm) is now one to three
tagged instances in its lane's EFFECT bucket, each holding one or two of its stats as 16-bit
`StatBoostLib` lanes (`FrameLib` "boost instance"). The tag sits in the id field (`BOOST_TAG` 0x8000, so
no effect-id lookup can match one) and the steps are zero (so no pass runs one). The bucket word counts
that already gate lazy EFFECT loads gate them, so a bench mon's sources cost nothing until its bucket
loads, and a lane's TMP boost bit (set on load, add and compaction, cleared when a removal empties the
lane) lets a fold skip a lane with none. A boost instance has no order, so a boost may take a tombstone's
slot in a full bucket even mid-pass. Measured on the corpora (std, per turn or game, against afa7211):
signed singles PvP -3.3k, unsigned -3.3k, doubles PvP -5.4k, singles CPU -0.4%, doubles CPU -1.2%
(a bucket append is cheaper than the old array's, and a fold scans the lane's bucket only).
Stacking and removal act per instance, so semantics are unchanged; the cap is now the bucket's 12
slots shared with effects (a full bucket reverts `TooManyBoosts`; see PORTING.md, "Representational
limits"). A first draft with one instance per fixed stat group (attack/defense, spAtk/spDef, speed)
filled a bucket in the differential: sources on stats 0 and 2 took two instances, and mid-pass
tombstones cannot be compacted.

Tried and not landed (earlier, before the bucket layout): loading boost words lazily behind a lane mask kept in STATE. An active held a
boost source on 56% of singles turns and 85% of doubles turns, so it saved about 0.7k per singles
turn, nothing on doubles, and its checks in the shared kernel cost the CPU corpora 0.2-0.3%. Lazy
EFFECT buckets need a stored step union per bucket (99 bits) and kits read the actives' buckets
from the frame, so they were not tried.

**Stage-then-drain is kept.** `stageTurn` verifies the signature, writes one buffer word,
bumps the buffered count in CORE and emits the turn event; `drain` runs every staged turn
through the kernel in one transaction with one load and one commit. `submitAndExecute` is the
third entry point. The buffer holds up to 16 singles turns or 8 2-slot turns.

### 4.2 Handles, allocation, staleness

- A battle handle is `index (24 bits) | generation (16 bits)`: five calldata bytes instead of a
  32-byte key. The shell rejects a handle whose generation differs from `P0`'s.
- The starting transaction names the region index. The shell accepts it if the region is free
  (winner set) or stale (`start + MAX_BATTLE_DURATION` elapsed), bumps the generation and
  overwrites. There is no on-chain free list and no allocator write.
- An abandoned battle therefore cannot strand a region: the next start reclaims it.
- EIP-712 signatures bind chain id, engine address, handle and turn id.

### 4.3 Keeping writes nonzero-to-nonzero

- `P0`, `P1`, `CORE_A` are never zero once used (address, generation).
- EFFECT and BOOST words are never cleared. Validity comes from the counts in CORE, which the
  start resets.
- STATIC words are overwritten at start; unchanged words cost a warm no-op.
- BUFFER words are never cleared; validity comes from the buffered count.
- First use of a region costs about 20 zero-to-nonzero words (~440k) for singles. Today's virgin penalty is
  ~795k on the batch plus ~1.0M on the start.

### 4.4 Results

`results[battleKey]` holds one word (winner, end timestamp), written once at game over, for
`SimplePM` and the wager flow. `battleKey` stays the hash of the pair and nonce and is carried
in the start event, so off-chain consumers map handle to key. CPU games write no result word.

**Implemented (2026-12-17): no stored result.** Decision: skip recording for now. The result word
was a zero-to-nonzero SSTORE in every PvP game's last transaction. Settlement
(`CleanroomShellBase._settlePvp`) now emits `PvpEnd`, an anonymous log with two topics (the handle,
then winner side + 1) and no data. Topic 0 is the handle, as in the turn record, so one `eth_getLogs`
filter on the handle returns a battle's turns (one topic) and its end (two topics). `winnerOf(handle)`
reads the winner from the region's STATE word: winner + 1, or 0 while the battle runs. It answers
only while the handle is current and reverts `StaleHandle` once a later battle reuses the region;
from then on the log is the record. The end hook is called as before, after the winner is committed,
so it can call `winnerOf`. Measured saving per finished PvP game: 20.7k std, 13.2k Mega (replay game
and doubles corpus; the singles corpus averages 18.8k std / 12.0k Mega per game because its capped
games end in an unmeasured forfeit).

---

## 5. Transaction shapes and gas

### 5.1 PvP turn (built-in dual-signed flow, unchanged in spirit)

The committer is `msg.sender`; the revealer's signature covers both moves.

Calldata, singles, 103 bytes packed:
`selector 4 | handle 5 | committer move 3 | committer salt 12 | revealer move 3 | revealer salt 12 | r 32 | vs 32`.
Salt widths are argued in section 11.

Event, one per turn, so a client can follow and replay a battle from logs alone:
`TurnMoves(uint40 indexed handle, uint256 packed)`, with
`packed = turnId 16 | p0 move 8 | p0 extra 16 | p0 salt 96 | p1 move 8 | p1 extra 16 | p1 salt 96`.
Doubles emits `SlotTurnMoves(uint40 indexed handle, uint256 side0, uint256 side1)`, one word
per side: `turnId 16 | slot0 move 8 | slot0 extra 16 | slot1 move 8 | slot1 extra 16 | salt 96`.
Both are ordinary (non-anonymous) events so stock ABI decoders work. An anonymous one-topic
form would save 4.1k Mega per turn and is not recommended.

**Implemented (2026-12-17): a one-topic turn record and compact entries.** Each turn emits one
anonymous log whose only topic is the battle handle, with 34 data bytes `turn id 2 | turn word 32`
(big-endian), the turn word being what the ring stores: singles `p0 move 8 | p0 extra 16 | p0 salt
104 | p1 ...` from the low bits, doubles `side0 | side1 << 128`. A client filters one battle's turns
with `eth_getLogs` on topic0 = handle; the engines' other logs have at least two topics (the named
events: signature and an indexed field; the anonymous end record `PvpEnd`: handle and winner, section
4.4), so any one-topic log from the engine is a turn record
(`CleanroomShellBase._emitTurn`; `CleanroomPvpEventReplay` replays corpus games from them alone).
Against the earlier two-topic events it saves one topic per turn (4,125 Mega); a fully topic-free
record would save another 4.1k Mega but loses per-battle filtering.
The compact entries (`turnStUVA1`, selector `0x0000009b`, singles; `slotTviqK1`, `0x000000dd`, doubles;
see section 19) take `selector | region index 3 | committer side 16 | revealer side 16 | r 32 | vs 32`
(103 bytes), the side being the ABI entry's 128-bit side word; the handle's generation is the
region's, and the signature binds the battle key (section 19.4).

Estimate, singles move vs move:

| Item | std | Mega |
|---|---:|---:|
| Intrinsic | 21.0k | 60.0k |
| Calldata | 1.7k | 18.1k |
| Cold reads: `P0`, `P1`, CORE, 2 `STATIC_S`, 2 `STATIC_M`, 1 EFFECT, occasional BOOST or params word | 18.3k | 18.3k |
| Writes: CORE, EFFECT half the time | 4.4k | 4.4k |
| Signature recovery and hashing | 4.0k | 4.0k |
| Kernel compute | 6-10k | 6-10k |
| Two cold kits and 2-3 resolver calls | 8.2k | 8.2k |
| Event (2 topics, 32 bytes) | 1.4k | 11.4k |
| **Total** | **~66-70k** | **~130-135k** |

Range across turn types 123-150k Mega. Today is 193k measured on the CPU per-turn path and an
estimated 200-220k for PvP with real kits.

Doubles turn: 109 bytes of calldata, eleven cold reads, four kits, a 64-byte event. About
**150-186k Mega**
(today not measured per turn; estimated 230-260k). Multi adds `CORE_B` and the seat words:
about +10-20k.

Stage and drain (singles): a stage transaction is intrinsic, calldata, three cold reads, the
buffer and CORE writes, the signature and the event, about **50k std, 108k Mega** (today 65.9k
std measured). A drain of `n` turns is about 60k intrinsic, 25-35k of loads and commits, and
8-16k per turn. Staging then draining costs more in total than submit-and-execute per turn; it
exists for the flow, not for gas.

### 5.2 PvP start and end

- Start (`SignedMatchmaker.startGame`): two signatures, about 20-24 catalog reads, 3 header
  words and 16 STATIC words written. About **185-225k std, 265-305k Mega** on a recycled region, against
  499-566k std measured today. This needs the registry to serve packed words (section 7.2).
- End: inside the last turn. One result word (22k) plus the reward hook. Implemented without the
  result word: a two-topic end record and the hook (section 4.4).

### 5.3 CPU game: one stateless transaction

`playCpuGame(config, entries)`:

- `config`, about 20 bytes: player team index, CPU mon ids, facets, move selections, mode.
- `seed`, 16 bytes, once per game.
- `entries`, 8 bytes per entry in singles:
  `p0 move 1 | p0 extra 2 | p0 turn salt 2 | cpu move 1 | cpu extra 2`. The CPU salt is 0 today
  and is not sent. Doubles is 14 bytes per turn.
- Each entry's salt is `seed (128 bits) || turn salt (16 bits)`, explicit and required to be
  unique within the game. Turn rng is `keccak(salt, 0)` in place of `keccak(p0Salt, p1Salt)`.
  This is the recommended option from section 11; the flat 8-byte alternative costs about 24k
  more per game.

Flow:

1. Read the player's team word and the catalog words for both teams; build STATIC words in
   memory. Nothing is snapshotted.
2. Initialise CORE in memory. Run the send-in and each entry through the kernel. Stop at game
   over; revert if entries run out before a winner (or accept a forfeit marker as the last
   entry).
3. Call the reward and progression hook with the final frame summary.
4. Emit one event. The turns are the transaction input.

No battle region, no handle, no result word, nothing to strand.

What each CPU battle leaves on chain:

| Trace | Where | Cost |
|---|---|---|
| The transaction: full config, seed and every entry | calldata | in the calldata line below |
| Per-player CPU game counter, incremented | 32 bits in the player-profile word the reward hook already writes | no extra slot |
| `CpuBattle(address indexed player, uint256 packed)` with `packed = game counter 32, mode 2, winner side 1, entry count 16, player team index 16, CPU config 64 (mon ids, facets, move selections), final KO bitmaps 16, final turn id 16, seed 64 (low half)` | log | 11.4k Mega |
| Rewards and progression: points, exp, facet draws | reward hook, as today | unchanged, outside these numbers |
| Quest progress | reward hook, fed the same end-of-battle summary as today's `OnBattleEnd` | unchanged |

The counter makes every CPU battle individually addressable as `(player, counter)`, which is
what belch and third parties key on in place of a battle key.

Estimate, 27-entry singles game:

| Item | std | Mega |
|---|---:|---:|
| Intrinsic | 21k | 60k |
| Calldata: ~260 bytes, ~240 nonzero | ~4k | ~42k |
| Registry reads: team word, ~20 catalog words, a few params words | ~50k | ~50k |
| Cold kits (up to 8) | ~16k | ~16k |
| Kernel and resolvers, 27 x 8-16k | 216-430k | 216-430k |
| Event | 1k | 11k |
| **Total, excluding the reward hook** | **~310-520k** | **~395-610k** |

Today: about 1.9-2.0M std and 2.1-2.2M Mega for start plus batch. Likely reduction **72-81%**.
With flat 13-byte salts instead, calldata would be ~86k and the total ~440-655k.

10-turn doubles game: about **340-460k Mega**, against roughly 1.6M today (1.0M measured batch
plus an unmeasured start).

---

## 6. Kernel turn sequencing

Both kernels reproduce the current order exactly; the reference is today's Engine and the
flow-equivalence tests.

**Singles:** rng from both salts; base order plus `MoveOrder` and `OnComputeOrder`; priority
slot by (priority, speed, `rng % 2`); RoundStart effects; first move, AfterMove, stamina;
second move, AfterMove, stamina; turn-0 switch-in abilities; RoundEnd effects; advance. A KO
sets the winner at the KO site.

**2-slot:** lock priorities at turn start; up to four greedy picks by (locked priority, live
speed, fresh jitter) over un-acted live slots, recomputing only order-dirty slots; KOs do not
cancel remaining actions; effect passes in current speed order; forced-switch turns use the
slot mask.

The effect runner is shared: iterate loaded EFFECT words under the step-union gate, filter by
target, dispatch by tier. `PreDamage`, `AfterDamage`, `AfterMove`, `OnUpdateMonState` stay
mon-local as today.

Code size target: singles kernel plus shells (including stage-then-drain) under 27 KB, 2-slot kernel under 30 KB, deployed
as separate contracts sharing the libraries. Today's Engine is 68 KB (about 704M deploy gas).

---

## 7. Migration

### 7.1 Coexistence

The goal is a full port, not two engines. The old Engine stays deployed only as a fallback
during cutover. The order of work, the fallback window and the done-criteria are in section 17.

### 7.2 Game layer

- Registry: add a packed catalog (one stats word per mon id, move-pool lanes, ability id) and a
  packed team word, written alongside the existing storage. The existing getters stay for the
  old engine during coexistence.
- Mechanic ids: assigned in the CSVs (kit id per mon, local id per move/ability/effect) and
  generated into Solidity, TS and Rust constants.
- Reward hook: same `OnBattleEnd` data, built from the final frame.

### 7.3 Content

66 moves, 15 abilities, about 16 shared effects and fields.

| Class | Estimated count | Work |
|---|---:|---|
| Tier 0a lanes | ~15 (today's inline moves) | generated from `moves.csv`; none by hand |
| Tier 0b descriptors | ~10-15 moves, the six statuses, simple fields | descriptor rows, generated |
| Tier 1 resolvers | ~35-40 moves, 15 abilities, remaining effects | rewrite `move()` and hooks as pure functions over `FrameLib` |
| Tier 2 | 0 planned | |

- One source file per mechanic stays the convention. A generator bundles a mon's files into its
  kit contract with a local-id dispatcher.
- Each ported mechanic gets a differential test: the existing per-mon test scenario run on both
  engines, comparing HP, stamina, KO, status, actives and effect presence after every turn.
- `validateMoves.py` gains checks that a lane's metadata matches the resolver and that
  `TargetSpec` behaviour holds, replacing the `targetBits` behavioural check.
- Tinderclaws hashes `address(this)` into its rng. In the new engine that identity is an
  immutable `RNG_DOMAIN`, set to the mechanic id in production (section 15).

### 7.4 Sims

- The kernel is pure Solidity over memory words with no storage and no callbacks, which is the
  easiest shape either transpiler has been given. Two extensions are needed: fixed-offset frame
  access in assembly lowered to struct fields, and the resolver static call lowered to a direct
  dispatch on kit id.
- Resolvers transpile as plain pure functions. The existing `runtimeReplacements` and engine
  callback shims are not needed for ported content.
- Rust state: CORE as `[u64; 4]` (two for multi), EFFECT as a small inline vector of `u64`
  instances, BOOST as a small vector, STATIC shared by reference and never copied. A node copy
  is about 100-200 bytes in a typical position.
- The hand-written munch doubles CPU twin has to be re-pointed at the generated sim or
  re-derived; that is munch work and is only flagged here.
- belch: new start and turn events, and CPU games decoded from transaction input.

---

## 8. Risks

| Risk | Why it matters | Mitigation |
|---|---|---|
| Kernel compute misses 8-16k per entry | Every retrofit so far delivered well under its prediction; a narrow frame measured +0.35% | Milestone 1 measures it before any content port; explicit kill threshold |
| Semantic drift from the current Engine | Hook order, KO timing, mid-turn move rewrites, `OnUpdateMonState` reentrancy | Per-entry differential against the current Engine; benchmark corpus; candidate divergences are listed with their savings in section 14 and none is assumed |
| Arena sim slowdown | Fixed effect and boost arrays made the Rust bench ~4.3x slower once | Limb-aligned fields, live-count copies, STATIC by reference; arena throughput is a milestone gate |
| Zero-slack packing | CORE mon lanes and the move record have no spare bits | 98 spare bits in `STATIC_S`, the params word, CORE flags, EFFECT wide lanes; ceilings accepted (section 10) |
| Command vocabulary too narrow | A new mechanic needs a kernel redeploy | Small general ops; Tier 2 as the escape hatch; versioned kernels can coexist because battles name their engine |
| One EFFECT list for the whole battle | A PvP turn reads every live word, including bench-only instances | Typical live count is under 8 (two words); markers are cheap; revisit if the replay corpus shows more |
| Stateless CPU games remove on-chain commitment | Anything that relied on a started-battle record breaks | Decided acceptable; each battle leaves the trace listed in 5.3 |
| Client-chosen region index | Two starts racing for one region | Second one reverts; client retries with another index |
| Solar codegen on assembly-heavy libraries | Stack depth, inlining behaviour | Milestone 1 is built on solar from day one; `solar-inline` tags as today |
| Content port volume | ~55 hand-ported mechanics | Port in the order the benchmark corpus exercises them; per-flow cutover with a fallback window (section 17) |

---

## 9. Validation: milestone 1

**Build:** `SinglesKernel`, `FrameLib`, `CommandLib`, the effect runner, the stateless CPU
shell and a storage-backed PvP shell without signatures, plus only the mechanics the 27-entry
mainnet replay uses (both Embursa burn-kit teams, including Q5, Heat Beacon's dynamic priority,
Set Ablaze, Tinderclaws, Burn, stamina regen). Lives in a worktree; nothing in the current
Engine changes.

**Harness:** the existing `MainnetReplayGasTest` entries and teams, driven through both
engines. Gas on the default solar profile with snapshot emission off, same conventions as
`kpi.sh` (isolated transaction, intrinsic and calldata included).

**Success criteria (all must hold to proceed):**

1. **Equivalence.** After each of the 27 entries, every mon's HP, stamina, KO flag, status
   class and skip flag, both actives, the switch flag and the winner equal the current Engine's.
   Tinderclaws' `RNG_DOMAIN` is set to the legacy contract address in this test only
   (section 15). The replay uses 13-byte salts through a test entry point that takes raw salts.
2. **Stateless game gas.** Start, 27 entries and settle in one transaction, reward hook
   excluded: at most **560k std**. Target 400k. Above **700k** the architecture is rejected.
   (Today's comparable is about 1.9M: 1,411k batch plus ~0.5M start.)
3. **Marginal cost.** `(27-entry game - 1-entry game) / 26` at most **14k**; target 10k. A
   no-op turn at most **3k** (today 15.9k).
4. **Per-turn shape.** Same kernel behind the storage shell, one transaction per entry:
   move-vs-move average at most **80k std** (today 141k measured), with at most 9 cold SLOADs (the two-word static layout reads eight in a typical turn)
   and 3 dirty slots on average by the `GasMeasure` tally.
5. **No callbacks.** Zero Tier 2 invocations in the replay; resolver call count reported.
6. **Size.** Singles kernel plus both shells at most **24 KB** (the prototype has no signed or
   staged flow; the production target with them is 27 KB).
7. **Sims.** The Rust transpile of the kernel reproduces criterion 1, and a 200-game greedy
   singles arena run is no slower than the current generated sim.

**If it passes:** milestone 2 is the 10-turn doubles replay on `TwoSlotKernel` with the same
criteria scaled (stateless game at most 400k std, arena doubles d1/d2 no slower). Milestone 3
is the signed PvP shell and region recycling. Milestone 4 is the content port in corpus order.

**If it fails on gas but passes equivalence:** the frame, command and resolver libraries are
still usable as the migration target for the incremental list in `PLAN_CLEANROOM_ENGINE.md`
section 7.3, which does not depend on the kernel.

---

## 10. Decisions (2026-12-17)

| # | Question | Owen's answer | Effect on the plan |
|---|---|---|---|
| 1 | Salt width | 8 bytes fine for CPU, too low for PvP; find a middle ground | Section 11. PvP 12 bytes each; CPU a 16-byte seed plus a 2-byte per-turn salt (recommended), or flat 8 bytes |
| 2 | Address-dependent rng | Breaking historical bit-exact replay is fine | Section 15: `RNG_DOMAIN` immutable, new benchmark corpus, parity anchor kept |
| 3 | Parity standard | List every place parity costs gas, with the saving; not committed | Section 14. Nothing in sections 2-9 assumes a divergence except the structural ones marked there |
| 4 | Ceilings | Fine; re-examine effect data width | Section 12. Instance is now id 16, data 30, wide 94 |
| 5 | CPU battles | At least one tx per battle; say what trace it leaves | Section 5.3 trace table |
| 6 | PvP events | One event per turn, usable without calldata | Section 5.1 payloads; +4.1k Mega per turn against the anonymous draft |
| 7 | Region allocation | Client-chosen and reclaimable is fine; allocator can change | Section 4.2 stands |
| 8 | Kits | Fine in theory; design mutability | Section 13 |
| 9 | Engine hooks | Drop round-level steps only if compelling | Section 16: keep |
| 10 | Rollout | Full port, old engine only as fallback | Section 17 |

Second round, same day:

| # | Question | Owen's answer | Effect on the plan |
|---|---|---|---|
| 11 | CPU salt shape | Seed design adopted: 16-byte seed once per game plus a strictly increasing 2-byte salt per turn | Sections 5.3 and 11.3; the flat 8-byte fallback is dropped |
| 12 | Stage-then-drain | Keep it | Sections 4.1 and 5.1: a 16-word buffer ring per region, its entry points and code are in the estimates |
| 13 | Third-party kits | Disallowed for now; `publishKit` gated; clarify the 1,024 cap; evaluate 11/5 | Sections 13.8 and 13.10: first-party only, cap is kit versions, split stays 10/6 |
| 14 | Parity on items 6-8 | Aim for parity, not a hard requirement | Section 14.1 |
| 15 | Move positions and mutability | 16 positions per mon, never reclaimed; all numeric tunables are registry data; snapshots keep start-time data | Sections 2.3, 3.2 and 13.2-13.5: 64-bit move records, `STATIC_M` word, params words, record carried in the CALL word |

Layout changes that followed from these, already applied above: mechanic id 12 to 16 bits
(kit 10, local 6) everywhere it appears; effect data 34 to 30 bits; boost sources three per word
to two per word with today's exact lane format. From the second round: static data is two
words per mon (`STATIC_S`, `STATIC_M`); a move is a 64-bit record holding every tunable; the
region grows to 96 words with a staged-turn ring. Against the first revision this adds two cold
reads to a PvP singles turn (+4.2k), about 55k to a PvP start and about 20k to a CPU game.

---

## 11. Salt widths

### 11.1 What a salt does

**PvP.** The committer sends `H(move, salt, extra)` to the revealer off chain. The revealer
signs their own move and salt over that hash. The committer then submits everything. Turn rng
is a hash of both salts.

- *Hiding.* Between receiving the hash and signing, the revealer can try to brute-force the
  committer's preimage. The move space is about 2^10 (index and useful `extraData`), so the
  work is about `2^(salt bits + 10)` hashes inside one turn timer. If it succeeds the revealer
  sees the committer's move and can also grind their own salt to steer the rng.
- *Binding.* The committer would need two preimages with one hash. That is a collision on a
  256-bit hash and does not depend on salt width.
- *Unpredictability to the committer.* The committer commits before seeing the revealer's
  salt, so needs to guess it: `2^-bits`.
- *Uniqueness.* Random salts repeat by birthday after about `2^(bits/2)` turns. A repeat is
  harmless here because the signature binds the turn id and the handle, but the commit hash
  itself has no domain separation, so a precomputed table over salts works across all battles.
  Wider salts are the defence.

| Salt bits | Hiding work per turn | Table attack (2^40 entries) hit rate | Verdict |
|---:|---:|---:|---|
| 64 | 2^74 | 2^-24 per turn | out of reach in real time today, thin margin, no headroom |
| 96 | 2^106 | 2^-56 | comfortable |
| 104 (today) | 2^114 | 2^-64 | comfortable |
| 128 | 2^138 | 2^-88 | more than the signature scheme's own strength needs |

**CPU games.** The player supplies every salt and the CPU salt is 0. There is no opponent to
hide from and nothing to bind. The player can already choose salts with full knowledge of the
outcome, at any width. Width buys no protection against grinding; if grinding CPU outcomes ever
matters, the fix is a different rng source, not wider salts. The salt's only jobs are to seed
the turn rng and to be unique per turn.

### 11.2 Options and gas

Per PvP turn, both salts, at 176 per byte:

| Option | Bytes | Mega gas | Against today |
|---|---:|---:|---:|
| 13 + 13 (today) | 26 | 4.6k | |
| 12 + 12 | 24 | 4.2k | -0.35k |
| 12 committer + 8 revealer | 20 | 3.5k | -1.1k |
| 16 + 16 | 32 | 5.6k | +1.1k |
| 8 + 8 | 16 | 2.8k | -1.8k |

A per-battle seed does not help PvP. The chain resolves each turn, so each turn's salt must be
in that turn's calldata whether it is fresh or the next link of a pre-committed hash chain.

Per 27-entry CPU game:

| Option | Salt bytes | Mega gas | Against today |
|---|---:|---:|---:|
| 13 per turn (today) | 351 | 61.8k | |
| 8 per turn | 216 | 38.0k | -23.8k |
| 6 per turn | 162 | 28.5k | -33.3k |
| 4 per turn | 108 | 19.0k | -42.8k |
| 16-byte seed + 2 per turn | 70 | 12.3k | -49.5k |
| 16-byte seed + 1 per turn | 43 | 7.6k | -54.2k |

### 11.3 Recommendation

- **PvP: 12 bytes for both players.** 96 bits is comfortable on every count above, one width
  keeps the signing code and the event word simple (two 96-bit salts and the moves fit one
  word), and the asymmetric option saves only 0.7k more. The whole PvP question is worth about
  1% of a turn; correctness margin should decide it, not gas.
- **CPU (adopted): a 16-byte seed once per game, plus an explicit 2-byte salt per turn that
  must be strictly increasing** (one compare per entry). The effective per-turn salt is
  `seed || turn salt`, 144 bits, full-width and unique by construction. 12.3k Mega of salt
  calldata per 27-entry game against 61.8k today.

---

## 12. Effect data width

### 12.1 What current mechanics store

Bits used today as written, and the minimum after repacking for the new frame:

| Mechanic | Today | Why | Repacked |
|---|---:|---|---:|
| Adaptor | 256 | stores the damage source (a full move word) | 17: source as mechanic id or (lane, move lane), plus a set bit |
| Somniphobia | 256 | two 16-bit lanes plus a role marker at bit 255 | 15: two (stack 4, duration 3) lanes and the marker |
| Sleep (global KV value) | 168 | its own address plus mon index | 0: a marker instance |
| Q5 | 131 | fields parked at bits 0, 64, 72, 128 | 9 |
| Chain Expansion, Initialize | 129 | two fields at bits 0 and 128 | 4-5 |
| Burn, Frostbite | 64 | a 32-bit value at bit 32 (I read it as a max-HP snapshot from the apply context; to confirm in the port) plus degree | 2: max HP is in the frame |
| Overclock, Storm | ~24 | caster side, mon, duration | ~12 |
| Old Vengeance | 24 | slot, side, mon | 9 |
| Rise From The Grave | 18 | turns, side, mon | 9 |
| Everything else (Taboo, Panic, Zap, Baselight, Angery, Hard Reset, King's Leisure, fields, KV counters and turn stamps) | 1-17 | counters, indices, one turn id | 1-17 |

Six mechanics exceed 34 bits as written. **None needs more than 17 bits** once fields are
packed tightly and values already in the frame (max HP, the contract's own address) are
dropped. The widest genuine payload in the roster is a turn id (16 bits) plus a flag.

### 12.2 Options

| Option | Inline data | Gas when the extra width is unused | Gas when used | Complexity |
|---|---:|---|---|---|
| A. 64-bit instance, optional second lane ("wide") | 30, or 94 | none; one bit test per instance in the scan | one more lane: a quarter of a word | low: scan skips a lane when the bit is set; tombstones keep their width |
| B. 128-bit instance always | ~95 | half the density: 5-8 live effects take 3-4 words instead of 2, so 1-2 more cold reads (2.1-4.2k) and sometimes one more dirty word (2.9k) per PvP turn | same | lowest |
| C. Side data word referenced from the instance | 30 + up to 256 | none | +2.1k read, +2.9k write per turn that touches it | highest: allocation and freeing of side words, a second validity scheme, another thing for the sims to copy |
| D. Per-mechanic layouts (instance length from kit metadata or a length code) | variable | a length lookup: 2 data bits per instance, or a cold metadata read per kit | proportional | medium-high: generalises A; variable-length tombstones and compaction |

### 12.3 Recommendation

**Option A, with the instance now `id 16 | steps 12 | target 5 | wide 1 | data 30`.**

- The roster needs 17 bits; 30 leaves room and wide gives 94 for third-party content.
- It costs nothing in the common case and a quarter-word when used.
- Mechanic id grew from 12 to 16 bits to support kit versioning (section 13). That took 4 bits
  from data, which the survey shows are not needed.
- A mechanic that needs more than 94 bits is storing something that belongs elsewhere (a
  second instance, or state derivable from the frame). Option C can be added later behind a
  capability bit without changing the instance format, if such a mechanic ever appears.

---

## 13. Kits and mutability

### 13.1 Rules

1. **A kit id names immutable code.** Kit code is never upgraded or destroyed. A new code
   version of a mon's kit is a new kit id, shipped in a new roster version's bundle (13.11).
2. **A mon points at kit ids through its move lanes and ability id.** There is no separate
   "current version" lookup at battle time: the id in the lane is the code.
3. **Local ids are permanent per mon.** A move, ability or private effect keeps its 6-bit
   local id across every kit version of that mon and the id is never reused after retirement.
   They are assigned in the CSVs (a `LocalId` column) and checked by the generator.
4. **Pool positions are permanent per mon: 16 of them, never reclaimed.** A player's
   `moveSelections` bitmap indexes positions, as it does today, widened from 8 to 16 bits.
5. **Numbers are data, logic is code.** Every numeric tunable lives in the registry. A kit is
   redeployed only when behaviour changes.

### 13.2 Registry catalog, five words per mon

| Word | Contents |
|---|---|
| S | stats 86, ability record 64, unlock level per position 16 x 4, live-position mask 16, catalog revision 8, spare 18 |
| B0-B3 | sixteen pool positions, four 64-bit move records per word (the record of section 2.3, verbatim) |
| params | optional, write-once, one word per `(mon id, position, revision)`; used by kind-3 records |

Battle start reads S and the pool words that contain the selected positions (one or two for a
typical loadout), applies the facet, and writes `STATIC_S` and `STATIC_M`. Those two words are
the snapshot.

Registry storage change: the per-player selection bitmap and the CPU phantom-config field
widen from 8 to 16 bits per mon. Existing 8-bit values zero-extend, so saved loadouts carry
over unchanged.

### 13.3 What each kind of change costs

| Change | Where it lives | Redeploy? | What is written |
|---|---|---|---|
| Mon stats, ability constants | word S | no | one registry word |
| Any move's base power, stamina, type, class, priority, accuracy, effect chance | its record in a pool word | no | one registry word |
| A move's own constants, up to 12 bits (a delay, a charge count, a denominator) | the record's params field | no | one registry word |
| A move's constants beyond 12 bits | a new params word revision, and the record's revision number | no | two registry words |
| Tier 0b descriptor numbers (riders, status parameters) | a new write-once descriptor word, and the record's id | no | two registry words |
| Resolver logic | kit code | yes: new kit id for that mon | one kit deploy (est. 3-6 KB, 31-62M gas), then the pool words that reference it |
| Kernel built-ins (core statuses, damage formula) | kernel | new kernel version | out of scope for content updates |

**How resolvers read their numbers.**

- The kernel puts the acting move's 64-bit record (or the ability's) in the CALL word. The
  resolver reads base power, accuracy, effect chance and its 12 param bits with `FrameLib`
  accessors. The generator rejects a resolver that hard-codes a value the CSV marks tunable.
- An effect created by a move gets its numbers from the move at creation: the resolver copies
  what the effect will need into the instance data. A retune therefore affects new casts and
  not effects already on the field, in CPU and PvP alike.
- A kind-3 record makes the shell load the params word and append it to the calldata.

**Gas of doing it this way.**

| | Cost |
|---|---:|
| Record in the CALL word | 0 extra calldata words; ~30-60 gas per field read (shift and mask against a 3-gas constant push), so ~50-150 gas per resolver call |
| Params word, PvP turn | +2.1k cold read when that move is used, plus one calldata word (~20 gas) |
| Params word, CPU game | 2.1k once per distinct kind-3 move, ~100 per later use |
| Second static word per mon, PvP turn | +2.1k per mon that acts with a move (two in a move-vs-move turn) |
| Start | 16 STATIC writes for two singles teams instead of 8 (+40k on a recycled region); ~20-24 catalog reads instead of ~16 |

The alternative of 128-bit records (all constants inline, no params word) was considered. It
removes the kind-3 path but costs a third static word per mon: about +40k of writes and
+17-34k of reads per PvP start and +25-35k per CPU game, paid by every battle. The params word
is paid only by the moves that need it.

### 13.4 In-flight battles

- **PvP:** the STATIC words written at start hold exact kit ids. Effect instances carry the id
  of the kit that created them. A battle therefore runs on the code it started with, whatever
  the registry says later. The battle pins its roster version, which holds the kit code too
  (13.11), so it runs that code whatever versions are published later.
- **CPU:** one transaction, so the catalog cannot change mid-battle.
- **Descriptors and params words** are the only registry data a running PvP battle reads by
  id, so both are write-once. A retune writes a new one and repoints the record; the battle's
  snapshot still holds the old id or revision. Everything else a battle needs is copied into
  `STATIC_S` and `STATIC_M` at start.

### 13.5 Adding, removing and replacing moves

- **Add a fifth move or an unlockable:** write a free pool position and its unlock level. If it
  needs code, deploy a new kit version containing the old locals plus the new one and repoint
  the lanes. Players' bitmaps are untouched; the new bit is simply available.
- **Tweak in place:** rewrite the lane. Everyone who selected that position gets the new
  version. This is the path for balance changes and reworks of the "same" move.
- **Remove:** set the lane to kind 2. Positions do not shift. At team build the registry masks
  each bitmap with the live-lane mask; if fewer than four moves remain selected it fills with
  the lowest-numbered live, unlocked, unselected lanes. Saved loadouts never fail to resolve
  and never silently change for mons whose pool did not change.
- **Replace with a different move:** retire the old lane and add the new one in a new lane, so
  nobody is handed a move they did not choose. Use in-place rewrite only when that is intended.
- **Capacity:** sixteen positions per mon, never reclaimed; five are used at most today.

### 13.6 Cross-kit references

- Core statuses are kernel built-ins (kit 0) and are referenced by a stable built-in id, so a
  mon kit never needs redeploying because a status was retuned.
- Shared non-core effects (Overclock, Storm, the fields) live in a shared kit. A mon kit that
  applies one hardcodes its mechanic id, so a new version of the shared kit means regenerating
  and redeploying the kits that depend on it. The generator knows the dependency graph and
  does this in one pipeline run.

### 13.7 Deploy pipeline

1. The generator bundles a mon's per-mechanic source files into one kit contract with a
   local-id dispatcher, and emits the catalog words and descriptor words from the CSVs.
2. For each mon it compares the kit's bytecode hash with the deployed kit the registry points
   at. Unchanged code means a data-only update: one or two registry writes.
3. Changed code: allocate the next kit id, regenerate the bundle with the new kit under it, and
   publish a new roster version (bundle runtime code + rows naming the new id; 13.11).
4. Ids, addresses and hashes are generated into the TS and Rust constants in the same run.

### 13.8 Publishing: first-party only for now

- `publishRoster` (kit code included) is owner-gated. Only first-party kits exist.
- The registry records the code hash per kit id, and kits declare their tier at publish, so
  the mechanism a later third-party programme would need is already there. Opening it is a
  policy change plus a decision on how kit ids are rationed (13.10).

### 13.9 Gas impact

- Superseded by 13.11: kit code is in the roster version, the one account a turn already
  touches for its STATIC decodes, so kits add no cold account. In-lane attacks and descriptors
  never call a kit.
- Deriving the roster address is two hashes once per transaction.
- Versioning adds no per-turn cost: no version word, no id-to-address read.
- Battle start reads two or three catalog words per mon (about 20-24 cold reads, ~42-50k, for
  two teams), plus a params word for each selected kind-3 move.
- Every numeric tweak costs one or two storage writes and no deploy. Logic changes cost one kit
  deploy, not a move-by-move redeploy; the whole 15-mon roster is roughly 0.5-0.9B gas across
  15 transactions, each far under the per-transaction cap.

### 13.10 The id split, and what 1,024 caps

**The cap is on kit versions, not on moves or mons.** One kit holds all of a mon's mechanics:
up to 64 local ids covering its 16 move positions, its ability and its private effects. A
5-move mon uses one kit id, not five. A kit id is consumed only when a mon's *logic* changes.
1,024 kit ids is therefore about 200 mons at five logic versions each, or 100 mons at ten.
With numeric tuning now pure data, logic versions per mon should be few.

| Split | Kit ids | Local ids per kit | Reading |
|---|---:|---:|---|
| 10 / 6 | 1,024 | 64 | 16 permanent move positions + ability leaves 47 for effects and retired ids |
| 11 / 5 | 2,048 | 32 | 16 permanent move positions + ability leaves 15 for effects and retired ids, for the life of the mon |

**Recommendation: keep 10 / 6.**

- Local ids are permanent and per mon, so a mon that runs out has no relief short of a new mon
  id. With 16 positions reserved, 15 spare is uncomfortable: several current kits already use
  two or three private effects, and Somniphobia runs two roles from one contract.
- Kit ids have relief the local ids lack. Shared and built-in kits aside, versions are consumed
  slowly, third-party publishing is closed, and if the space ever runs short a later kernel
  version can widen the kit id by a bit at the cost of one bit of effect data (30 to 29) and
  one bit of record params.
- If Owen expects many more than 200 mons with frequent logic rewrites, the better fix is a
  17-bit id (11 / 6) now, paying those two bits up front, not 11 / 5.

---

### 13.11 Kit code lives in the roster version (2026-12-17)

Supersedes the per-kit CREATE3 deployment of 3.1, 13.7 and 13.9.

- **One contract per roster version:** `[KitBundle runtime code | row n-1 | ... | row 0 | row count]`
  (TeamDescLib, published by `CleanroomCatalog.publishRoster`). A battle pins its version in P0,
  so it pins its kit code with its rows. A rebalance is a new version with new rows; a kit upgrade
  is a new version whose bundle holds the new code under a new kit id and whose records name that
  id. Versions in flight and old replays keep theirs (`RosterVersioning.t.sol`).
- **Data placement:** the rows follow the code and are found from the end of the contract, so the
  bundle can be any length. A roster handle is the address with row 0's code offset in bits 160+
  (one EXTCODESIZE per transaction, which is also the cold touch); EXTCODECOPY and STATICCALL take
  address operands mod 2^160, so the handle is used as the address. Row r is at row0 - r * ROW_BYTES.
- **Dispatch:** the kernel puts the kit id in CALL bits 246-255 (`Cmd.withKit`) and STATICCALLs the
  frame's roster handle. The bundle (`kits/KitBundle.sol`, generated from `kits/KitIds.sol`) is a
  binary tree of `k < mid` tests over the kit ids, about four per call, with a bound check only on
  its rightmost path. Solidity has no computed jump, so a jump table would need hand-written entry
  code that addresses compiler-internal labels.
- **Composition:** kits are abstract contracts with `_resolve<Mon>(c, o)`, inlined into the bundle.
  The fallback allocates the one output buffer and passes it down: a resolver that returned its own
  `Out` cost a second allocation and zeroing per call (about 180 gas a call more than a standalone
  kit, which is why an earlier bundle made CPU games 2.9% worse). Now a call costs about 90 gas more
  than a standalone kit (the dispatch tree), against 2,600 per distinct kit a transaction no
  longer pays cold.
- **Cross-kit calls:** a kit asking another kit's hook (Xmon's dynamic-stamina query) STATICCALLs its
  own address: same bundle, warm.
- **Bundle parameters:** a bundle is published from its runtime code, so kits have no immutables or
  constructors. Per-bundle values are virtual pure functions (Tinderclaws' rng domain); the tests'
  `ParityKitBundle` overrides them for the legacy parity anchor.
- **Gas** (default profile, std / Mega; before = per-kit contracts): PvP corpus 88,551 / 134,459 to
  84,083 / 129,990 per turn; doubles PvP corpus 145,544 / 215,587 to 138,009 / 208,046 per turn;
  singles CPU corpus 738,160 to 724,258 per game; doubles CPU corpus 1,097,151 to 1,083,278 per
  game; PvP starts +144 (the handle's offset arithmetic in eight decodes).
- **Both paths:** CPU games (stateless) and PvP use the same mechanism. Across the corpora, a CPU
  game touches 4-9 distinct kits (singles mean 7.0, doubles 7.4) over 47-315 kit calls, and every
  game got cheaper; a PvP turn touches 0-5 (mean 1.7: 0 in 6% of turns, 1 in 36%, 2 in 42%, 3 in
  14%, 4+ in 2%).

## 14. Where exact parity costs gas

Ideation only. Nothing here is adopted. "PvP turn" savings are per transaction; "structural"
means the divergence is what lets a word disappear, so parity would cost about 5k per PvP turn
(one more cold read and one more dirty word) or a wider layout.

| # | Current behaviour | How the new engine would diverge | Saving | Visible to players? |
|---|---|---|---:|---|
| 1 | Address-dependent rng (Tinderclaws) | rng domain is the mechanic id | none; required by kits | outcomes differ from old replays only (decided) |
| 2 | HP delta is a signed int32; the Engine does not clamp, mechanics do | `hpLost` is 14 bits unsigned, clamped at 0 and at max HP in the kernel | structural | only if a mechanic relied on overheal or on HP below zero; none is meant to |
| 3 | Stamina is a signed delta from base | absolute 0-15, clamped | structural | only if stamina could go below zero or above 15 |
| 4 | The five stat deltas are stored per mon | effective stats folded from sources when a mon becomes active | structural: removes a word per boosted mon; fold costs ~0.3-0.6k per activation | no, if the fold reproduces the single-divide math; to prove by fuzz against `StatBoostLib` |
| 5 | Three effect lists (global, p0, p1), 63 per mon | one list, 63 lanes per battle | structural: 16 slots to ~2 in the replay | only at the cap |
| 6 | Effect pass order: global, priority mon, other mon | same order by three filtered scans of the one list (parity kept) or one scan in insertion order | ~1-1.5k per turn for the single scan | yes, when a global and a mon effect interact in the same step |
| 7 | A mechanic reads state between its own writes via callbacks | resolver sees the frame at call time; a continuation re-calls it with the result | parity via continuation costs ~1.2k per use; computing from pre-state instead saves that | only for the ~9 moves that react to their own damage |
| 8 | `OnUpdateMonState` fires after each mutation, nested, with compute-all-then-fire for boosts | same, depth-first (parity kept), or queue the hooks until the command batch finishes | ~0.5-1k per affected turn and ~0.5 KB of code | yes, in battles with such listeners; rare |
| 9 | Global KV with timestamps and a freshness gate | marker instances and instance data | structural: 5 slots in the replay, ~25k per batched game | no; client views change |
| 10 | `lastExecuteTimestamp` is 40-bit absolute | 16-bit seconds since start | structural | no; view changes |
| 11 | Stage-then-drain PvP buffer alongside submit-and-execute | **decided: kept**, no divergence | (would have been a 16-word ring and ~2-3 KB of code) | |
| 12 | Boost stacks up to 127 per source | three sources per word with a 15-stack cap | up to 2.1k on turns with three or four live sources | yes for stacking abilities; **not recommended**, and the plan keeps 127 |
| 13 | Round-level engine hooks | drop them | ~70 gas per turn (section 16) | no; **not recommended** |
| 14 | Burn and Frostbite snapshot a value at apply time | read max HP from the frame each tick | ~30 data bits; nothing per turn | no, while max HP cannot change in battle |
| 15 | Per-turn salts of 104 bits | **decided:** 96 bits in PvP; seed plus 2-byte turn salt in CPU games | 0.35k per PvP turn; ~50k per CPU game | no |
| 16 | `getBattle` and the per-field getters | a view contract that decodes the frame | ~10-15 KB of kernel code not deployed | client and indexer ABI only |

Kept exactly, at no meaningful cost: `tempRNG == 0` on forced-switch turns, the accuracy and
effect-chance rng correlation, mon-local-only `PreDamage`/`AfterDamage`/`AfterMove`, KOs not
cancelling later 2-slot actions, game-over decided at the KO site, the "switched-in mon still
tries its move" behaviour, and the 2-slot per-pick jitter derivation.

My reading: items 2, 3, 4, 5, 9 and 10 are the ones the layout depends on, and all are either
invisible or visible only at a cap.

### 14.1 Stance on the behaviour-changing items (6, 7, 8)

Owen's direction: aim for parity, not a hard requirement. The plan builds all three to parity
and allows a documented divergence only in these cases:

- **Item 6, effect pass order: no divergence.** Three filtered scans of one in-memory list are
  cheap, and pass order is the kind of thing players and the sims feel.
- **Item 7, continuations:** parity by default. A divergence is allowed where a legacy
  mechanic's mid-sequence read has no gameplay meaning, for example re-reading a value its own
  earlier write fully determines. There the resolver computes from the frame and skips the
  continuation. This changes no outcome, so it is recorded as an implementation note.
- **Item 8, `OnUpdateMonState` nesting:** depth-first by default. Queued order is allowed only
  if depth-first application cannot be compiled within the stack and size targets on solar,
  and then only for hooks fired by multi-stat boost commands, which already use
  compute-all-then-fire today.

Any divergence taken needs: an entry in a divergence table in this plan, a test that pins the
new behaviour and shows the old one, an exemption in the differential fuzzer keyed to that
entry, and Owen's sign-off. The phase 5 exit criterion already reads "no divergence outside
the approved list".

---

## 15. Benchmarks and the parity anchor

### 15.1 Parity anchor for milestone 1

Keep the 27-entry mainnet replay. Both of its teams are Embursa kits, so Tinderclaws cannot be
avoided, but its address dependence can be pinned without forking any logic:

- The new Tinderclaws resolver hashes an immutable `RNG_DOMAIN` where the old contract hashes
  `address(this)`.
- Production sets `RNG_DOMAIN` to the mechanic id. The anchor test deploys the kit with
  `RNG_DOMAIN` equal to the address the old Tinderclaws has in the same test. (Since 13.11 it is
  a bundle parameter, `EmbursaKit._tinderclawsRngDomain`, which the tests' `ParityKitBundle`
  overrides.)
- Everything else in the turn rng (the salts) is unchanged, so the two engines must agree on
  every mon's state after every entry.

The same technique anchors the 10-turn doubles replay for milestone 2.

### 15.2 Replacement benchmark

The mainnet replay stops being a benchmark once kits get production rng domains. Replace it in
two steps:

1. **Fixed-seed synthetic corpus (during the port).** Generated by the Rust arena with pinned
   seeds and the heuristic CPU on both sides, then frozen as fixtures (teams, seed, entries).
   - Ten singles and five doubles games.
   - Chosen so every mon and every Tier 1 mechanic appears at least once, and so the turn mix
     matches recorded play: about 41% move vs move, about 40% involving a switch, under 3%
     rest vs rest.
   - While the old Engine exists, each fixture runs on both engines with pinned rng domains:
     a parity check and a gas A/B in one test.
   - The KPI runner reports per-game and corpus-weighted numbers for the stateless CPU shape
     and the one-tx-per-turn PvP shape.
2. **Recorded games on the new engine (after launch).** A CPU battle's calldata is its replay,
   so any mainnet game becomes a fixture by copying one transaction's input. Add a handful of
   real singles, doubles and PvP games, and retire synthetic fixtures they supersede.

The 27-entry game stays in the repo as the historical anchor until the old Engine is deleted.

---

## 16. Round-level engine hooks: keep

- **Measured today:** with a production-shaped `OnBattleEnd`-only hook attached, the hook costs
  335 gas over five turns (about 67 per turn), because the steps union already gates the
  per-round loops.
- **In the new engine:** the union lives in `P1`, which every turn reads anyway. The gate is
  one bit test, about 30 gas per turn. Dropping the round-level steps would save that and
  roughly 0.2 KB of code.
- **Cost of keeping them:** a round-level hook is an external contract that reads engine state,
  so it uses the Tier 2 flush path. That path exists anyway for callback mechanics. A battle
  whose hooks are `OnBattleEnd`-only never takes it.

The saving is about 0.05% of a PvP turn. **Recommendation: keep all four hook steps.**

---

## 17. Full-port plan

Durations are my estimates for one engineer plus agents and are the least certain numbers in
this document. Each phase ends on its stated criteria, not on a date.

| Phase | Work | Done when |
|---|---|---|
| 0. Prototype (weeks 0-2) | Milestone 1 as in section 9 | all seven criteria hold, or the architecture is rejected |
| 1. Kernel and tooling (weeks 2-5) | Complete `SinglesKernel`, full command set, Tier 0 descriptors, kit generator, `LocalId` columns, packed registry catalog, transpiler extensions for frame access and resolver dispatch, the synthetic corpus | every command and hook has a unit test; the Rust and TS sims run the singles corpus bit-identically to the Solidity kernel |
| 2. Content port (weeks 4-9) | All 15 mons, shared effects and fields, in corpus order; `validateMoves.py` updated | every per-mon test scenario passes on both engines with identical per-turn state; zero Tier 2 mechanics; arena no slower |
| 3. 2-slot kernel (weeks 7-10) | `TwoSlotKernel`, `OnComputeOrder` at lock and per pick, multi seats; milestone 2 | doubles replay anchor and doubles corpus identical on both engines; gas criteria scaled as in section 9 |
| 4. Shells (weeks 9-12) | Stateless CPU shell, PvP shell with regions and the signed flow, start and end, events, end record (no results word, section 4.4), reward hook, view contract, Tier 2 path | flow-equivalence, recycled-region hygiene and signature tests green; KPI runner covers every transaction shape in section 5 |
| 5. Pre-production (weeks 12-14) | Differential fuzzing of both engines on random teams and moves; testnet deployment; munch and belch cutover work lands on their branches | a fixed fuzz budget with no divergence outside the approved list in section 14; a full CPU and PvP game played end to end on testnet through the real clients |
| 6. Cutover (weeks 14-17) | Mainnet deploy. CPU singles first, CPU doubles a few days later, PvP singles, then PvP doubles and multi | each flow has run in production for a week with no fallback to the old Engine |
| 7. Retirement (4 weeks after the last flow cuts over) | Matchmakers and the CPU contract stop authorising the old Engine; old Engine, legacy move and effect contracts, commit managers and their tests are deleted from the repo; benchmark corpus re-recorded from real games | no code path can start a battle on the old Engine; the repo builds and tests without it |

**The old Engine as fallback.** From the first cutover until retirement it stays deployed and
authorised, and the clients keep a switch per flow. It is used only if a flow has to be rolled
back. It receives no new content after phase 2 completes: new mons are authored for the new
engine only, which is what bounds the period of double maintenance to phases 2-6.

**Content freeze.** Between the end of phase 2 and cutover, a mon added to the old Engine has
to be ported before cutover. Mons that land during the port (the turn-order field, Rubikid)
join the port queue.

**munch and belch (flagged, not designed).**

- munch: move construction and signing for the new calldata shapes and EIP-712 domain; region
  selection for PvP starts; battle state read through the new view contract; the generated TS
  sim replaces the old one; the hand-written doubles CPU twin is re-derived against it; a
  per-flow engine switch for the fallback window.
- belch: new start, turn and end events; CPU battles keyed by `(player, counter)` and decoded
  from transaction input or the `CpuBattle` event; handle-to-battle-key mapping for PvP;
  both engines indexed during the fallback window.
- Both need the regenerated ABIs, addresses, mechanic ids and EIP-712 metadata from the
  pipeline run in phase 5.

---

## 18. Remaining questions

None blocking. Two points to confirm when convenient:

1. **Id split.** 10 / 6 is recommended (13.10). If the roster is expected to go well past 200
   mons with frequent logic rewrites, say so and the id becomes 17 bits (11 / 6).
2. **Retune semantics for effects already on the field.** As designed, an effect keeps the
   numbers it was cast with, and CPU games are atomic, so this only matters for a PvP battle in
   flight during a balance write, which is covered by the start-time snapshot anyway. Flagged
   only because it is a rule content authors must follow (copy numbers into instance data).


---

## 19. PvP shell: review fixes and game-layer wiring (2026-12-18)

Everything here is implemented in `CleanroomShellBase`, the two engines and the registry's clean-room
section, and tested in `CleanroomPvpShell`, `CleanroomPvpRegistry` and `CleanroomPvpEventReplay`.
Per-turn timeouts and dispute games stay deferred; until then a stuck battle ends by `forfeitPvp` or,
after `MAX_BATTLE_DURATION` (1 hour), `endStalePvp` (p0 credited).

### 19.1 The end hook may fail
`_settlePvp` calls the end hook with a low-level call: a fixed 600,000 gas, no return data copied. A
hook that reverts, burns its cap or returns a megabyte cannot block a last turn, a forfeit or a stale
end; the engine emits `PvpHookFailed(handle)` and carries on. Settlement reverts `NotEnoughGas` unless
the caller left the cap, the 63/64 holdback and 20,000 more, so a hook fails only by its own doing. The
registry's PvP hook (both players human, a first game, every reward slot written fresh) measures about
171k, so the cap is 3.5x. A game-ending (or stale-settling) transaction therefore needs about 630k gas
beyond its own work; `eth_estimateGas` finds it.

### 19.2 A stale battle is settled before its region is reused
`_openRegion` settles an overdue live battle first, as `endStalePvp` would (p0 credited, `PvpEnd`, the
hook, failure tolerated), then checks the region's HDR is unchanged (a re-entrant start from the hook
would have bumped the generation) and overwrites it. Start-time players of the old battle are unknown
(the region keeps a pair hash), which only matters to rewards, and a timeout grants none.

### 19.3 A failing staged batch cannot wedge a battle
Kernel reverts (`TooManyEffects`, `TooManyBoosts`, `Unsupported`, `KitCallFailed`) are the kernel's
to bound. The shell's policy:
- A turn submitted and run directly (`submitTurnAndExecute`, the compact entry) that fails **reverts the
  transaction**: nothing is staged, logged or moved, and the players sign something else or forfeit.
  No catch, so the happy path pays nothing for the policy (the signed singles corpus moved 86,831 to
  86,740 std per turn over the whole series, selector included).
- Staged turns run in a catchable **self-call** (`drainBuffered`, callable only by the engine itself),
  used by `executeBuffered` and by a submit that finds staged turns. If it fails, the **whole staged
  batch is dropped**: the count is cleared, `PvpTurnsDropped(handle, turnId, count)` is emitted, and the
  battle stays exactly where the last executed turn left it. The players re-sign from `turnId`
  (signatures are bound to turn ids, so the dropped later turns cannot run out of order). A submit that
  found a failing batch drops it and returns without running its own turn.
- A caller cannot make a good batch look failed by starving it: a failure counts only if the failed call
  left at least 1/8 of the gas it started with (an out-of-gas call keeps about 1/64), else the
  transaction reverts `NotEnoughGas` and the batch stays staged. Settlement (hook) is outside the
  self-call so a shortfall there cannot masquerade as a failure either.
- A deterministic reverter reachable from the state itself (not from the turn) keeps dropping; the
  players forfeit or the stale end applies. This is the residual until timeouts exist.
Cost: none on the direct path; a drain pays one extra call and the submit-on-staged path an extra
header read (the 3-turn stage-then-drain test measures 177k for the three stage txs and 224k for the
drain; staging no longer logs).

### 19.4 Signatures bind the battle
The signed `battleKey` of `DualSignedReveal` / `DualSignedSlotReveal` is no longer the handle but
`bytes32(handle | startTimestamp << 40)`, `startTimestamp` being the block timestamp of the start
transaction (HDR bits 178-217, which the turn already loads: zero extra SLOADs). After 65,536 starts in a
region an old battle's signature does not verify in the new one. Clients sign the new key; they read the
timestamp from the `PvpStart` transaction's block.

### 19.5 Bounds, offers, records
- Starts require `regionIndex < 2^24` (`BadRegion`); a handle longer than 40 bits names no region.
- Offers carry a signed `uint64 deadline` (last timestamp p1 may submit; `OfferExpired`):
  `PvpOffer(address p0,address p1,uint16 p0Team,uint16 p1Team,address endHook,uint64 nonce,uint64
  deadline)`, and `DoublesOffer(...)` likewise. `cancelOffers(newNonce)` raises the caller's nonce (must
  rise, at most `2^64-1`), voiding every open offer below it (`OffersCancelled`).
- A turn record is emitted **when the turn runs**: a direct turn in its own transaction, a staged turn
  as the drain reaches it. Staging logs nothing (the staged turn is in the stage transaction's calldata
  and the ring); a dropped batch or a turn submitted after a game-ending drain logs nothing.
- `PvpStart(uint256 indexed handle, uint256 p0AndVersion, uint256 p1, uint256 desc)` (both engines,
  emitted by the region writer): p0 in bits 0-159 and the roster version in 160-175 of word 0, p1, and
  the match descriptor (p0's four mon descriptors low, p1's high). With the version's published rows
  the descriptor rebuilds both teams as they were, so a battle replays from its logs alone
  (`CleanroomPvpEventReplay` edits the players' teams between game and replay).
- `CpuBattle(player, packed, desc)`: `packed = winner side 1 | entries 16 @1 | team index 16 @17 |
  roster version 16 @33 | KO bitmap 8 @49 | turn id 16 @57 | seed low 64 @73`.
  `DoublesBattle(player, packed, desc)`: `winner+1 2 | turns 16 @2 | team indices 32 @18 | KO bitmap 8
  @50 | turn id 16 @58 | roster version 16 @74`.

### 19.6 Game-layer wiring and the roster-version policy
- **Production start**: `startPvpRegistrySigned` / `startDoublesRegistrySigned` take a `RegistryOffer`
  (`PvpRegistryOffer(address p0,address p1,uint16 p0Team,uint16 p1Team,uint64 nonce,uint64 deadline)`,
  `DoublesRegistryOffer(...)`; the registry is the hook, there is no `endHook`).
  `GachaTeamRegistry.getPvpMatchDesc` returns `(rosterVersion, descriptor)` for two live human teams
  (liveness as the legacy `getTeams`; ownership was enforced when the team was written; CPU accounts
  refused `CpuInPvp`). `getCpuMatchDesc` is the CPU twin (`getPackedMatch` is gone: the engine decodes).
- **One current version**: the registry's `setCleanroomRoster(publisher, version)` names the roster new
  battles use. Teams are stored as version-free mon ids plus the player's facet and move-selection
  state and resolved against that version at start, so a rebalance reaches every team; a battle in
  flight keeps its version. `CleanroomCatalog` remains a test stand-in (it still pins a version per
  team for the replay/CSV rosters) and is still the roster publisher.
- **Rewards**: the registry's `onBattleEnd` calls back `getBattleEndContext` and the mon-state views on
  the calling engine. A registry battle's `R_HOOK` word is `registry | REGISTRY_FLAG @160 | p0 team @176
  | p1 team @192`; at settlement the engine publishes a transient snapshot keyed by the handle (the
  CPU shells do the same with their game key) and the views revert `NoSettlement` for any other key.
  Catalog battles never set the flag, so a custom hook (or the registry named as `endHook`) cannot get
  reward context for teams that were not registry teams. `executeBuffered(handle, p0, p1)` now names the
  players (checked against the pair hash) because a game-ending drain needs them; the registry accepts
  the doubles engine via `setCleanroomEngine`. Doubles CPU games against the registry:
  `playDoublesRegistry` / `playDoublesRegistryPacked`.

### 19.7 MegaETH calldata
- The compact entries' selectors have three zero bytes (a zero byte is 44 Mega, a nonzero 176): `turnStUVA1()`
  = `0x0000009b` (was `submitTurnCompact`), `slotTviqK1()` = `0x000000dd` (was `submitSlotTurnCompact`),
  mined offline (3 zero bytes is the most that fits two distinct entries: 4 would be one value). Worth
  396 Mega and 39 std per turn. A selector-less entry would make every call ambiguous with the
  fallback and the other entries and is not offered. The CPU compact entry (`playCpuGamePackedCompact`)
  keeps its name: 396 of ~860k is 0.05%.
- Clients should draw singles salts below 2^96: the top salt byte of each half is then zero, saving 2
  nonzero calldata bytes per turn: 264 Mega, 24 std (arithmetic; a corpus A/B is dominated by the
  different games the changed rng produces). Doubles' side word is already full (80-bit salt), nothing to
  save there. The engine accepts any salt below 2^104.
