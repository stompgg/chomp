"""
extruder: Solidity to TypeScript and Rust transpiler

Converts Solidity contracts into a TypeScript mirror (for client-side simulation and testing)
or a Rust cargo workspace (for fast native simulation and search), from one shared front end.

Module Structure:
- lexer/: Tokenization (TokenType, Token, Lexer)
- parser/: AST nodes and parsing (Parser, all AST node types), the Yul (inline assembly)
  parser, the generic visitor, and shared control-flow queries
- frontend.py: SourceLoader, the glob/read/lex/parse front end used by both targets
- type_system/: Type registry and mappings (TypeRegistry, type conversion utilities) and
  storage-slot layouts
- dependency_resolver/: Interface to concrete implementation resolution (TS factories)
- codegen/: TypeScript code generation (TypeScriptCodeGenerator + specialized generators);
  runtime/ is the TypeScript runtime library
- codegen_rs/: Rust code generation (RustCodeGenerator, RustSymbols); runtime-rs/ and
  strategies-rs/ are the hand-written Rust crates synced into the output workspace
- sol2ts.py / sol2rs.py: Target drivers. Run with `python3 -m transpiler src/` (TypeScript)
  or `python3 -m transpiler src/ --target rust`

Usage:
    from transpiler import SolidityToTypeScriptTranspiler

    # Or import individual components:
    from transpiler.lexer import Lexer
    from transpiler.parser import Parser
    from transpiler.type_system import TypeRegistry
    from transpiler.codegen import TypeScriptCodeGenerator
    from transpiler.codegen_rs import RustCodeGenerator
"""

# Re-export main classes for convenience
from .sol2ts import SolidityToTypeScriptTranspiler
from .lexer import Lexer
from .parser import Parser
from .type_system import TypeRegistry
from .codegen import TypeScriptCodeGenerator

__all__ = [
    'SolidityToTypeScriptTranspiler',
    'TypeScriptCodeGenerator',
    'TypeRegistry',
    'Lexer',
    'Parser',
]
