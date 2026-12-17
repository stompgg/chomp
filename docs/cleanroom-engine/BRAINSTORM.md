# Clean-room engine: how low can gas go?

> **Historical.** The first-principles analysis written before the plan. Its baseline and estimates
> are of that date; [ARCHITECTURE.md](ARCHITECTURE.md) is the plan, and the benchmarks in
> [README.md](README.md#benchmarks) measure the engine as built.

Written 2026-12-16 against HEAD `3dad754` (feat/withering-field), solar optimized profile.
Sections 1-6 were written **before** reading any `PLAN_*.md`, `docs/engine-gas-audit*`,
`docs/gas-experiments*` or `GAS_AUDIT*`. Section 7 records what changed after consulting them.

Units: "std" = standard EVM gas as forge reports it per transaction. "Mega" = the same
transaction at MegaETH prices (60,000 intrinsic, 176/44 per nonzero/zero calldata byte,
4,125 per log topic, 88 per log byte). "Entry" = one batched turn entry; a 27-entry game
includes forced-switch sub-turns.

---

## 1. Measured baseline

### 1.1 Headline numbers (`processing/gas_profile/kpi.sh`)

| Scenario | std gas | per entry/turn | Mega gas | per entry/turn |
|---|---:|---:|---:|---:|
| Singles, mainnet replay, 27 entries, one batched tx, reused key | 1,411,133 | 52.3k | 1,595,713 | 59.1k |
| Same, virgin storage key | 2,206,106 | 81.7k | 2,390,686 | 88.5k |
| Same game, one tx per entry (CPU path, no signature) | 3,416,355 | 126.5k | 4,799,095 | 177.7k |
| Doubles, mainnet replay, 10 turns, one batched tx, reused key | 912,048 | 91.2k | 1,001,888 | 100.2k |
| Doubles floor matrix, batched, all four slots attack | | 88.3k | | |
| Doubles floor matrix, one attack / all rest | | 73.8k / 40.6k | | |
| Singles no-op turn, batched and warm | | 15.9k | | |
| Per-batch fixed cost (1 no-op batch minus floor) | 46,352 | | | |
| Singles send-in turn (batch of 1) | 127,443 | | | |
| PvP built-in flow, 5 turns, one tx each, mock moves | 539,416 | 107.9k | | |
| PvP stage 3 turns / drain 3 turns | 197,831 / 182,510 | 65.9k / 60.8k | | |
| startBattle: cold / warm, CPU team differs / warm, same team | 1,558,011 / 565,736 / 498,527 | | | |
| Engine runtime size | 68,342 bytes | | ~704M deploy gas at 10.3k/byte | |

A whole CPU singles game today is therefore about **2.1-2.2M Mega gas** on a recycled key
(start ~0.50-0.57M std plus its own 39k intrinsic uplift and calldata, plus 1.60M for the
batch). A first-ever key adds ~0.8M to the batch and ~1.0M to the start.

Not measured in this session: doubles one-tx-per-turn, PvP with real mon kits, PvP at Mega
prices. Where those appear below they are derived and marked as estimates.

### 1.2 Per-turn-tx detail (scratch test over the same replay, one tx per entry)

Per entry I recorded gas plus the storage/account tally. Averages:

| | all 27 entries | 13 move-vs-move entries |
|---|---:|---:|
| std gas | 126.5k | 141.2k |
| Mega gas | 177.7k | 193.2k |
| cold SLOADs | 16.9 | 18.2 |
| warm SLOADs | 71.0 | 82.8 |
| value-changing SSTOREs (nz to nz) | 11.6 | 13.3 |
| extra cold accounts (move/effect contracts) | 4.0 | 4.7 |
| call frames | 12.1 | 14.8 |

Range across entries: 55.9k (switch vs no-op) to 208k std (switch-in with ability and burn
activity). No zero-to-nonzero writes on a recycled key except one nz-to-zero at game end.

### 1.3 Where the gas goes: batched singles replay (`trace.sh`, 1,378,455 gas traced)

| Bucket | gas | share | note |
|---|---:|---:|---|
| Pure compute: stack 258.7k, arith 137.7k, jump 131.1k, memory 35.7k | 563.3k | 40.9% | 183,195 opcodes, ~6.8k opcodes per entry |
| SLOAD | 341.6k | 24.8% | 2,296 reads on 87 unique slots; cold first-touches are at most ~183k, the rest is warm re-reads |
| SSTORE | 194.9k | 14.1% | 346 writes on 50 unique slots; 50 x 2,900 = 145k is the floor for this slot set |
| Mechanic frames (code inside move/effect/ability contracts) | 108.1k | 7.8% | 105 legacy boundaries + 20 resolver calls |
| Transient storage | 96.2k | 7.0% | ~960 TLOAD/TSTORE |
| CALL/STATICCALL opcode cost | 37.8k | 2.7% | includes ~10 cold accounts |
| keccak | 30.6k | 2.2% | mapping slots, RNG |
| Logs | 6.0k | 0.4% | one end-of-game event, 533-byte payload |

Storage by kind (census in `MainnetReplayGasTest`): reads / writes / unique slots

- BattleData: 551 / 40 / 2 (one slot re-read ~440 times by the root frame alone)
- Config header: 763 / 71 / 7
- Static team data: 265 / 0 / 32
- MonState: 421 / 156 / 8
- Effects and hooks: 197 / 44 / 16
- Stat boosts: 56 / 18 / 14
- Global KV: 41 / 14 / 5
- 699 of the reads and 171 of the writes happen inside callbacks from mechanics.
- `rootreads.py`: 762 root-frame reads are re-reads of a slot already read or written since
  the last external call.

Top functions by exclusive gas: `_handleMove` 84k, `_writeEffectInstance` 71k,
`_dealDamageInternal` 67k, `_runEffectsCore` 62k, `_executeInternal` 55k, `_addEffectInternal`
55k, `_getMovePriority` 51k, `_addStatBoostWithKey` 46k.

Tx envelope at Mega prices for this batch: intrinsic 60k, calldata ~101k (964 bytes, ~445
nonzero), end event ~62k (2 topics + 608 bytes of ABI-encoded data). That is 223k of 1,596k
(14%), and the event payload duplicates the calldata.

### 1.4 Where the gas goes: one move-vs-move turn as its own tx (141k std, 193k Mega)

| Bucket | std | share of std | Mega | share of Mega |
|---|---:|---:|---:|---:|
| Intrinsic | 21.0k | 15% | 60.0k | 31% |
| Calldata (132 bytes) | 1.5k | 1% | ~14k | 7% |
| Cold SLOADs (18.2) | 38.3k | 27% | 38.3k | 20% |
| Cold accounts (4.7) | 12.2k | 9% | 12.2k | 6% |
| SSTORE (about 8 distinct dirty slots, derived) | ~25k | 18% | ~25k | 13% |
| Warm SLOADs (83) | 8.3k | 6% | 8.3k | 4% |
| Compute, transient, mechanic code, call overhead (derived remainder) | ~35k | 25% | ~35k | 18% |

The two regimes have different drivers. **Batched games are dominated by op count** (compute
plus ~3,600 warm storage/transient ops). **Per-turn transactions are dominated by the number of
distinct slots and accounts touched**, and on MegaETH by the 60k intrinsic.

### 1.5 Doubles

The 10-turn doubles replay does 1,670 reads and 128 writes on only 54 unique slots (25
written). Cold touches plus first-dirty writes are roughly 113k + 72k = 185k; the remaining
~725k (about 80%) is warm re-reads and compute. BattleData alone is read 598 times. Doubles is
an even purer op-count problem than singles: the scheduler and effect passes re-derive
state from storage on every pick.

---

## 2. Floor model

### 2.1 What must change per turn

Singles, move vs move, nothing exotic:

- Turn header: turn id, switch flag, active indices, timestamp. ~64 bits.
- Volatile mon state for the two actives: HP (16 bits is enough), stamina (4-5 bits), KO and
  skip flags. ~24 bits per mon, so all 8 mons fit in 192 bits.
- Optional: effect list changes (status applied, counter ticked), stat boost changes.

So the entire always-touched volatile state of a singles battle fits in **one 256-bit word**
(8 x 24 + 64). Player addresses need two more words (2 x 160 bits), which leaves 192 spare
bits beside them for effects or boosts.

What must be read: that core word, the players (PvP auth), and static data for the two active
mons. A battle-ready static mon fits one word: 7 stats x 16 bits + 2 types x 4 bits + ability
id 16 bits + 4 moves x 24-32 bits of inline word or 16-bit id = 232-248 bits.

### 2.2 Floor for one PvP turn tx, singles

| Item | std | Mega |
|---|---:|---:|
| Intrinsic | 21.0k | 60.0k |
| Calldata: selector, 8-byte battle id, 2 moves, 2 short salts, 64-byte signature, ~100 nonzero bytes | 1.6k | 17.6k |
| Cold reads: 2 header words, 2 static mon words | 8.4k | 8.4k |
| Writes: 1 dirty word | 2.9k | 2.9k |
| ecrecover + EIP-712 hashing | 4.0k | 4.0k |
| Kernel compute: priority, RNG keccak, 2 x (accuracy, damage, type lookup, apply), regen, advance | 3-5k | 3-5k |
| One LOG1 with 32 bytes | 1.0k | 7.3k |
| **Floor** | **~43k** | **~104k** |

Without the event (indexers read calldata) the Mega floor is ~97k. 82% of the Mega floor is
envelope: intrinsic, calldata, signature, log. Nothing in engine design touches that.

A CPU-path per-turn tx has no signature and no need for a log: floor ~36k std, ~80k Mega.

### 2.3 Floor for a batched CPU game, singles, 27 entries

In one transaction the whole game can run in memory. Warm storage and transient storage both
cost 100 per op; memory and stack cost 3. The floor is: read each needed word once, run every
turn on memory, write only what must outlive the transaction.

If the game ends inside the batch, nothing about the battle needs to persist except the
result. If start, play and settle are all in the one tx, not even a team snapshot is needed.

| Item | single-tx game (Mega) | separate start tx + batch (Mega) |
|---|---:|---:|
| Intrinsic | 60k | 120k |
| Calldata: one seed + ~3 bytes per entry, tightly packed | ~20k | ~30k |
| Cold reads: 8 static mon words, 2-4 registry/config words | ~25k | ~45k (read twice) |
| Snapshot/commit writes | 0 | ~30-45k (8 mon words + header, nz to nz) |
| Kernel compute, 27 x 3.5k | ~95k | ~95k |
| Result write + small log | ~10k | ~10k |
| **Floor (no external mechanics, excluding reward hook)** | **~210k** | **~330-350k** |

That is ~8k per entry all-in against 59k today, or ~3.5k marginal per entry against 52k.

### 2.4 Minimum cost of an extension point

- Warm STATICCALL with a packed context in and a packed command out: 100 + ~300-600 of ABI and
  memory work + the mechanic's own body (a few hundred gas if it is pure bit math). Call it
  0.8-1.5k.
- First touch of a distinct contract in a tx: +2,600. Unavoidable per distinct address, so the
  number of distinct addresses per turn matters in per-turn mode.
- A data-only descriptor carried in an already-loaded word: ~0.3-1.0k of interpretation, no
  call, no cold access.

A typical turn in the replay has ~4 mechanic invocations per entry (burn-heavy game). The floor
"with extensibility" therefore adds roughly 2-5k per entry batched, and 5-10k per turn tx (two
cold kit contracts).

### 2.5 Doubles floor

Four actions per turn, four static mon words, a scheduler pass. Marginal batched floor
~8-10k per turn with no external mechanics; per-turn-tx floor ~50k std / ~112k Mega for PvP.

---

## 3. A realistic clean-room design and its biggest levers

Saving ranges are against the measured baselines: batched singles replay 1,411k std (1,596k
Mega) and move-vs-move per-turn tx 141k std (193k Mega). The levers overlap, so they are not
strictly additive; the combined range is in section 5.

### Lever 1: mode-specialised kernel on an in-memory frame (compute)

Pure compute is the largest batched bucket: 563k, 21k per entry, 6.8k opcodes per entry. A
no-op turn costs 15.9k warm, where the work actually required (one keccak, a regen, an
increment) is ~1.5-2.5k.

Design: one turn function per mode family (singles, 2-slot) that decodes the core word and the
active static words to stack/memory once, runs the whole turn on locals, and re-encodes once.
No storage-pointer struct accessors in the hot path, no generic list scans when the step-union
says nobody listens, one precomputed turn context instead of re-deriving actives, KO bitmaps
and effect counts at each step.

- Assumption: solar-compiled Solidity with a little assembly reaches 6-10k per entry including
  mechanics, against 21k compute + 3.6k transient today.
- Batched saving: **300-400k per game (21-28%)**.
- Per-turn tx saving: **15-20k (11-14% std, 8-10% Mega)**.
- Doubles: the gain is larger. 88k per all-attack turn to an estimated 14-20k.

### Lever 2: load once, commit once (warm storage traffic)

Today: 2,296 SLOADs, 346 SSTOREs and ~960 transient ops on 87 slots. Minimum for the same
slot set: 87 loads, 50 commits.

Design: the frame from lever 1 is the only working copy. Words are loaded lazily on first
touch, marked dirty, and committed at the end of the transaction (not the end of the turn). In
a batch that reaches game over, mon state and effect words are not committed at all.

- Assumption: extensions do not read engine storage through callbacks mid-turn (lever 4), or
  the frame is flushed only around the rare legacy-style call.
- Batched saving: ~2,200 warm reads + ~300 redundant writes + ~960 transient ops, about
  **330-360k per game (23-25%)**.
- Per-turn tx saving: 83 warm reads + ~35 transient ops, about **10-12k (7-8% std)**.

### Lever 3: state layout that minimises distinct slots (cold and first-dirty traffic)

This is the dominant lever for per-turn transactions: 18.2 cold SLOADs + ~8 dirty slots cost
~63k of 141k.

Layout:

| Word | Contents | Per-turn traffic |
|---|---|---|
| H0 | p0 address, turn id, flags, actives, timestamp, winner, mode, counts | read, write |
| H1 | p1 address, volatile mon state for all 8 (or 16 in two words for 8-mon sides) | read, write |
| S[side][mon] | static mon: stats, types, ability id, 4 move words/ids | read for actives only |
| E[n] | effect instances, 4 per word: mechanic id 16, target 8, data 40 | read if any live; write if changed |
| B[n] | boost sources for actives, 4 per word: source id 12, perm flag, 5 x 8-bit lanes | read/write only when boosts exist |
| K | small per-battle KV lanes folded into effect data where possible | rare |

Compared with today: static mon 6 slots to 1; MonState 8 slots to 1 (shared with H1); effect
instance 1-2 slots each to a quarter slot; boost source 1 slot each to a quarter slot; move
decisions and salts not stored at all on the direct-execute path.

- Per-turn tx: 18 cold reads to 5-7, ~8 dirty slots to 2-3. Saving **40-48k per turn
  (28-34% std, 21-25% Mega)**.
- Batched: unique slots 87 to ~20, written 50 to ~6. Saving **~250-280k per game (18-20%)**.
- Virgin-key penalty (795k today) shrinks to ~10-15 words x 20k = 200-300k, and keeper bits
  keep recycled words nonzero as they do today.
- Assumption: stats fit 16 bits and effect data fits 40 bits for the common case, with an
  overflow word for the rare effect that needs more.

### Lever 4: extension ABI of frame in, commands out, in three tiers

Today most mechanics are called with a long argument list and then call back into the Engine
for reads and mutations. Each callback costs a call, selector dispatch through a 68 KB
contract, an auth/transient check and fresh storage reads; it also forces engine state to be
in storage at every boundary, which is what blocks levers 1 and 2.

Design:

- **Tier 0, descriptors.** A move/effect is a packed word the kernel interprets (damage,
  accuracy, type, class, priority, chance-to-apply effect id, self/target stat lanes, heal,
  recoil, stamina). Lives inside the static mon word or a small shared table. No call. This is
  today's inline move word, widened to cover statuses and simple riders. Cost 0.3-1.0k.
- **Tier 1, pure resolvers.** `resolve(hookId, packedFrame..., data, rng) returns (commands,
  newData)` via STATICCALL. The mechanic receives a read-only compact frame (both actives'
  stats, HP, stamina, statuses, the current move words, damage in flight) so it needs no
  getters. It returns a short list of command words that the kernel applies, so lifecycle hooks
  still fire for damage, status and switches. A continuation flag covers "act, then react to
  the result". Cost 0.8-1.5k warm.
- **Tier 2, escape hatch.** A mechanic that really needs arbitrary engine access gets a normal
  call; the kernel flushes the frame to transient storage before and reloads after. Pay for
  what you use.

Also:

- **One kit contract per mon** (4 moves, ability and its private effects behind one address,
  dispatched by a small id). Shared statuses are Tier 0. Distinct cold accounts per singles
  turn go from 4.7 to at most 2.
- **Deterministic mechanic addresses** (CREATE2 from a registry salt, or the address stored in
  the static mon word) so no id-to-address SLOAD is needed.

Savings:

- Batched: mechanic frames + call cost + callback-attributable engine work are roughly
  250-280k today; target 70-110k. Saving **150-200k per game (11-14%)**.
- Per-turn tx: ~7k from cold accounts + 6-10k from callbacks, **13-17k (9-12% std)**.
- The larger effect is indirect: this ABI is the precondition for levers 1 and 2.

### Lever 5: CPU game shape and battle start

Start costs 499-566k warm (59 engine SSTOREs, 60 registry SLOADs, 98 cold SLOADs in total), a
quarter of a CPU game.

- **Option A, single-tx CPU game.** `playGame(teams ref, seed, moves[])` does start, every
  turn and settlement in one transaction on a memory frame. No snapshot, no battle storage, no
  recycled keys to strand. The chain still resolves every turn. Cost of start collapses to
  registry reads (~17-35k if the registry serves one packed word per mon) plus result.
  Saving **430-500k per game std, plus one 60k Mega intrinsic** (about 22-25% of a 2.2M game).
  Assumption: nothing requires the matchup to be committed on-chain before the moves are known.
  The player already controls every salt in a CPU game (CPU salt is 0), so a prior commitment
  adds no fairness. If product wants an on-chain "battle in progress" marker, that is one word.
- **Option B, slim start.** Keep the separate start tx but snapshot one packed word per mon (or
  store a team pointer plus a registry version) and two header words. 500k to roughly
  100-160k. Saving **340-440k per game**.

PvP needs option B regardless.

### Lever 6: calldata and events at MegaETH prices

- Batched CPU calldata is ~101k Mega per game. Each entry carries a 13-byte salt. Deriving
  per-turn randomness from one 32-byte seed (`keccak(seed, turn)`) and packing entries as bytes
  instead of `uint256[]` cuts it to 20-30k. Saving **65-80k per game**. Assumption as in lever
  5: per-turn salts buy nothing when one party supplies them all.
- The end-of-game event re-emits every turn (608 data bytes, ~62k Mega). The same bytes are in
  the transaction input. Emitting one topic plus the winner saves **~50k per game**.
- PvP per turn: 8-byte battle id instead of a 32-byte key (-4k), 8-byte salts instead of 13
  (-1.8k), a one-topic anonymous event instead of two topics (-4k). **8-12k per turn (4-6% of
  a ~200k Mega turn)**.

Together about 115-130k per CPU game (7-8% of the Mega batch), nearly free to implement, but
they need indexer changes.

### What I would not do

- **Delegatecall modules for third-party code.** Same gas as a STATICCALL resolver once state
  is a memory frame (memory is not shared across delegatecall either), with total-trust
  semantics. Fine only for core-team modules used to split the kernel under the deploy cap.
- **Static data in calldata with a stored hash.** At 176 per nonzero byte a 32-byte word costs
  5.6k in calldata against 2.1k as a cold SLOAD.
- **Transient storage as the working copy.** It costs the same 100 per op as warm storage; it
  only helps for values that must cross a call boundary and die with the transaction.

---

## 4. The price of extensibility

### 4.1 Today

Batched singles replay (1,378k traced):

| Component | gas | share |
|---|---:|---:|
| Code inside mechanic contracts | 108k | 7.8% |
| CALL opcodes incl. cold accounts | 38k | 2.7% |
| Engine work inside callbacks: 870 storage ops, dispatch, auth, ABI (estimate) | 110-140k | 8-10% |
| Generic per-instance storage: effect slots (16), boost-source slots (14), KV (5), about 35 x ~5k | ~175k | ~13% |
| Root-frame re-reads forced by call boundaries (part of the 762 re-reads) | 40-60k | 3-4% |
| **Total** | **~470-520k** | **~34-38%** |

Per-turn tx (141k std): cold accounts 12k, mechanic code and calls ~6k, callbacks ~6-10k,
per-instance effect/boost slot traffic ~12-15k. About **36-43k, 25-30% std, 19-22% Mega**.

Doubles replay was lighter on mechanics (44 boundaries in 10 turns, 142 callback reads); I
estimate 15-20% there. Doubles pays mostly for its own scheduler.

So roughly a third of batched gas is the price of how extensibility is implemented today. The
other two thirds is kernel overhead that has nothing to do with extensibility.

### 4.2 In the clean-room design

| Model | Warm cost per invocation | Cold surcharge per tx | Keeps state in memory | Expressiveness |
|---|---:|---:|---|---|
| Tier 0 descriptor | 0.3-1.0k | 0 if in the mon word | yes | fixed op vocabulary; covers most attacks, statuses and stat riders |
| Tier 1 frame in, commands out | 0.8-1.5k | 2.6k per distinct contract | yes | anything computable from the frame, expressed as kernel commands |
| Tier 2 callback | 3-10k | 2.6k + flush/reload ~1-2k | no | everything the Engine API allows |
| Delegatecall module | 0.8-1.5k | 2.6k | yes | everything, with full trust |

Expected price in the clean-room: 2-5k per entry batched (of 9-14k, so 20-35% of a much
smaller number) and 6-10k per turn tx (about 10% std, 6% Mega).

**Most extensibility per gas: Tier 1.** It costs within ~1k of an interpreted descriptor,
needs no core change for a new mechanic, and does not force state into storage. Tier 0 is a
pure optimisation for the high-volume common shapes. The honest limit is that a truly new
hook point or a new primitive command needs a kernel change. A turn-order-reversal field
fits as a Tier 1 global effect on a "priority" hook, or as a rule bit in H0 if it is common.
Keeping the command set small and general (damage, heal, stat lanes, add/edit/remove effect,
switch, set flag, set KV lane, modify in-flight value) makes kernel changes rare.

---

## 5. Bottom line

| | Today (measured) | Floor | Realistic clean-room | Reduction |
|---|---:|---:|---:|---:|
| CPU singles game, batch only, std | 1,411k | ~130k | 250-400k | 72-82% |
| CPU singles game, batch only, Mega | 1,596k | ~210k | 330-480k | 70-79% |
| CPU singles game incl. start, Mega | ~2.1-2.2M | ~0.21M single tx, ~0.34M two tx | 0.40-0.65M | 70-80% |
| Batched marginal per entry, std | 52k | ~3.5k | 7-11k | ~80-85% |
| Per-turn tx, move vs move, CPU path, std | 141k | ~36k | 60-75k | 47-57% |
| Same, Mega | 193k | ~80k | 105-125k | 35-45% |
| PvP turn, Mega (estimate: ~175k derived for mock moves, ~200-220k with real kits) | ~200-220k | ~104k | 125-150k | 30-40% |
| CPU doubles, 10-turn batch, std | 912k | ~120k | 200-300k | 67-78% |
| startBattle, warm, std | 499-566k | ~60k | 100-160k | 70-80% |

On MegaETH a PvP turn can never be cheaper than about 100k because of the envelope; the
engine-controlled part of a PvP turn (about 115-135k today) can fall to about 25-45k.

### Reachable incrementally in the current Engine

1. Calldata and event trims (lever 6): ~115-130k per CPU game at Mega prices. Needs indexer
   changes only.
2. Static mon packing to 1-2 slots: start 500k to ~200-250k, and 4-8k per turn tx.
3. Root-frame caching of the two header words and the active MonStates between call
   boundaries: perhaps 100-200k per batched game, capped by how many legacy boundaries remain.
4. Moving the hot mechanics (burn and other statuses, stamina, common move shapes) onto the
   existing resolver/command path: 80-150k per batched game, and it widens what step 3 can do.
5. One kit contract per mon and fewer distinct addresses: 5-8k per turn tx. Deploy-side only.
6. Single-seed randomness for CPU batches.

My estimate for all of that together: **25-40% off a CPU game (2.2M to about 1.35-1.65M Mega)
and 15-25% off a per-turn tx**.

### Only in a rewrite

1. The memory-frame kernel with load-once/commit-once semantics as the default, which needs
   every mechanic on Tier 0/1 (levers 1 and 2: about half of batched gas).
2. The one-word volatile core, quarter-slot effect instances and packed boost sources (lever
   3). Changing these in place means touching every reader and the off-chain decoders at once.
3. Single-tx stateless CPU games (lever 5A). The entry point could be added today, but while
   state lives in storage it would save little.
4. Separate, specialised singles and 2-slot kernels instead of one engine with both pipelines.

The rewrite's risk is in content migration, not the kernel: every mon kit has to be
re-expressed as descriptors or resolvers, and the TS/Rust transpiled sims have to follow. The
incremental path through item 4 above is also the migration path for the rewrite, since
mechanics moved to commands are reusable as they are.

---

## 6. Assumptions and gaps

- Realistic compute figures (6-10k per entry) are engineering estimates, not measurements. A
  prototype singles kernel on a memory frame running the same 27-entry replay would settle
  them in a day or two and is the first thing I would build.
- Derived, not measured: distinct dirty slots per turn (~8), callback-attributable engine gas,
  PvP at Mega prices, doubles per-turn tx.
- The reward hook at battle end is outside every number here.
- The single-seed and single-tx suggestions change product behaviour (what is on chain before
  the moves are known). They need a decision, not just engineering.
- 16-bit stats and 40-bit effect data are assumed sufficient for the common case.

---

## 7. After reading the earlier plans: what changed

Read after sections 1-6 were written: `PLAN_ENGINE_GAS_REWRITE.md`, parts of
`PLAN_ONCHAIN_BATTLE_KERNEL.md`, `docs/engine-gas-audit-2026-11-02.md` and
`docs/gas-experiments-2026-12-01/README.md`. Sections 1-6 are left as first written. The
measured baseline and the floor model are unchanged. The corrections below are to the
realistic and incremental estimates.

### 7.1 Things the earlier measurements contradict or temper

1. **A partial memory frame in the current Engine is not a win.** The narrow packed-header
   frame A/B measured +0.35% singles and +0.39% doubles even though it removed 183 storage
   ops, because frame plumbing and compatibility reloads cost more than the warm ops saved.
   I listed root-frame caching as an incremental 100-200k. I withdraw that: it belongs in the
   rewrite column, where no mechanic writes storage behind the frame's back.
2. **Command vs callback is worth less per call than I assumed.** Prototype 04 measured a
   returned command at ~0.4k less than a `dealDamage` callback per tick and 3.7-5.6k per move
   turn, and found 36 of the replay's 123 callbacks are reads. Converting every callback was
   put at 36-52k per game. My "engine work inside callbacks 110-140k" in 4.1 is too high;
   40-60k is better supported. That lowers lever 4's direct saving from 150-200k to roughly
   **60-110k per batched game**, and today's price of extensibility from ~34-38% to about
   **28-33%** of batched gas. Lever 4 still matters as the precondition for the frame, and
   the frame-in ABI is what covers those 36 read callbacks.
3. **Kit bundling has a small batched ceiling.** The replay touches 15 callee accounts, so
   one contract per mon saves at most ~18k per batched game. My per-turn-tx figure (4.7 cold
   accounts to 2, ~7k per turn) is per transaction and stands.
4. **Slot-count arithmetic has over-predicted before.** Regrouping config slots delivered
   about a third of the predicted saving. A clean-room layout fixes the slot count by
   construction, so I keep lever 3, but widen the per-turn saving to **30-48k**.
5. **Battle start is mostly outside the Engine.** Of ~564k traced, the registry `getTeams`
   mock is 228k, the matchmaker frame 65k, the team snapshot ~106k and the two permanent
   `battleData` words 40k+. Lever 5's 100-160k target therefore needs registry and matchmaker
   changes too; the Engine-only part is about 150-170k. PvP also needs one permanent result
   word per battle (~22k) because `SimplePM` and the wager flow call `getWinner` later.
6. **Layout choices are constrained by the transpiled sims.** Fixed arrays for effects and
   boosts saved 5.9k but made the regenerated Rust bench ~4.3x slower. Packing effects four
   to a word should copy cheaply, but it has to be checked against the Rust arena.
7. **Refund-based tricks do not help on MegaETH** (refunds are not subtracted from tracked
   compute gas). I proposed none, and this rules them out.

### 7.2 Things the earlier work supports

- Compute at 44-48% of Engine gas and "a turn touches 17.3 distinct slots, writes 7.2" match
  what I measured (41%, 18.2 cold reads, ~8 dirty).
- Single-seed CPU salts were estimated at "possibly 80k or more" on MegaETH; I got 65-80k.
- The kernel plan's own expectation was 20-35% for a hybrid kernel and 50% as an upper target.
  That design kept the complete state committed to Engine storage, kept legacy mechanics, and
  passed state across a contract boundary. Mine differs in three ways that account for the gap:
  no legacy callbacks, no commit of battle state when the game ends in the batch, and a
  rewritten turn pipeline. The third is unproven.

### 7.3 Revised bottom line

Every retrofit measured so far has delivered well under its arithmetic prediction. A clean
room avoids compatibility plumbing, but lifecycle richness (PreDamage chains,
`OnUpdateMonState` reentrancy, effects rewriting the move mid-turn, KO ordering) will add
compute back. I therefore discount the realistic range and keep the section 5 figures as the
stretch case.

| | Today | Likely clean-room | Stretch (section 5) |
|---|---:|---:|---:|
| CPU singles batch, std | 1,411k | 350-560k (60-75% lower) | 250k |
| CPU singles game incl. start, Mega | ~2.1-2.2M | 0.55-0.85M (60-75% lower) | 0.40M |
| Per-turn tx, move vs move, Mega | 193k | 110-135k (30-43% lower) | 105k |
| PvP turn with real kits, Mega (estimate) | ~200-220k | 130-160k (25-40% lower) | 125k |

Revised incremental list for the current Engine, with the frame item removed:

| Step | Saving per CPU game |
|---|---:|
| Seed-derived salts, byte-packed entries, slim end event | 115-130k Mega |
| Start: packed static mon words, skip unchanged writes, pooled key index (prototypes 01-03 measured ~54k + ~22k) | 100-250k |
| Convert remaining callbacks to commands | 36-52k |
| One kit contract per mon | up to 18k batched; ~7k per turn tx |

Total: about **13-20% off a CPU game** (2.2M to roughly 1.75-1.9M Mega) and **8-15% off a
per-turn tx**, down from the 25-40% and 15-25% I wrote in section 5. The rest needs the
rewrite, and the first thing to build is still the prototype kernel in section 6: it is the
only way to find out whether 6-10k of compute per entry is real.
