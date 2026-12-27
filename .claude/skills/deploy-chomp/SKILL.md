---
name: deploy-chomp
description: Build and deploy pipeline for chomp — processing scripts, the Solidity-to-TS/Rust transpiler, deployment order, and CI/CD reference. Use when running codegen/validation scripts, transpiling, or deploying to testnet/mainnet.
---

### Processing Scripts (Python 3.11+)

```bash
processing/check.sh                         # Run both validators below non-interactively (exit 1 on any failure)
python processing/validateMoves.py          # Validate contracts vs CSV (prompts to patch; --check never prompts)
python processing/validateEffectBitmaps.py  # Validate ALWAYS_APPLIES_BIT usage on IEffect contracts
python processing/generateSolidity.py       # Generate script/Deploy.s.sol and script/mons/
python processing/editData.py               # Visual editor: mon stats / move rows (saves + reruns the above)
python processing/sync.py                   # Rebuild munch's and belch's generated files; no chain needed (--check reports drift)
python processing/deploy.py --testnet       # Full deployment (one broadcast, then sync.py); --dry-run, --resume
python processing/deploy.py --mainnet       # Production deployment
```

Python dependencies: `numpy`, `pexpect`, `pillow` (managed via `uv`, see `pyproject.toml`)

### Syncing munch and belch

`sync.py` builds everything in a temp dir and copies it over only if every step succeeds: ABIs, addresses, mon and type
data, the TypeScript engine, and munch's compiled CPUs (`munch/cpu-wasm/build.sh`, skipped when its inputs haven't changed;
needs rustup). Run it after any contract or CSV change. Moves and abilities a network doesn't have yet get a distinct
`0xdeaddead...` address, so clients can use them before a deploy. New or changed mon GIFs have to be packed first
(`createMonSpritesheets.py`, then `createMonShadows.py`), and a new mon
needs a hand-drawn 16x16 `drool/imgs/icons/<mon>_icon.gif`.

### Transpiler (Solidity to TypeScript / Rust)

Converts Solidity contracts to TypeScript for local battle simulation:

```bash
# Transpile all contracts
python3 -m transpiler src/ -o transpiler/ts-output -d src --emit-metadata

# Run transpiler unit tests (the TS runtime/integration tests moved to munch with the codegen sync)
python3 transpiler/test_transpiler.py
```

**Rust target (sim performance).** The same front-end also drives a Rust
backend (`codegen_rs/`, native ints instead of bigint — see
`transpiler/codegen_rs/README.md`):

```bash
python3 -m transpiler src/ --target rust                 # emit transpiler/rs-output (cargo workspace)
cd transpiler/rs-output && cargo build --release          # engine + runtime + strategies (+ its bins)
CHOMP_ROOT=$(pwd)/../.. ./target/release/bench --bot heuristic     # a bot against the ladder (whole-game batches)
CHOMP_ROOT=$(pwd)/../.. ./target/release/bench --bot heuristic --events ev.jsonl   # + a JSON line per turn for analysis scripts
```

The full engine, all mons/effects, and the CPU strategies (heuristic,
greedy, the search and its personas, the doubles tiers) are transpiled/ported. The arena is now a **standalone,
pure-Rust crate** (`chomp-strategies`' `bench`/`replay` bins): it loads the
roster from `drool/*.csv` + `src/mons/*.json` at runtime and runs whole games
natively (~2,000 games/s at 8 threads, deterministic across thread counts).
The stacks are DECOUPLED — the Rust side was ported move-for-move against TS
and then cut loose; it may diverge freely (including its rng stream and CPU
decisions) as the prototyping substrate. Emission is allowlisted in
`transpiler-config-rust.json`. `rs-output/` is regenerated (gitignored);
hand-written crates live in `transpiler/{runtime-rs,strategies-rs}`. The
former bun↔Rust FFI seam (`chomp_run_games`, the `ffi` crate, and
`scripts/batch_benchmark.ts`) was removed once the pure-Rust arena replaced
it; the verification-era machinery (golden-vector suites, replay fixtures,
the drive-mode adapter, lockstep gates) lives in git history if parity ever
needs re-proving. The TS arena was deleted once the pure-Rust one replaced
it; munch compiles the strategies to WebAssembly (`cpu-wasm/` there) and
checks them turn by turn with `sim-tests/integration/cpus.ts`.

**Known limitation — TODO when a second codebase needs it.** The transpiler hardcodes three TS namespace names (`Enums`, `Structs`, `Constants`) for type-only Solidity files. File-type detection is content-based (a file with only enums maps to the `Enums` namespace regardless of filename), but the *namespace name itself* is fixed, and only structs are tracked per source path. A codebase that splits types across multiple files (e.g. `PoolStructs.sol` + `OrderStructs.sol`, or `Errors.sol`) would produce colliding imports. To generalize: add `enum_paths` / `constant_paths` to `transpiler/type_system/registry.py` mirroring `struct_paths`, derive the namespace name from each source file's basename, and have `imports.py:_generate_module_imports` emit one `import * as <Basename>` per actually-referenced source module instead of three blanket imports.

### Deployment Order

`deploy.py` broadcasts `script/Deploy.s.sol`, one script that runs these in order:

1. `EngineAndPeriphery.s.sol` - Engine, type calculator, `GachaTeamRegistry`, `SignedMatchmaker`, CPU host, `SimplePM`, shared effects
2. `script/mons/Setup<Mon>.s.sol` - each mon's moves, ability and `createMon`, in ascending mon-id order because
   `createMon` rejects non-sequential ids
3. `publishMonPage()` - publishes the catalog page battles read moves and abilities from

- `--dry-run` simulates the deploy against the network and sends nothing.
- `--resume` continues a deploy that stopped partway. Leave the CSVs alone until it finishes. It can't retry a
  transaction that reverted on chain; that needs a new deploy.
- `deployments.json` changes only after every transaction has succeeded. Scripts read live addresses from it by chain id;
  `.env` is not used.
- One-off scripts against the live registry: `Setup<Mon>.s.sol:Setup<Mon>` adds a mon, and `PublishMonPage.s.sol`
  republishes the page. Run it after any `modifyMon` / `createMon`: an edit drops the page, and battle starts cost about
  250k more until the next publish. One-off runs don't update `deployments.json`.

### CI/CD

GitHub Actions runs on pull requests (`.github/workflows/main.yml`):
- `forge build`
- `forge test -vvv`
