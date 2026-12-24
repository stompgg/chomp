#!/usr/bin/env python3
"""
extruder — source-to-source transpiler from Solidity to TypeScript.

Feed Solidity in one end, get a shaped TypeScript mirror out the other. Produces
one ES class per contract, a dependency-injection container, and a runtime
library modelling storage, events, and inter-contract calls — suitable for
driving client-side simulations, differential testing, and fast unit tests.

Key features:
- BigInt for 256-bit integer operations
- Storage simulation via objects/maps
- Bit manipulation helpers
- Yul/inline assembly support
- Interface and contract inheritance

Usage:
    python3 -m transpiler src/
    python3 -m transpiler src/ --target rust

Module layout:
- lexer: Tokenization (tokens.py, lexer.py)
- parser: AST nodes and parsing (ast_nodes.py, parser.py)
- type_system: Type registry and mappings (registry.py, mappings.py)
- codegen: Code generation (generator.py + specialized generators)
- dependency_resolver: Interface → concrete implementation resolution
"""

import shutil
from pathlib import Path
from typing import Optional, List, Dict, Tuple

# Import from refactored modules
from .frontend import SourceLoader
from .parser import SourceUnit
from .type_system import TypeRegistry
from .codegen import TypeScriptCodeGenerator
from .codegen.metadata import MetadataExtractor, FactoryGenerator
from .codegen.diagnostics import TranspilerDiagnostics, emit_ast_diagnostics
from .config import TranspilerConfig, normalize_config_path
from .dependency_resolver import DependencyResolver


class SolidityToTypeScriptTranspiler:
    """Main transpiler class that orchestrates the conversion process."""

    def __init__(
        self,
        source_dir: str = '.',
        output_dir: str = './ts-output',
        discovery_dirs: Optional[List[str]] = None,
        emit_metadata: bool = False,
        overrides_path: Optional[str] = None,
    ):
        self.source_dir = Path(source_dir)
        self.output_dir = Path(output_dir)
        self._loader = SourceLoader()
        self.registry = TypeRegistry()
        self.emit_metadata = emit_metadata
        self.overrides_path = overrides_path
        self._discovery_roots: List[Path] = []
        # (source file, error) for every file transpile_directory failed to emit.
        self.failures: List[Tuple[str, str]] = []

        # Metadata extraction for factory generation
        self.metadata_extractor = MetadataExtractor() if emit_metadata else None

        # Diagnostics collector
        self.diagnostics = TranspilerDiagnostics()

        # Load consolidated transpiler configuration
        config_path = self.overrides_path or TranspilerConfig.default_path()
        self.config = TranspilerConfig.load(config_path, warn_missing=True)

        # Run type discovery on specified directories
        if discovery_dirs:
            for dir_path in discovery_dirs:
                self._discover_from_directory_cached(dir_path)

    def _discover_from_directory_cached(self, directory: str, pattern: str = '**/*.sol') -> None:
        """Discover types from Solidity files while reusing parsed ASTs.

        Honors the same skip config as ``transpile_directory``: a file the user
        skipped (and that has no runtime replacement) is never emitted, so by
        the config's own contract nothing emitted can depend on its types —
        meaning there is no reason to parse it for discovery either. Skipping it
        here also keeps a skip-listed file from emitting spurious parse warnings.
        Discovery is best-effort: a file that fails to parse here fails again,
        fatally, when ``transpile_file`` emits it.
        """
        parsed, failures = self._loader.load_tree(directory, pattern, keep=self.config.should_emit)
        for src in parsed:
            try:
                self.registry.discover_from_ast(src.ast, src.rel)
            except Exception as e:
                print(f"Warning: Could not parse {src.path} for type discovery: {e}")
        for path, e in failures:
            print(f"Warning: Could not parse {path} for type discovery: {e}")
        self._remember_discovery_root(directory)

    def _remember_discovery_root(self, directory: str) -> None:
        """Track discovery roots so transpile_file can avoid redundant discovery."""
        try:
            root = Path(directory).resolve()
        except (OSError, RuntimeError):
            return
        if root not in self._discovery_roots:
            self._discovery_roots.append(root)

    def _is_covered_by_discovery(self, filepath: str) -> bool:
        """Return True if a file lives under a root already type-discovered."""
        if not self._discovery_roots:
            return False
        try:
            resolved = Path(filepath).resolve()
        except (OSError, RuntimeError):
            return False
        return any(resolved == root or resolved.is_relative_to(root) for root in self._discovery_roots)

    def transpile_file(self, filepath: str, use_registry: bool = True) -> str:
        """Transpile a single Solidity file to TypeScript."""
        # Calculate file depth for imports before parsing so runtime
        # replacements can stand in for files the parser cannot handle.
        file_depth = 0
        current_file_path = ''
        rel_path: Optional[Path] = None
        try:
            resolved_filepath = Path(filepath).resolve()
            resolved_source_dir = self.source_dir.resolve()
            if resolved_filepath.is_relative_to(resolved_source_dir):
                rel_path = resolved_filepath.relative_to(resolved_source_dir)
                file_depth = len(rel_path.parent.parts)
                current_file_path = str(rel_path.with_suffix(''))
        except (ValueError, TypeError, AttributeError):
            pass

        replacement = self._get_runtime_replacement(filepath)
        if replacement:
            runtime_module = replacement.get('runtimeModule', replacement.get('runtime', ''))
            self.diagnostics.info_runtime_replacement(filepath, runtime_module)
            return self._generate_runtime_reexport(replacement, file_depth)

        ast = self._loader.parse_file(filepath)
        if not self._is_covered_by_discovery(filepath):
            self.registry.discover_from_ast(ast)

        # Extract metadata for factory generation
        if self.metadata_extractor:
            try:
                if rel_path is not None:
                    file_path_no_ext = str(rel_path.with_suffix(''))
                else:
                    file_path_no_ext = Path(filepath).stem
                self.metadata_extractor.extract_from_ast(ast, file_path_no_ext)
            except (ValueError, TypeError, AttributeError):
                pass

        # Emit diagnostics for skipped constructs in the AST
        self._emit_ast_diagnostics(ast, filepath)

        # Generate TypeScript using the modular code generator
        generator = TypeScriptCodeGenerator(
            self.registry if use_registry else None,
            file_depth=file_depth,
            current_file_path=current_file_path,
            runtime_replacement_classes=self.config.runtime_replacement_classes,
            runtime_replacement_mixins=self.config.runtime_replacement_mixins,
            runtime_replacement_methods=self.config.runtime_replacement_methods,
            number_typing_level=self.config.number_typing_level,
            bigint_methods=self.config.bigint_methods,
            copy_methods=self.config.copy_methods,
            stub_functions=self.config.stub_functions,
            empty_functions=self.config.empty_functions,
        )
        return generator.generate(ast)

    def _emit_ast_diagnostics(self, ast: SourceUnit, filepath: str) -> None:
        """Scan the AST and emit diagnostics for skipped/unsupported constructs."""
        emit_ast_diagnostics(ast, self.diagnostics, filepath)

    def _get_runtime_replacement(self, filepath: str) -> Optional[dict]:
        """Check if a file should be replaced with a runtime implementation."""
        try:
            rel_path = Path(filepath).relative_to(self.source_dir)
            rel_str = normalize_config_path(str(rel_path))
        except ValueError:
            rel_str = normalize_config_path(str(Path(filepath)))

        return self.config.runtime_replacement_for(rel_str)

    def _generate_runtime_reexport(self, replacement: dict, file_depth: int) -> str:
        """Generate a re-export file for a runtime replacement."""
        runtime_module = replacement.get('runtimeModule', '../runtime')
        exports = replacement.get('exports', [])
        reason = replacement.get('reason', 'Complex Yul assembly')

        runtime_path = '../' * file_depth + 'runtime' if file_depth > 0 else runtime_module

        lines = [
            "// Auto-generated by sol2ts transpiler",
            f"// Runtime replacement: {reason}",
            "",
        ]

        if exports:
            export_list = ', '.join(exports)
            lines.append(f"export {{ {export_list} }} from '{runtime_path}';")
        else:
            lines.append(f"export * from '{runtime_path}';")

        return '\n'.join(lines) + '\n'

    def transpile_directory(self, pattern: str = '**/*.sol') -> Dict[str, str]:
        """Transpile all Solidity files matching the pattern.

        A file that fails is reported and recorded in ``self.failures`` and the
        remaining files are still emitted; callers must treat a non-empty
        ``failures`` as a failed run.
        """
        results = {}
        for sol_file in self.source_dir.glob(pattern):
            if not self.config.should_emit(str(sol_file.relative_to(self.source_dir))):
                continue

            try:
                ts_code = self.transpile_file(str(sol_file))
                rel_path = sol_file.relative_to(self.source_dir)
                ts_path = self.output_dir / rel_path.with_suffix('.ts')
                results[str(ts_path)] = ts_code
            except Exception as e:
                print(f"Error transpiling {sol_file}: {e}")
                self.failures.append((str(sol_file), str(e)))
        return results

    def write_output(self, results: Dict[str, str]) -> None:
        """Write transpiled TypeScript files to disk."""
        for filepath, content in results.items():
            path = Path(filepath)
            path.parent.mkdir(parents=True, exist_ok=True)
            with open(path, 'w') as f:
                f.write(content)
            print(f"Written: {filepath}")

        # Print diagnostics summary
        self.diagnostics.print_summary()

        # Copy hand-maintained runtime/ into the output so tests and rsync consumers
        # see a single canonical version. transpiler/runtime/ is the git-tracked
        # source of truth; ts-output/runtime/ is an ephemeral mirror.
        self._sync_runtime()

        # Generate and write factories.ts if metadata emission is enabled
        if self.emit_metadata and self.metadata_extractor:
            self.write_factories()
            self.write_deployed_move_meta()

    def _sync_runtime(self) -> None:
        """Mirror transpiler/runtime/ into {output_dir}/runtime/."""
        src = Path(__file__).parent / 'runtime'
        if not src.is_dir():
            return
        dst = self.output_dir / 'runtime'
        if dst.exists():
            shutil.rmtree(dst)
        shutil.copytree(src, dst)

    def write_factories(self) -> None:
        """Generate and write the factories.ts file for dependency injection."""
        if not self.metadata_extractor:
            return

        # Create dependency resolver with known classes from metadata
        known_classes = set(self.metadata_extractor.contracts.keys())
        resolver = DependencyResolver(
            overrides_path=self.overrides_path,
            known_classes=known_classes,
        )

        generator = FactoryGenerator(self.metadata_extractor, resolver)
        factories_content = generator.generate()

        factories_path = self.output_dir / 'factories.ts'
        factories_path.parent.mkdir(parents=True, exist_ok=True)
        with open(factories_path, 'w') as f:
            f.write(factories_content)
        print(f"Written: {factories_path}")

        # Export unresolved dependencies if any
        if resolver.has_unresolved():
            unresolved_path = self.output_dir / 'unresolved-dependencies.json'
            resolver.export_unresolved(str(unresolved_path))
            print(f"Warning: Some dependencies could not be resolved. See: {unresolved_path}")
            print("Add the missing mappings to dependency-overrides.json and re-run.")


    def _implements(self, name: str, iface: str) -> bool:
        """Transitive base walk over every discovered contract and interface."""
        seen = set()
        stack = [name]
        while stack:
            n = stack.pop()
            if n == iface:
                return True
            if n in seen:
                continue
            seen.add(n)
            stack.extend(self.registry.contract_bases.get(n, []))
            meta = self.metadata_extractor.contracts.get(n)
            if meta is not None:
                stack.extend(meta.base_contracts)
        return False

    def write_deployed_move_meta(self) -> None:
        """Write deployedMoveMeta.ts: `DEPLOYED_MOVE_META` maps each concrete move contract to the
        metadata mask its deployed word carries (transpiler/move_meta.py, shared with the Rust
        backend). A deployed move word is `address | mask`."""
        from .move_meta import deployed_move_masks

        contracts = self.metadata_extractor.contracts
        # Base-only contracts are never deployed as moves (the Rust backend skips them too).
        bases = {b for meta in contracts.values() for b in meta.base_contracts}
        moves = sorted(
            name for name, meta in contracts.items()
            if meta.kind == 'contract' and name not in bases and self._implements(name, 'IMoveSet')
        )

        def source_of(name: str) -> Optional[str]:
            path = self.source_dir / f'{contracts[name].file_path}.sol'
            return path.read_text() if path.is_file() else None

        lines = [
            '// Auto-generated by sol2ts transpiler',
            '// Deployed-move metadata OR-mask per move contract (tag | capability bits | static',
            '// stamina/priority nibbles), generated by processing/moveMeta.py: the rules',
            '// processing/generateSolidity.py packs into each deployed move word. A move word is',
            '// `address | mask`.',
            '',
            'export const DEPLOYED_MOVE_META: Readonly<Record<string, bigint>> = {',
        ]
        for name, mask in deployed_move_masks(moves, source_of):
            lines.append(f'  {name}: 0x{mask:x}n,')
        lines += ['};', '']

        path = self.output_dir / 'deployedMoveMeta.ts'
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text('\n'.join(lines))
        print(f"Written: {path}")


# =============================================================================
# CLI INTERFACE
# =============================================================================

def main():
    import argparse
    import sys

    parser = argparse.ArgumentParser(
        prog='python3 -m transpiler',
        description='extruder — source-to-source Solidity → TypeScript/Rust transpiler',
    )
    parser.add_argument('input', nargs='?', help='Input Solidity file or directory')
    parser.add_argument('--target', choices=('ts', 'rust'), default='ts',
                        help='Output language: ts (default) emits the TypeScript sim, '
                             'rust emits the cargo workspace in transpiler/rs-output')
    parser.add_argument('-o', '--output', default=None, help='Output directory; defaults to transpiler/ts-output or transpiler/rs-output per --target')
    parser.add_argument('--stdout', action='store_true', help='Print to stdout instead of file')
    parser.add_argument('-d', '--discover', action='append', metavar='DIR',
                        help='Directory to scan for type discovery')
    parser.add_argument('--emit-metadata', action='store_true',
                        help='Emit dependency manifest and factory functions')
    parser.add_argument('--overrides', metavar='FILE',
                        help='Path to transpiler-config.json for manual dependency mappings')

    args = parser.parse_args()

    if args.output is None:
        args.output = 'transpiler/rs-output' if args.target == 'rust' else 'transpiler/ts-output'

    # Mode: Rust target (shared front-end, codegen_rs back-end)
    if args.target == 'rust':
        if not args.input:
            parser.error('input directory is required for --target rust')
        from .sol2rs import run_rust_target
        run_rust_target(args.input, args.output, args.overrides)
        return

    if not args.input:
        parser.error('input is required')

    input_path = Path(args.input)
    discovery_dirs = args.discover or ([str(input_path)] if input_path.is_dir() else [str(input_path.parent)])
    emit_metadata = args.emit_metadata

    overrides_path = args.overrides

    # Default overrides path to transpiler-config.json if not specified
    if not overrides_path:
        default_overrides = Path(__file__).parent / 'transpiler-config.json'
        if default_overrides.exists():
            overrides_path = str(default_overrides)

    if input_path.is_file():
        # Use first discovery dir as source_dir for correct import path calculation
        source_dir = discovery_dirs[0] if discovery_dirs else str(input_path.parent)
        transpiler = SolidityToTypeScriptTranspiler(
            source_dir=source_dir,
            output_dir=args.output,
            discovery_dirs=discovery_dirs,
            emit_metadata=emit_metadata,
            overrides_path=overrides_path,
        )

        ts_code = transpiler.transpile_file(str(input_path))

        if args.stdout:
            print(ts_code)
        else:
            output_path = Path(args.output) / input_path.with_suffix('.ts').name
            output_path.parent.mkdir(parents=True, exist_ok=True)
            with open(output_path, 'w') as f:
                f.write(ts_code)
            print(f"Written: {output_path}")

    elif input_path.is_dir():
        transpiler = SolidityToTypeScriptTranspiler(
            str(input_path), args.output, discovery_dirs,
            emit_metadata=emit_metadata,
            overrides_path=overrides_path,
        )
        results = transpiler.transpile_directory()
        transpiler.write_output(results)
        if transpiler.failures:
            print(f"Error: {len(transpiler.failures)} file(s) failed to transpile:", file=sys.stderr)
            for path, err in transpiler.failures:
                print(f"  {path}: {err}", file=sys.stderr)
            raise SystemExit(1)
    else:
        print(f"Error: {args.input} is not a valid file or directory")
        raise SystemExit(1)


if __name__ == '__main__':
    main()
