"""
Main TypeScript code generator orchestrator.

This module provides the TypeScriptCodeGenerator class that orchestrates
the generation of TypeScript code from Solidity AST by coordinating
specialized generators for different AST node types.
"""

from typing import Optional, Set, Dict

from .context import CodeGenerationContext
from .type_converter import TypeConverter
from .expression import ExpressionGenerator
from .statement import StatementGenerator
from .function import FunctionGenerator
from .definition import DefinitionGenerator
from .imports import IMPORTABLE_RE, ImportGenerator
from .contract import ContractGenerator

from ..parser.ast_nodes import SourceUnit
from ..type_system import TypeRegistry


class TypeScriptCodeGenerator:
    """
    Main TypeScript code generator.

    This class orchestrates the generation of TypeScript code from Solidity AST
    by coordinating specialized generators for different concerns:
    - TypeConverter: Type conversions and type-driven semantic decisions
    - ExpressionGenerator: Expressions
    - StatementGenerator: Statements
    - FunctionGenerator: Functions
    - DefinitionGenerator: Structs, enums, constants
    - ImportGenerator: Import statements
    - ContractGenerator: Contracts and classes

    Usage:
        generator = TypeScriptCodeGenerator(registry, file_depth=0)
        ts_code = generator.generate(ast)
    """

    def __init__(
        self,
        registry: Optional[TypeRegistry] = None,
        file_depth: int = 0,
        current_file_path: str = '',
        runtime_replacement_classes: Optional[Set[str]] = None,
        runtime_replacement_mixins: Optional[Dict[str, str]] = None,
        runtime_replacement_methods: Optional[Dict[str, Set[str]]] = None,
        number_typing_level: int = 0,
        bigint_methods: Optional[Set[str]] = None,
        copy_methods: Optional[Set[str]] = None,
        stub_functions: Optional[Set[str]] = None,
        empty_functions: Optional[Set[str]] = None,
    ):
        """
        Initialize the code generator.

        Args:
            registry: Type registry for cross-file type information
            file_depth: Depth of output file for relative imports
            current_file_path: Relative path of current file (without extension)
            runtime_replacement_classes: Classes to import from runtime
            runtime_replacement_mixins: Mixin code for secondary inheritance
            runtime_replacement_methods: Method names for override detection
        """
        # Create context
        self._ctx = CodeGenerationContext.from_registry(
            registry,
            file_depth=file_depth,
            current_file_path=current_file_path,
            runtime_replacement_classes=runtime_replacement_classes or set(),
            runtime_replacement_mixins=runtime_replacement_mixins or {},
            runtime_replacement_methods=runtime_replacement_methods or {},
        )

        self._ctx.number_typing_level = number_typing_level
        self._ctx.bigint_methods = set(bigint_methods or ())
        self._ctx.copy_methods = set(copy_methods or ())
        self._ctx.stub_functions = set(stub_functions or ())
        self._ctx.empty_functions = set(empty_functions or ())
        self._registry = registry

        # Initialize specialized generators
        self._type_converter = TypeConverter(self._ctx, registry)
        self._expr_generator = ExpressionGenerator(self._ctx, self._type_converter, registry)
        self._stmt_generator = StatementGenerator(
            self._ctx, self._expr_generator, self._type_converter
        )
        self._func_generator = FunctionGenerator(
            self._ctx, self._expr_generator, self._stmt_generator, self._type_converter
        )
        self._def_generator = DefinitionGenerator(
            self._ctx, self._type_converter, self._expr_generator
        )
        self._import_generator = ImportGenerator(self._ctx)
        self._contract_generator = ContractGenerator(
            self._ctx, self._type_converter, self._expr_generator,
            self._func_generator, self._def_generator, registry
        )

    # =========================================================================
    # PUBLIC API
    # =========================================================================

    def generate(self, ast: SourceUnit) -> str:
        """Generate TypeScript code from the AST.

        Args:
            ast: The SourceUnit AST node

        Returns:
            The generated TypeScript code as a string
        """
        output = []

        # Reset context for this file
        self._ctx.reset_for_file()

        # Determine file type before generating (affects identifier prefixes)
        contract_name = ast.contracts[0].name if ast.contracts else ''
        self._determine_file_type(ast, contract_name)

        # Build qualified name cache
        self._ctx.build_qualified_name_cache(self._ctx.current_file_type)

        # Add header
        output.append('// Auto-generated by sol2ts transpiler')
        output.append('// Do not edit manually\n')

        # Generate imports (placeholder, will be filled later)
        import_placeholder_index = len(output)
        output.append('')

        # Generate enums first
        for enum in ast.enums:
            output.append(self._def_generator.generate_enum(enum))

        # Generate top-level constants
        for const in ast.constants:
            output.append(self._def_generator.generate_constant(const))

        # Generate structs
        for struct in ast.structs:
            output.append(self._def_generator.generate_struct(struct))

        # Generate contracts/interfaces
        for contract in ast.contracts:
            output.append(self._contract_generator.generate_contract(contract))

        # Scan generated content for used viem / runtime-provided names (imports.py
        # routes RUNTIME_PROVIDED members onto the runtime import line).
        self._ctx.names_used.update(IMPORTABLE_RE.findall('\n'.join(output)))

        # Insert imports at placeholder
        import_lines = self._import_generator.generate(self._ctx.current_file_type)
        output[import_placeholder_index] = import_lines

        return '\n'.join(output)

    # =========================================================================
    # PRIVATE METHODS
    # =========================================================================

    def _determine_file_type(self, ast: SourceUnit, contract_name: str) -> None:
        """Determine the file type based on AST contents."""
        if ast.enums and not ast.contracts:
            self._ctx.current_file_type = 'Enums'
        elif ast.structs and not ast.contracts:
            self._ctx.current_file_type = 'Structs'
        elif ast.constants and not ast.contracts and not ast.structs:
            self._ctx.current_file_type = 'Constants'
        else:
            self._ctx.current_file_type = contract_name
