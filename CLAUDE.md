# CLAUDE.md

## How to Work

**Constraints first, then design.** Before proposing any solution, identify the hard constraints (language semantics, type system, inheritance, runtime behavior). If the approach conflicts with a constraint, don't propose it. Zero band-aid attempts — if it doesn't fit cleanly, the design is wrong. Redesign, don't force.

**Measure before deducing.** When debugging, add one targeted diagnostic and look at the data. Don't build chains of reasoning from assumptions about what the code "should" do. If the first theory doesn't match observations, measure — don't generate more theories from the same unverified premises.

**Fix at the right layer.** Don't patch symptoms. If a fix requires callers to know implementation details, it's at the wrong layer. If the same pattern needs 3+ special cases, the abstraction is wrong.

## Project Overview

**chomp.** (Credibly Hackable On-chain Monster PvP) is an on-chain turn-based PvP battling game inspired by Pokemon Showdown. Built on Solidity using the Foundry framework, it features an extensible battle engine where users can create custom moves, monsters ("mons"), effects, abilities, and hooks.

**License:** AGPL-3.0
**Solidity version:** ^0.8.34

## Quick Start

```bash
forge install        # Install dependencies (forge-std)
forge build          # Compile contracts
FOUNDRY_PROFILE=fast forge test           # Run all tests
FOUNDRY_PROFILE=fast forge test -vvv      # Run tests with verbose output
processing/check.sh                       # Validate move contracts vs CSV + effect bitmaps (no prompts)
```

Both profiles compile with solar (bundled with Foundry); solc is no longer used and the Engine
does not compile under it (stack too deep). The default profile is the optimized via-IR build used
for gas snapshots and deployment. The fast profile disables optimization and build-info, enables
sparse compilation and keeps a separate cache, for correctness iteration on a narrow path:

```bash
FOUNDRY_PROFILE=fast forge test --match-path test/EngineTest.sol
```

Always use `profile.fast` for correctness, regression, and full-suite test gates. Use the default
profile only for explicit gas comparisons and snapshots; the fast profile disables snapshot
emission so an accidental gas-test run cannot overwrite production-profile numbers.

## Repository Structure

```
chomp/
├── src/                    # Solidity source contracts
│   ├── Engine.sol          # Core battle engine (main entry point)
│   ├── IEngine.sol         # Engine interface
│   ├── Structs.sol         # All shared data structures
│   ├── Enums.sol           # All shared enums (Type, MoveClass, EffectStep, etc.)
│   ├── Constants.sol       # Global constants (move indices, battle modes, slots/targeting, sentinels)
│   ├── DefaultRuleset.sol  # Configures initial global effects for battles
│   ├── IRuleset.sol        # Ruleset interface
│   ├── IEngineHook.sol     # Hook interface for battle lifecycle events
│   ├── abilities/          # Ability interface (IAbility.sol)
│   ├── cpu/                # PvE host (on-chain CPU decision-making removed; moves come from the client)
│   │   ├── CPU.sol                # Self-registering matchmaker + one-tx config-and-start bundles
│   │   │                          #   (startBattle / startCustomMultiBattle)
│   │   └── CPUMoveManager.sol     # Relays client-computed CPU moves through the Engine
│   ├── effects/            # Effect system (status effects, battlefield)
│   │   ├── IEffect.sol     # Effect interface with lifecycle hooks
│   │   ├── BasicEffect.sol
│   │   ├── StaminaRegen.sol
│   │   ├── status/         # Status effects (Blessed, Burn, Frostbite, Panic, Sleep, Zap) + StatusEffect marker base + IStatusEffect (onReapply)
│   │   ├── battlefield/    # Battlefield effects (Overclock)
│   ├── game-layer/         # Team / mon registry, gacha, exp, facets, quests, gifts
│   │   ├── GachaTeamRegistry.sol   # Concrete leaf: composes the abstracts below
│   │   ├── MonOwnership.sol        # monsOwned set + ownership view/check helpers
│   │   ├── MonRegistry.sol         # Owner-managed mon catalog (stats / moves / abilities / metadata)
│   │   ├── PlayerProfile.sol       # Packed playerData slot, CPU/whitelist flags, assigner allowlist
│   │   ├── PackedTeamStore.sol     # Bit-packed team CRUD (4 teams per slot, 16 slots per player)
│   │   ├── Facets.sol              # 12-facet ± stat tradeoff system (abstract)
│   │   ├── MonExp.sol              # Packed exp, level curve, level-up facet draws, assignExp
│   │   ├── Quests.sol              # Daily quest pool + packed predicate evaluator (abstract)
│   │   ├── RunRewards.sol          # Points + global exp for finished runs; spending global exp on mons
│   │   ├── ReturnerGift.sol        # Daily-return points + exp gift contract (assigner)
│   │   ├── ITeamRegistry.sol       # Public read/write surface that the leaf exposes
│   │   ├── IGachaPointsAssigner.sol / IExpAssigner.sol  # Owner-allowlisted off-band grants
│   │   └── IPhantomTeamRegistry.sol  # CPU-relayer entry for writing user phantom team configs
│   ├── hooks/              # Engine hooks (e.g. SimplePM)
│   ├── lib/                # Utility libraries: ECDSA, EIP712, Ownable, EnumerableSetLib,
│   │                       # MappingAllocator, MerkleProofLib, MoveStreamLib (packed whole-game moves),
│   │                       # Multicall3, RNGLib, SignedCommitLib (turn-buffer signatures), StaminaRegenLogic,
│   │                       # StatBoostLib, SubGameLib (sub-game header + patch ops), SwitchTargetLib,
│   │                       # TargetLib (slot/target helpers), ValidatorLogic (pure validation helpers;
│   │                       # the external IValidator is gone)
│   ├── matchmaker/         # Battle matchmaking
│   │   ├── DefaultMatchmaker.sol     # Propose/accept/confirm (DEPRECATED, singles, test-only)
│   │   ├── SignedMatchmaker.sol      # EIP-712 startGame — production; all modes, party/open seats
│   │   ├── BattleOfferLib.sol        # Shared offer-hash + seat helpers (battleMode is signed)
│   │   └── IMatchmaker.sol           # Bare marker interface (auth gate; validateMatch removed)
│   ├── mons/               # Individual mon implementations (one dir per mon)
│   │   ├── <monname>/      # Lowercase dir: 4 move .sol files + 1 ability .sol (+ optional libs)
│   │   ├── aurox/          # e.g. BullRush.sol, GildedRecovery.sol, IronWall.sol, UpOnly.sol, ...
│   │   ├── embursa/        # e.g. HeatBeacon.sol, SetAblaze.sol, Tinderclaws.sol, ...
│   │   └── ...             # ~13 mons total; see drool/mons.csv for the full roster
│   ├── moves/              # Move system
│   │   ├── IMoveSet.sol               # Move interface (move() + bundled getMeta()→MoveMeta)
│   │   ├── StandardAttack.sol         # Base attack implementation
│   │   ├── StandardAttackFactory.sol
│   │   ├── StandardAttackStructs.sol  # ATTACK_PARAMS struct
│   │   ├── AttackCalculator.sol       # Damage calc (delegates to Engine dispatch)
│   │   └── MoveSlotLib.sol            # Inline move-word packing (moveType/class/priority/stamina/basePower)
│   ├── rng/                # Randomness oracle interfaces + DefaultRandomnessOracle
│   │                       # (IRandomnessOracle for battles, IGachaRNG for the gacha)
│   └── types/              # Type effectiveness calculator (TypeCalculator + TypeCalcLib)
├── test/                   # Foundry test suite
│   ├── abstract/BattleHelper.sol  # Shared test helper (battle setup, one call per turn)
│   ├── abstract/SinglesHelper.sol # Shared singles test base (deployed stack, `_start`, `_turn`, `_sendIn`)
│   ├── abstract/MonTestHelper.sol # Per-mon suites: mon / attack builders, turns and state reads on SinglesHelper
│   ├── abstract/DoublesHelper.sol # Shared 2-slot test base (direct Engine driving)
│   ├── mocks/              # Mock contracts for testing
│   ├── effects/            # Effect-specific tests
│   ├── mons/               # Per-mon integration tests
│   ├── moves/              # Move system tests
│   ├── EngineTest.sol      # Core engine tests
│   ├── *GasTest*.sol, *GasBenchmark.t.sol  # Gas benchmarks (JSON snapshots in snapshots/)
│   └── *.sol               # Other test files
├── script/                 # Foundry deployment scripts
│   ├── EngineAndPeriphery.s.sol  # Deploy engine + periphery contracts
│   ├── mons/               # One deploy script per mon (auto-generated by processing/)
│   │   └── Setup<Mon>.s.sol      # <Mon>Deploy abstract recipe + Setup<Mon> broadcast runner
│   ├── PublishMonPage.s.sol # Publishes the mon catalog page (last deploy step, and after any mon edit)
│   ├── DeployData.sol      # Shared {name, address} return shape parsed by deploy.py
│   └── Surgery.s.sol       # Maintenance/upgrade script
├── processing/             # Python build scripts
│   ├── generateSolidity.py          # Generate script/mons/Setup<Mon>.s.sol from CSV data
│   ├── editData.py                  # Local visual editor: mon stats, move rows (writes + resyncs)
│   ├── dataEditor.html              # Browser UI served by editData.py
│   ├── spritePalettes.py            # Alternate sprite palettes: `edit` (visual editor), `import` (add its exported palettes), `export` (gifs + sheets per variant)
│   ├── spriteZones.py               # Splits sprites into part + role zones, so one source colour can recolour by context
│   ├── paletteEditor.html           # Browser UI served by spritePalettes.py; owns the colour maths
│   ├── test_spritePalettes.py       # Tests for the two above
│   ├── csvTable.py                  # Quote-preserving CSV read/write for drool/*.csv
│   ├── validateMoves.py             # Validate move contracts match CSV data (`--check`: no prompt, exit 1 on mismatch)
│   ├── validateEffectBitmaps.py     # Validate IEffect contracts set ALWAYS_APPLIES_BIT correctly
│   ├── check.sh                     # Local validation gate: both validators above, non-interactive
│   ├── deploy.py                    # Full deployment pipeline orchestrator
│   ├── addressPacking.py            # Inline ability/move address packing for the deploy pipeline
│   ├── buildTypeChart.py            # Generate src/types/TypeCalcLib.sol (+ drool/types.png) from types.csv
│   ├── generate_type_chart.py       # Generate munch's TS type-effectiveness chart from types.csv
│   ├── generateTypeMetadata.py      # Generate munch's TS type display metadata from type-metadata.csv
│   ├── types_enum.py                # Type enum list parsed from src/Enums.sol (shared by generators)
│   ├── buildDamageGifs.py           # Render damage-preview GIFs
│   ├── buildMonGifs.py              # Slice horizontal sprite sheets back into GIFs
│   ├── createAddressAndABIs.py      # Extract deployed addresses + ABIs
│   ├── generateMonsTypeScript.py    # Generate TypeScript mon data
│   ├── generateMonYaml.py           # Join mons/moves/abilities CSVs into drool/mons.yaml
│   ├── generateEventLayouts.py      # Generate generated/eventLayouts.ts (GachaEvent bit layout)
│   ├── generateEip712Meta.py        # Generate generated/eip712Meta.ts (typehash strings + domains)
│   ├── createMonSpritesheets.py     # Generate mon spritesheets
│   ├── createMonShadows.py          # Generate per-frame ground shadows for front idle sprites
│   ├── createAttackSpritesheets.py  # Generate attack spritesheets
│   ├── packMoves.py                 # Pack move data for distribution
│   ├── moveMeta.py                  # Deployed-move metadata mask (capability tags, static nibbles); shared by generateSolidity.py and both transpiler backends
│   ├── parse_desync_report.py       # Turn a desync report into replay-test data (Solidity snippet / JSON)
│   ├── inputToEnv.py                # Parse forge output to .env
│   ├── removeUnusedImports.py       # Clean up unused Solidity imports
│   └── gas_profile/                 # Gas KPI runner (kpi.sh) + opcode-trace profiler (trace.sh); see its README
├── transpiler/             # Solidity-to-TypeScript/Rust transpiler (Python; run via `python3 -m transpiler`)
│   ├── sol2ts.py           # TypeScript backend driver (not directly runnable — use `-m transpiler`)
│   ├── sol2rs.py           # Rust backend driver (`--target rust`)
│   ├── lexer/              # Tokenizer
│   ├── parser/             # AST construction
│   ├── type_system/        # Type registry
│   ├── codegen/            # TypeScript code generation
│   ├── codegen_rs/         # Rust code generation
│   ├── runtime/            # TypeScript runtime library
│   ├── runtime-rs/, strategies-rs/  # Hand-written Rust crates (rsynced into rs-output/)
│   ├── dependency_resolver/ # Dependency resolution
│   └── test_transpiler.py  # Transpiler unit tests (the TS integration tests live in munch)
├── drool/                  # Game data (CSV) and sprite assets — data only; the Tauri viewer it
│   │                       #   used to host was replaced by processing/editData.py
│   ├── mons.csv            # Mon stats (HP, attack, speed, types, etc.)
│   ├── moves.csv           # Move definitions (power, stamina, accuracy, etc.)
│   ├── abilities.csv       # Ability definitions
│   ├── types.csv           # Type chart data
│   ├── type-metadata.csv   # Per-type display fields (kanji, colours, abbreviations)
│   └── imgs/               # Sprites (front/back/mini GIFs, spritesheets)
│       └── palettes/       # Per-mon zones, hand corrections and colour variants (see spriteZones.py)
├── docs/                   # Design docs and notes
├── snapshots/              # Foundry gas snapshots (JSON)
├── lib/                    # Git submodules (forge-std)
└── foundry.toml            # Foundry configuration
```

## Architecture

### Battle Modes

Every battle runs in one of three modes (a `uint8` in `BattleConfig.battleMode`, mirrored onto
`BattleData` as `isTwoSlotMode`/`isMultiMode` at start):

| Mode | Const | Actives / side | Controllers |
|------|-------|----------------|-------------|
| Singles | `BATTLE_MODE_SINGLES` (0) | 1 | p0 vs p1 |
| Doubles | `BATTLE_MODE_DOUBLES` (1) | 2 (slots 0 & 1) | one controller per side (p0 drives both of side 0's slots) |
| Multi | `BATTLE_MODE_MULTI` (2) | 2 | 4 seats, one per slot (p0, p1, p2, p3) |

- **Singles** keeps the legacy storage layout byte-identical (slot-1 lanes are never touched).
- **Doubles / Multi** are the "2-slot" family. In **Multi**, each side's 8-mon roster is the
  concatenation of its two seats' 4-mon teams at a fixed stride-4 partition (seat 0 → roster
  `[0..3]`, seat 1 → `[4..7]`); the extra seats live in `multiSeats[battleKey]` (`MultiSeatData`).
- **Canonical seat order is `[p0, p2, p1, p3]`** (side-major) — used by `getSeats`, seat rotation,
  and the `cpuSeatMask`. This is NOT the `Battle` struct field order.
- `startBattle()` starts a singles battle; `startBattleWithMode(battle, mode)` validates the mode
  byte and the p2/p3 invariant (Multi requires both non-zero; Singles/Doubles forbid them). Battle
  keys derive from `computeBattleKey(p0, p1)` (Singles/Doubles) or `computePartyKey(p0, p1, p2, p3)`
  (Multi).

### Slots & Targeting

- **Absolute slot** = `side*2 + slotIndex` (0,1 = side 0; 2,3 = side 1). `activesPacked` carries one
  8-bit lane per absolute slot holding that slot's active roster index (`EMPTY_ACTIVE_LANE = 0xFF`).
  Slot-0 lanes live in `BattleData.activeMonIndex`, slot-1 lanes in `activeMonExt`. Moves and
  effects resolve targets from `activesPacked` via `TargetLib` — no calls back into the Engine.
- A move's 16-bit wire `extraData` splits `[targetBits 4 | payload 12]`: the top nibble is a bitmask
  over absolute slots (the chosen target), the low 12 bits are the move's own payload (team indices,
  ModalBolt modes, …). The Engine strips the nibble before invoking the move.
- A move's target domain is **not** declared in Solidity: its `move()` either resolves a defender
  from `targetBits` (slot-targeting) or ignores it (self-buffs, global setups, or payload-targeted
  moves like Sneak Attack). `drool/moves.csv`'s `TargetSpec` column is the authoritative client-facing
  metadata (→ TS `Move.targetSpec`), and `validateMoves.py` checks each move's `targetBits` behavior
  against it. **Singles ignores the nibble** — targeting is implied (the opposing active).

### Core Battle Flow

1. **Matchmaking**: production battles use `SignedMatchmaker.startGame(offer, openSeatsMask,
   seatSigs)` — one EIP-712 `BattleOffer` whose `battleMode` is part of the signed struct, with
   open-seat / SeatFill support for party (Multi) games. (`DefaultMatchmaker` is deprecated,
   singles-only, test-suite-only.) PvE battles are opened by the player calling
   `CPU.startBattle` / `startCustomMultiBattle` — one tx that writes the phantom opponent team
   config and starts the battle.
2. **Battle Start**: `Engine.startBattle(WithMode)` snapshots teams (validated against the
   `ITeamRegistry` snapshot + a per-seat 4-mon length check), requires the caller to be the
   battle's matchmaker and every seat to have approved it, and stores mode / seat data. Validation is fully inline — there is no external
   `IValidator`.
3. **Move submission** (one path per battle, chosen by `moveManager`):
   - **Built-in dual-signed buffer** (default PvP): `moveManager == BUILTIN_DUAL_SIGNED_MANAGER`
     (`0x5165`) routes through the Engine's own buffer — `submitTurnMoves` / `submitSlotTurnMoves`
     stage a signature-checked turn; `executeBuffered` drains it.
   - **External move manager** (the CPU host, or a test): singles turns via `executeWithMoves` /
     `executeWithSingleMove` (forced switches).
   - **2-slot turns**: `executeWithSlotMoves(key, side0Packed, side1Packed)` (one packed word per
     side); whole-game replays via `executeBatchedTurns` / `executeBatchedSlotTurns`.
4. **Turn Resolution**:
   - **Singles**: RNG from both salts → priority player (higher move priority; effective speed
     tie-break; `rng % 2` on a full tie) → RoundStart effects → priority move → AfterMove / stamina
     → other move → (turn 0: switch-in abilities) → RoundEnd effects. A KO locks the winner
     immediately at the KO site.
   - **2-slot (Doubles / Multi)**: a greedy dynamic scheduler makes up to 4 picks, each choosing the
     un-acted live slot with the highest (locked priority, live speed, fresh jitter). KO'd actives
     don't act, and KOs never cancel remaining actions — only game-over returns early. Empty lanes
     act only on turn 0 (send-ins).
   - **Order hooks**: `OnComputeOrder` effects (e.g. Time Flip) rewrite the turn's priorities and
     speed direction once per full turn, before the singles comparison / when 2-slot priorities lock
     (see Effect System). Switches are exempt.
   - **Effects** run at their lifecycle hooks (RoundStart, PreDamage, AfterDamage, AfterMove,
     RoundEnd, …); `PreDamage` lets mon-local effects mutate the in-flight damage via
     `getPreDamage` / `setPreDamage`.
   - **Forced switches** are encoded in `playerSwitchForTurnFlag`: singles uses `0`/`1` (that side
     switches) vs `2` (both act); 2-slot uses `0x80 | slotMask` (only the masked KO'd slots switch)
     vs `2` (full turn).
     On a 2-slot mask turn every replacement takes its slot first; then switch-in effects and abilities run
     by the entrants' current speed (ties broken by the switching sides' salts).
5. **Battle End**: when a full side is KO'd, on timeout (`end()` after `MAX_BATTLE_DURATION`), or via
   `forfeit(battleKey)` (concede — the opposing side's lead is credited; grants no gacha rewards).

### Self-Play Sub-Games (runs)

`Engine.playSubGame(header, rosters, patch, moves)` starts and finishes one singles or doubles battle
against `SELF_PLAY` in a single transaction. A *run* is a sequence of them whose mons carry over. The
caller supplies both teams and both sides' moves, so nothing about the matchup is checked; what a run can
earn is bounded by the registry's daily limit.

- **Storage**: each player has one held key outside the `MappingAllocator` pool, their address as a `bytes32`,
  which is the battle key and the storage key of all their sub-games. A finished sub-game stays readable there
  until the next one starts.
- **Event**: one `SubGameComplete` per sub-game, whose id `[Run.subGames 96 | player 160]` differs every time.
  Index by that id and read state by the held key.
- **Boundary**: HP, stamina, KOs and statuses (with the boosts they own) carry. Every other effect and
  boost, the opponent side, global effects and the KV store are dropped, without hooks.
- **Patch** (`SubGameLib`): ordered ops that set mons, HP/stamina, effects, statuses and boosts, or swap
  lanes. The header counts trailing "late" words, applied after the send-in. Unknown ops revert, and so does
  a late boundary inside an op.
- **Reserve**: `teamSizes` holds the fielded counts; a player lane past it is the bench, untouched by the
  battle. Its KO is kept out of `koBitmaps`, which the wipe check compares for equality.
- **Settling**: `IRunRewards.settleRun` is called once per run, on a loss, a `FLAG_FINAL` win,
  `finishRun()`, or a reset over a live run.
- **Clients** preview with the generated engine: `_startSubGame`, then step turns and apply the late ops
  with `_applyPatch` after turn 0. `playSubGame` itself is stubbed in both simulations.

### Events

The Engine's events are meant to be enough for a third party to tell what was played without reading storage.
Layouts are documented at the event declarations in `Engine.sol`.

| Event | Says |
|-------|------|
| `BattleStart` / `MultiBattleStart` | Players, ruleset, mode, team slots and a roster word per side |
| `BattleComplete` | Winner and side, how it ended (`END_KO` / `END_FORFEIT` / `END_TIMEOUT`), turns played, KO bitmaps |
| `BattleCompleteWithBatchTurns` / `...SlotTurns` | Winner and every turn of a one-tx CPU game (always ends by KO) |
| `SubGameComplete` | A whole campaign sub-game: player, run position, rosters, winner and every turn |

A roster word has one 32-bit lane per roster index, `[monId 8 | facet 4 | catalog move lanes 4x4 | boon 4]`. Ordinary
battles get it from `ITeamRegistry.getTeams`, so it is what was played; in a sub-game the caller supplies it, and the
patch in the calldata is authoritative. Battle keys hash the Engine's address, so a redeploy doesn't repeat them;
sub-game ids do repeat, so pair them with the emitting address.

### Key Interfaces

| Interface | Purpose |
|-----------|---------|
| `IEngine` | Core battle engine - state mutation, battle management |
| `IMoveSet` | Move contract - `move()` (slot-targeted), `getMeta()`→`MoveMeta`, `priority()`, `stamina()`, `moveType()`, `moveClass()` |
| `IEffect` | Effect lifecycle - `onRoundStart()`, `onPreDamage()`, `onAfterDamage()`, `onRemove()`, etc. (all take `activesPacked`) |
| `IAbility` | Mon ability - `activateOnSwitch()` |
| `IRuleset` | Initial battle configuration (global effects) |
| `IMatchmaker` | Bare marker interface — the Engine's matchmaker authorization gate |
| `ITeamRegistry` | Combined team CRUD + mon catalog + exp/level + facet getters (implemented by `GachaTeamRegistry` via its abstract bases) |
| `IGachaPointsAssigner` / `IExpAssigner` | Owner-allowlisted off-band grants of points / exp (e.g. `ReturnerGift`) |
| `IRunRewards` | Pays a finished run (implemented by `GachaTeamRegistry` via `RunRewards`) |
| `IPhantomTeamRegistry` | CPU-relayer entry for writing a user's phantom team config from a whitelisted CPU |
| `IEngineHook` | Battle lifecycle hooks (OnBattleStart, OnRoundStart, OnRoundEnd, OnBattleEnd) |
| `IRandomnessOracle` / `IGachaRNG` | RNG sources, scoped by consumer |

### Move System

Moves implement `IMoveSet`. Most standard attacks extend `StandardAttack`, which takes `ATTACK_PARAMS`:

```solidity
ATTACK_PARAMS({
    BASE_POWER: 50,
    STAMINA_COST: 2,
    ACCURACY: 100,
    PRIORITY: DEFAULT_PRIORITY,    // DEFAULT_PRIORITY = 3
    MOVE_TYPE: Type.Fire,
    EFFECT_ACCURACY: 30,
    MOVE_CLASS: MoveClass.Physical,
    CRIT_RATE: DEFAULT_CRIT_RATE,  // 5
    VOLATILITY: DEFAULT_VOL,       // 10
    NAME: "Tinderclaws",
    EFFECT: IEffect(address(0))
})
```

These are packed into inline move words (see `MoveSlotLib`) rather than deployed as separate
contracts. `StandardAttack`'s base `move()` resolves the defender
from `targetBits`; a move's client-facing target domain lives in `moves.csv`'s `TargetSpec` column,
not in Solidity.

**Inline moves.** A move with a `src/mons/<mon>/<Move>.json` file is packed inline instead of
deployed. The file holds only `{"effect": "<EffectContract>" | null}` — every packed field
(`basePower`, `staminaCost`, `moveType`, `moveClass`, priority offset, and `EFFECT_ACCURACY` from
the `Constants` column) is read from the move's `moves.csv` row by
`packMoves.inline_params_from_csv`, so the CSV is the single source of truth and can't drift from
the deployed word. `validateMoves.py` checks each inline row is *representable* (accuracy 100,
priority offset 0-3, power ≤ 255, stamina ≤ 15, no constants besides `EFFECT_ACCURACY`) rather than
comparing it against a second copy. The same CSV-sourced packing is mirrored in
`sims/src/util/inline-pack.ts` and `transpiler/strategies-rs/src/roster.rs`.

Custom moves implement `IMoveSet` directly for complex behavior. The current interface is
`move(engine, battleKey, attackerPlayerIndex, attackerMonIndex, targetBits, activesPacked,
extraData, rng)` plus the metadata getters (`priority`/`stamina`/`moveType`/`moveClass`) and the
bundled `getMeta()`→`MoveMeta` (`{moveType, moveClass, priority, stamina, basePower}`).
Moves resolve targets from `targetBits` + `activesPacked` via `TargetLib` (they no longer receive a
defender index), and deal damage through `engine.dispatchStandardAttack` / `dispatchCustomAttack`
(both take `targetBits`).

`getMeta().basePower` means **damage on the turn the move is cast**, and it is the only basePower
source — there is no separate getter to probe. A move whose damage is deferred (Q5, King's Respite)
or conditional must report `0` even when it holds a `BASE_POWER` constant for the eventual hit: the
off-chain CPU treats a nonzero quote as this-turn damage and a zero quote as "simulate it", so
advertising nominal power makes the CPU throw the move away on turns it does nothing.

### Effect System

Effects implement `IEffect` with a bitmap (`getStepsBitmap()`) indicating which lifecycle steps they
run at:
- `OnApply` (0x01), `RoundStart` (0x02), `RoundEnd` (0x04), `OnRemove` (0x08)
- `OnMonSwitchIn` (0x10), `OnMonSwitchOut` (0x20)
- `AfterDamage` (0x40), `AfterMove` (0x80), `OnUpdateMonState` (0x100), `PreDamage` (0x200)
- `OnComputeOrder` (step 10) has no low bit (bit 10 is the status class): subscribe with
  `ORDER_HOOK_REQUEST` (`0x0400_0000`, its context bit). The Engine stores the subscription at
  `ORDER_HOOK_STORED_BIT` (0x4000, HAS_REAPPLY's add-time-only position), so it shows in the per-mon
  step lanes, and sets `ORDER_HOOKS_FLAG` in `BattleConfig.inlineRegenFlags`; a turn without the flag
  skips the pass, and the first pass that finds no subscriber clears it.

`OnComputeOrder` runs once per full turn when the order is fixed (singles: before the priority
comparison; 2-slot: when priorities lock, using lock-time speeds), on global effects in list order and
then the actives' mon-local effects in absolute-slot order. It is a read-only (STATICCALL)
`onComputeOrder(engine, battleKey, extraData, targetIndex, monIndex, activesPacked, order)` returning
the transformed word; each effect sees the previous one's output. `order` has one 64-bit lane per
absolute slot (`TargetLib.order*` helpers): speed bits 0-31 (read-only), priority bits 32-47,
slower-first bit 48, exempt bit 49 (switch, empty slot or switch-tier action — outputs ignored).
Non-exempt priorities are clamped below `SWITCH_PRIORITY`. Keep state (countdowns) in the other hooks.

`PreDamage` runs before damage is applied — subscribed effects read the in-flight value via
`engine.getPreDamage()` and mutate it via `engine.setPreDamage(int32)`, composing in effect-array
order (e.g. `Adaptor` halves matching damage). `AfterDamage`, `AfterMove`, `OnUpdateMonState`, and
`PreDamage` currently run **only on mon-local effects** (global effects skip them), and on the mon whose
state changed: a benched mon's own effects answer for it in every mode. Every lifecycle
hook now receives `activesPacked` so effects can resolve slots via `TargetLib` without calling back
into the Engine.

Effects can be per-mon (local; `targetIndex` = the owning player index) or global (battlefield-wide;
side index `2`). The `StaminaRegen` effect is a global default that regenerates 1 stamina per turn.

#### Opt-in fresh hook context (gas path)

Before adding an Engine getter inside a lifecycle hook, check whether the value is already available
in that hook's packed context. `getStepsBitmap()` returns `uint32`: the low 16 bits are lifecycle
subscriptions and the corresponding high 16 bits request fresh context. For example, an
`AfterMove` listener (`0x80`) requests context with `0x0080_0000`, so a typical bitmap is
`0x0080_8080` (`AfterMove` context + `ALWAYS_APPLIES_BIT` + `AfterMove`). Legacy effects that only
return low bits remain compatible.

Supported layouts, decoded through `TargetLib`:

- `OnApply`: the target mon's max HP via `hookMonMaxHp(context)`. This request is consumed before
  installation and is not persisted as a recurring context capability.
- `AfterMove`: current 24-bit move words via `hookMoveWordAt(context, absSlot)` and acted bits via
  `hookSlotActed(context, absSlot)`.
- `AfterDamage`: the damaged mon's finalized KO state via `hookMonIsKnockedOut(context)`.
- `PreDamage`: current signed in-flight damage via `hookPreDamage(context)`.
- `RoundEnd`: current status classes via `hookStatusClass(context, side, monIndex)`.
- `OnUpdateMonState`: the changed mon's max HP and normalized signed HP delta via
  `hookMonMaxHp(context)` / `hookMonHpDelta(context)`.

Snapshots are built immediately before each requesting callback, after earlier effects in the same
pass, so hooks must not cache them across calls. Context replaces read-only callbacks; mutations
still go through Engine functions. Prefer it when a hook would otherwise call an Engine getter, and
add a mutation-order regression when an earlier hook can change the observed value.

The stored effect header currently collapses any nonzero high-half request to one capability bit.
Consequently, a multi-hook effect receives every context supported for each hook it subscribes to,
even if it requested only one step. Benchmark multi-hook migrations: an unused builder at a frequent
hook can outweigh the removed callback. Ordinary `IMoveSet.move()` execution does not yet receive
these lifecycle layouts; only moves/abilities that also register as effects can use them in their
effect hooks. Ordinary tagged deployed moves may separately opt into supported move context through
metadata capabilities: `@move-context: status-lanes` makes the deployment generator set
`MOVE_CONTEXT_STATUS_LANES`, and `move()` can then use `TargetLib.hookStatusClass`. Keep these
capabilities generic; do not add address-specific Engine dispatch.

For ordinary moves/effects outside a supported packed hook context, use the narrowest typed bundled
getter matching the data shape. In particular, overheal clamps should call
`getMonHpState(battleKey, player, mon)` for `(maxHp, hpDelta)` rather than making separate
`getMonValueForBattle(Hp)` and `getMonStateForBattle(Hp)` external calls. Do not add raw-slot or
large generic snapshot APIs; add a new bundle only when multiple mechanics share the exact shape.

### Stat Boosts (inlined into the Engine)

Stat modifiers are **not** a separate effect contract — they are native Engine functions:
`addStatBoost` / `removeStatBoost` / `clearAllStatBoosts`
(declared in `IEngine`). Moves, abilities, and shared effects (`BurnStatus`, `FrostbiteStatus`,
`Overclock`, `UpOnly`, `Tinderclaws`, …) call `engine.addStatBoost(...)` directly during `execute`.
The packing/aggregation math lives in `src/lib/StatBoostLib.sol`. (Historically this was an external
`StatBoosts` effect that the Engine called back into ~10–15× per application; inlining removed those
round-trips.)

How it works:
- Each boost **source** is one packed word in a dedicated per-mon boost store
  (`p0BoostWords`/`p1BoostWords`; 4-bit counts in `p0/p1BoostCounts`; each change recomputes only
  the stat lanes it touched, from the words) — NOT an effect-list entry, so effect passes never iterate boost sources.
  Sources are keyed by `msg.sender`, so each move/ability/effect
  stacks independently and can remove its own boost. Boosts are **multiplicative** per source; `Temp`
  boosts are dropped on switch-out by a direct `_inlineStatBoostSwitchOut` call in `_handleSwitch` and `_handleSlotSwitch`,
  `Perm` ones persist.
- Boosts apply only to the 5 stat deltas: `Speed`, `Attack`, `Defense`, `SpecialAttack`,
  `SpecialDefense`. There is **no globalKV snapshot** — the Engine telescopes off the live `monState`
  delta. Without `OnUpdateMonState` listeners it writes changed lanes directly; with them it computes
  all five stats first, then fires the hook per stat in lane order.
- **Ownership invariant:** the stat-boost system is the *sole* writer of those 5 deltas. External
  `updateMonState` calls with `Speed`..`SpecialDefense` **revert with `StatRequiresStatBoost`** — to
  change a stat you must go through `add`/`removeStatBoost`, never `updateMonState`. (`Hp`, `Stamina`,
  `IsKnockedOut`, `ShouldSkipTurn` remain writable via `updateMonState`.)

### Type System

15 types: Yin, Yang, Earth, Liquid, Fire, Metal, Ice, Nature, Lightning, Faith, Air, Math, Cyber, Cosmic, None. Type effectiveness is calculated by `ITypeCalculator`.

### Gacha & Progression System

`GachaTeamRegistry` (points, exp, facets, quests, rolling) is documented in `src/game-layer/CLAUDE.md`, which loads automatically when working under that directory.

### Storage Architecture

- `BattleData` and `BattleConfig` are stored per battle key (derived from player addresses)
- Pooled configs come from `MappingAllocator`. Singles and doubles against a CPU host skip the pool: each player has one row
  for them (`BattleData.usesPlayerRow`, `playerRowBattle`), so starting another replaces an unfinished one. A replaced
  battle can't be played, ended or forfeited, its winner stays `address(0)`, and `SimplePM` refunds its bets. PvP never uses the row
- Moves and abilities are read from the registry's **mon page**: the catalog published as contract code (`MonPageLib`). A
  battle stores the page address and its roster words at start, so it keeps the kit it started with. Always read them through
  `_monMove` / `_monAbility`, never from the team lanes, which then hold only stats. A catalog edit drops the page and battles
  copy whole mons to storage until `publishMonPage()`; sub-games always do
- `MonState` tracks deltas from base stats (hpDelta, staminaDelta, etc.). The 5 stat deltas are written only by the inlined stat-boost path (see "Stat Boosts"); other deltas via `updateMonState`.
- Per-mon team data and `MonState` live in fixed 8-lane arrays (`p0Team`/`p1Team`/`p0States`/`p1States`; a mon's slot is base + index, and a mon index of 8 or more reverts). Effects stay in per-mon mappings with stride-based indexing (64 slots per mon). Stat-boost sources live in dedicated per-mon boost-word mappings (`p0/p1BoostWords` + packed counts), not the effect mappings.
- Heavy use of bit packing for gas efficiency (KO bitmaps, effect counts, active mon indices)
- Battle mode is a `uint8` in `BattleConfig.battleMode` (mirrored to `BattleData.isTwoSlotMode`/`isMultiMode`). Slot-0 active lanes pack into `BattleData.activeMonIndex` (side 0 = low byte, side 1 = high byte); 2-slot modes add slot-1 lanes in `activeMonExt`. Multi's extra seats (p2/p3) live in `multiSeats[battleKey]` (`MultiSeatData`), written only when `battleMode == MULTI`.
- Transient storage used for per-transaction state (`battleKeyForWrite`, `tempRNG`, in-flight `PreDamage`)
- `GachaTeamRegistry`'s storage is the union of its abstract bases; each base owns its own mappings/constants so the leaf is integration-only. Reordering the inheritance list would shift slot layout — keep the order in `GachaTeamRegistry.sol` stable across deploys.

## Development Conventions

### Solidity Style

- AGPL-3.0 license header on all files
- Pragma: `^0.8.0`
- Imports: Use named imports (`import {Foo} from "path"`) - `sort_imports = true` in formatter
- Optimizer: 3000 runs with via-IR enabled (bounded to cap deployed bytecode size; runs above ~1e6 saturate)
- Constants: `SCREAMING_SNAKE_CASE` (though lint excludes this check)
- Move indices: 0-3 for regular moves (stored +1 to avoid zero ambiguity), 125 = switch, 126 = no-op
- State sentinel: `CLEARED_MON_STATE_SENTINEL = type(int32).max - 1`

### Mon Directory Conventions

Each mon lives in `src/mons/<monname>/` (lowercase). A typical directory contains:
- **4 move contracts** — one `.sol` file per move, `PascalCase` matching the move name (e.g., "Bull Rush" → `BullRush.sol`)
- **1 ability contract** — `PascalCase.sol` matching the ability name (e.g., `UpOnly.sol`)
- **Optional library files** — shared logic between moves in the same mon (e.g., `NineNineNineLib.sol`, `HeatBeaconLib.sol`)

Each mon has exactly one test file at `test/mons/<MonName>Test.sol` (PascalCase + "Test", e.g., `AuroxTest.sol`). Tests extend `MonTestHelper`, or `DoublesHelper` for 2-slot rules: one test per rule of the kit, building mons with `_mon` and overriding only the fields the test is about.

The CSV files in `drool/` are the source of truth for mon stats, move parameters, and ability assignments. The Solidity contracts must match these values — run `processing/check.sh` to verify (it runs `validateMoves.py --check` and `validateEffectBitmaps.py`, never prompts, and exits nonzero on any mismatch; plain `python processing/validateMoves.py` offers to patch the contracts from the CSV).

### Testing Patterns

- Singles tests extend `SinglesHelper` (in `test/abstract/`), which deploys the stack with
  `_setUpSingles()` and provides:
  - `_start(aliceTeam, bobTeam)`: start a battle; `_team(...)` and `_moves(...)` build the inputs
  - `_sendIn(battleKey)`: turn 0 with both leads; `_turn(battleKey, m0, m1, x0, x1)`: one turn
  - `ALICE` = `address(0x1)`, `BOB` = `address(0x2)`
- Sub-game tests extend `SubGameHelper`
- Mock moves extend `MockMove`, which supplies the metadata; a mock only writes `move()`
- `BattleMirrorTest` fuzzes whole battles: sides swapped must mirror, batched must match per-turn. Cover a new Engine
  callback by adding an op to `ChaosKit.sol`. It can't see a bug that treats both sides alike; those need a direct test
- `RegistryRulesTest` holds the quest-opcode, facet and catalog tables; a new opcode or facet is one more row
- Per-mon tests in `test/mons/` test specific move interactions
- Mock contracts in `test/mocks/` for isolated testing
- Gas benchmarks in `ProdPvPGasBenchmark.t.sol` (the production PvP flow),
  `DoublesGasBenchmark.t.sol`, `MainnetReplayGasTest.t.sol` and `StartBattleGasTest.t.sol`, with JSON
  snapshots in `snapshots/`

### Development Approach

When implementing new features or refactors, follow a test-first approach:
1. Write tests that specify the desired behavior
2. Run to verify the tests fail (confirming they test new behavior)
3. Implement the changes
4. Run to verify the tests pass

### Adding a New Mon, Move, Ability, or Effect

The step-by-step workflow (CSV data, which move/ability contract pattern to choose, effect bitmap rules) is in the `add-game-content` skill (`.claude/skills/add-game-content/SKILL.md`) — invoke it when adding new game content.

## Build & Deploy Pipeline

Processing scripts, the Solidity-to-TS/Rust transpiler, deployment order, and CI/CD are documented in the `deploy-chomp` skill (`.claude/skills/deploy-chomp/SKILL.md`) — invoke it for codegen, validation, transpiling, or deployment tasks.

## Key Data Files

| File | Purpose |
|------|---------|
| `drool/mons.csv` | Mon stats: Id, Name, HP, Attack, Defense, SpAtk, SpDef, Speed, Type1, Type2, Flavor |
| `drool/moves.csv` | Move data: Name, Mon, Power, Stamina, Accuracy, Priority, Type, Class, DevDescription, UserDescription, InputType, UnlockLevel, Constants, TargetSpec |
| `drool/abilities.csv` | Ability assignments: Name, Mon, Effect, Constants |
| `drool/types.csv` | Type effectiveness chart |

CSV-to-code mapping notes:
- **Priority** in `moves.csv` is a signed offset from `DEFAULT_PRIORITY` (3). So `0` = default, `1` = faster, `-1` = slower.
- **Description tokens** (`moves.csv`, `abilities.csv`) name a `Constants` entry that the validators check against the contract: `{NAME}` renders as a percentage (`100/value` for `_DENOM` names or `{NAME:frac}`), `{NAME:num}` as the plain number. Prefer a token to a typed number
- **Power** can be `?` for variable-power custom moves (Tier 3/4 implementations)
- **InputType** (`none` / `self-mon` / `opponent-mon` / `mode-select`) is client-facing metadata for the move-input UI (generated into the TS `MoveInputType`); it no longer maps to any Solidity enum
- **TargetSpec** (kebab-case: `opponent-slot` / `self-only` / `none` / `any-other-slot` / `ally-slot` / `any-subset`; blank = `any-other-slot`) is the authoritative client-facing target domain (generated into the TS `MoveTargetSpec`) — there is no Solidity enum. `validateMoves.py` validates it behaviorally: a slot-targeting spec must consume the `targetBits` nibble in `move()`, self-only/none must ignore it
- **Type2** is `"NA"` for single-type mons

## Known Issues / Gotchas

- If a move forces a switch before the other player acts, the new mon will still try to execute its move (Engine skips if stamina is insufficient)
- If an effect calls `dealDamage()` and triggers `AfterDamage`, it can cause infinite loops - avoid dealing damage in `onAfterDamage` hooks
- RNG reuse: `StandardAttack` uses the same RNG for both accuracy and effect chance, making them correlated rather than independent
- Malicious p0 can modify mon moves between commit and battle start - mitigate via team registry or adding move indices to integrity hash
- Forced-switch turns (KO replacements) run with `tempRNG == 0` in every flow — switch-in effects/abilities that consume rng (currently only PreemptiveShock's damage variance) roll a fixed constant on those turns. Deliberate for now; if chance-on-switch-in mechanics land, derive a fair value (e.g. persist the previous turn's rng and use `keccak(prevRng, turnId)`) rather than the switcher's own salt (grindable) or the stale batched rng (diverges between batched and per-turn flows)
- `MAX_BATTLE_DURATION` is 1 hour, enforced in `Engine.end()` (once elapsed, anyone can end a stale battle, awarding p0). There is no external validator anymore and no per-turn timeout currently wired in — `ValidatorLogic.validateTimeoutLogic` exists but is dormant
- DefaultMatchmaker (deprecated, test-suite-only) leaks/strands MappingAllocator pool keys on re-proposals and open-proposal cycles — documented won't-fix in its contract header; do not promote it back to production without fixing

## Gas Optimization Notes

- Storage bit-packing throughout (BattleData, BattleConfig, KO bitmaps, effect counts)
- Batch context structs (`BattleContext`, `DamageCalcContext`, `BattleEndContext`, `MoveMeta`) to reduce external calls / SLOADs
- Effect step bitmaps avoid calling effects at steps they don't use
- `MappingAllocator` for efficient storage slot management
- Transient storage for per-call state to avoid unnecessary SLOADs/SSTOREs
- Optimizer runs set to 3000 with via-IR; deploy gas, not EIP-170, is the binding size constraint
- The header words that battle start resets (effect/boost counts, status lanes, effect steps) carry keeper flags (`slot1Keeper`, `slot2Keeper`, `EFFECT_STEPS_KEEPER`) so they never return to zero on a recycled key; `getBattle` masks the steps keeper
- State-changing Engine callbacks (`dealDamage`, `addEffect`, `addStatBoost`, …) return `true` so callers skip the contract-existence probe emitted before calls with no return data
- `processing/gas_profile/` has the solar KPI runner and the opcode-trace profiler; judge gas changes there, one change per measurement
- Gas tests run with `isolate = true`, so a bracketed top-level call already includes the 21,000 base and calldata. `*_megaEthGas` snapshot values and the KPI runner's `mega_*` rows price the same transactions at MegaETH rates (60,000 intrinsic, 176/44 per nonzero/zero calldata byte, 4,125 per log topic, 88 per log byte)
