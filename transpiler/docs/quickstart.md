# Quickstart

You have a Foundry project with contracts in `src/`. `extruder` generates
TypeScript files in `ts-output/`, driven by a `transpiler-config.json` that says
what to skip and which files are replaced by hand-written TypeScript.

## 1. Install

Clone extruder somewhere

```bash
git clone <REPO_URL> ~/tools/extruder
cd ~/tools/extruder
python3 -m pip install -e ./transpiler
extruder --help
```

If you skip installation, run extruder with `python3 -m transpiler` from the
directory that contains the `transpiler/` package. Running
`transpiler/sol2ts.py` directly will fail because the package uses relative
imports.

Add the JS runtime deps to your own Foundry project:

```bash
cd path/to/your/foundry/project
npm install -D viem vitest
```

## 2. Write your config

Create a `transpiler-config.json` (pass it with `--overrides`; see
[`configuration.md`](configuration.md)). Start small:

- `skipFiles` / `skipDirs` for sources you do not want in the sim (deploy
  helpers, off-chain-only contracts).
- `interfaceAliases` for each interface a constructor takes, naming the
  concrete class to inject.
- `runtimeReplacements` for files the transpiler cannot lower (heavy Yul,
  precompiles, contract deployment).

## 3. Write any runtime replacements

For each `runtimeReplacements` entry, write the TypeScript module it points
at. See [`runtime-replacements.md`](runtime-replacements.md) for when one is
needed and how to author it.

## 4. Transpile

```bash
extruder /path/to/your/foundry/project/src \
  -o /path/to/your/foundry/project/ts-output \
  -d /path/to/your/foundry/project/src \
  --emit-metadata
```

- `src/` is the input tree.
- `-o ts-output` is where TypeScript lands. Add to `.gitignore` — it's
  regenerated output.
- `-d src` seeds the type-discovery registry (needed for cross-file
  resolution). Pass `-d` multiple times if your sources span multiple
  roots.
- `--emit-metadata` also writes `factories.ts`, which wires up a
  dependency-injection container.

Inspect what landed:

```
ts-output/
├── MyContract.ts          # One file per .sol
├── Structs.ts             # Shared structs (if any)
├── Enums.ts
├── factories.ts           # DI registry
└── runtime/               # Runtime library, copied in from extruder
```

## 5. Drive it

```ts
// harness.ts
import { ContractContainer } from './ts-output/runtime';
import { contracts, setupContainer } from './ts-output/factories';

const container = new ContractContainer();
setupContainer(container);

// Override contracts whose constructors take non-interface arguments:
// container.registerLazySingleton('MyContract', [], () =>
//   new contracts.MyContract.cls(ARG_1, ARG_2),
// );

const token = container.resolve('MyToken') as any;
token._msg.sender = '0x0000000000000000000000000000000000000001';
token.mint('0x0000000000000000000000000000000000000002', 100n);
console.log(token.balanceOf('0x0000000000000000000000000000000000000002')); // 100n
```

Run under vitest:

```bash
npx vitest run harness.test.ts
```

See [`runtime.md`](runtime.md) for the full container API, address
stamping, event draining, and call tracing.

## When things go wrong

- **Parse error or unhandled construct.** The transpiler prints the file
  and line. Either fix the Solidity, add the file to `skipFiles`, or write
  a runtime replacement (see [`runtime-replacements.md`](runtime-replacements.md)).
- **`W001` flood in your diagnostics.** Modifiers are stripped. Hand-audit
  the flagged functions, or spoof `msg.sender` in the harness to reach the
  same code paths. See [`semantics.md`](semantics.md#codegen-gaps).
- **`Contract.at(addr)` throws "no instance registered at address."** The
  address you're looking up isn't in the static registry. Either no
  contract with that address was constructed, or its address was
  overwritten. Log `Contract._addressRegistry` to see what's there.
- **Constructor dep came through as `any`.** The dependency resolver
  couldn't map an interface to a concrete contract. Look at
  `unresolved-dependencies.json` and add the mapping to
  `transpiler-config.json`'s `dependencyOverrides` or `interfaceAliases` — see
  [`configuration.md`](configuration.md).
- **Output looks stale.** Transpiler output is deterministic but can be
  cached by your editor / bundler. Delete `ts-output/` and re-run.

## Where to go next

- [`configuration.md`](configuration.md) — every config field explained.
- [`runtime-replacements.md`](runtime-replacements.md) — authoring runtime
  replacements.
- [`runtime.md`](runtime.md) — the runtime API surface.
- [`semantics.md`](semantics.md) — what's lost in translation; read this
  before trusting transpiled output for anything safety-critical.
- [`extending.md`](extending.md) — contributor-facing; closing gaps in the
  transpiler itself.
