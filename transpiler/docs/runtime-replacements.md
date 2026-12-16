# Runtime replacements

A runtime replacement is TypeScript file that stands in for a Solidity
file the transpiler can't (or shouldn't) lower automatically. When the
transpiler encounters an import of the replaced file, it emits a re-export
stub instead of transpiled output, and your hand-written module is what
consumers actually call into.

## When to reach for one

- The source uses patterns the runtime cannot model: `ecrecover` or other
  precompile calls, low-level `.call()` / `.delegatecall()` used as dispatch,
  Yul `keccak256` over memory (computed storage slots), Yul `create` /
  `create2`, or `new Foo(...)` contract deployment.
- The source fails to parse.
- The transpiled output would compile but behave silently wrongly.
- You want to swap in a test-specific behavior without modifying the
  Solidity source (e.g., a mock oracle).

This doc explains how to write one and register it.

## Anatomy of a replacement

Here's one reference implementation: `runtime/Ownable.ts`. It stands in for
Solady's `lib/Ownable.sol`, whose storage-slot-heavy Yul is better represented
by a small hand-written TypeScript class.

```ts
import { Contract } from './base';

export abstract class Ownable extends Contract {
  private _owner: string = '0x0000000000000000000000000000000000000000';

  protected _checkOwner(): void {
    if (this._msg.sender !== this._owner) throw new Error('Unauthorized');
  }

  owner(): string {
    return this._owner;
  }
}
```

Two things to notice:

1. **The class extends `Contract`.** This means even libraries can be
   instantiated, participate in the address registry, and emit events — the
   same as transpiled contracts. You can write state if you want; you
   usually don't.
2. **No explicit registration.** The only thing connecting this file to the
   transpiler is the `transpiler-config.json` entry below. The generator emits
   a re-export stub for the replaced Solidity file, so downstream imports keep
   working while resolving to your hand-written module.

## Authoring workflow

### 1. Write the class

Mirror the Solidity contract's shape: one class with the same name, extending
`Contract`, `abstract` if the Solidity contract is, with each method that
callers use mapped to TS types (`uint*` / `int*` → `bigint`, `address` /
`bytes*` → `string`). Three common patterns for the bodies:

- **Pure functions** — just write the TypeScript. Use viem for hash /
  encoding primitives; use `@noble/curves` for signature crypto.
- **Stateful libraries** — declare state variables, implement getters and
  mutators. The `Contract` base gives you `_storage` if you want to mirror
  Solidity's slot-keyed storage, but a plain field is usually clearer.
- **Mock / stub behavior** — throw with a useful message, return constants,
  or record calls for tests to inspect.

### 2. Register

Add an entry to `transpiler-config.json`'s `runtimeReplacements` and
re-transpile. The generated TS now routes through your replacement.

```json
{
  "source": "lib/MyLib.sol",
  "reason": "Yul keccak over memory",
  "runtimeModule": "../runtime-replacements",
  "exports": ["MyLib"]
}
```

Add an `interface` block (class, methods, optional mixin) when transpiled
subclasses need to know the replacement's methods; see
[`configuration.md`](configuration.md).

## Caveats

- **Method signatures come from the Solidity source.** If you change them
  in the replacement, generated code written against the original signatures
  won't typecheck. Keep the shapes in step with the source.
- **Runtime replacements skip the YulTranspiler entirely.** You're
  responsible for everything the Solidity source did — including side
  effects, state updates, and event emissions.

## When not to reach for one

- **Modifier-stripping (W001).** The modifier's code path disappears, but
  the rest of the contract transpiles fine. If your only concern is
  access control, fix it in the test harness (spoof `msg.sender`), not via
  a replacement.
- **Skipped receive/fallback functions (W003).** Degraded fidelity, but the
  contract still transpiles. Audit case-by-case; a replacement is overkill for
  most.
- **You just don't want this file transpiled.** Use `skipFiles` or
  `skipContracts` in the config; no replacement needed.

If a source file appears in both `runtimeReplacements` and `skipFiles` or
`skipDirs`, the runtime replacement wins. Remove the replacement entry when
you mean "skip this entirely."
