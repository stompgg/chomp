"""
Function generation for Solidity to TypeScript transpilation.

This module handles the generation of TypeScript code from Solidity function
definitions, including constructors, methods, and overloaded functions.
"""

import re
from typing import List, Optional, Set, Dict, TYPE_CHECKING

if TYPE_CHECKING:
    from .context import CodeGenerationContext
    from .expression import ExpressionGenerator
    from .statement import StatementGenerator
    from .type_converter import TypeConverter

from .base import BaseGenerator
from .context import RESERVED_JS_METHODS
from ..parser.ast_nodes import (
    FunctionDefinition,
    VariableDeclaration,
    Statement,
    ReturnStatement,
    IfStatement,
    Block,
    VariableDeclarationStatement,
    ExpressionStatement,
)


class FunctionGenerator(BaseGenerator):
    """
    Generates TypeScript code from Solidity function definitions.

    This class handles:
    - Regular function methods
    - Constructors
    - Overloaded functions
    - Function signatures for interfaces
    - Return type generation
    """

    def __init__(
        self,
        ctx: 'CodeGenerationContext',
        expr_generator: 'ExpressionGenerator',
        stmt_generator: 'StatementGenerator',
        type_converter: 'TypeConverter',
    ):
        """
        Initialize the function generator.

        Args:
            ctx: The code generation context
            expr_generator: The expression generator
            stmt_generator: The statement generator
            type_converter: The type converter
        """
        super().__init__(ctx)
        self._expr = expr_generator
        self._stmt = stmt_generator
        self._type_converter = type_converter

        # Inherited methods from base classes (for override detection)
        self.inherited_methods: Set[str] = set()

    # =========================================================================
    # CONSTRUCTORS
    # =========================================================================

    def generate_constructor(self, func: FunctionDefinition) -> str:
        """Generate TypeScript code for a constructor."""
        lines = []

        # Track constructor parameters as local variables
        self._ctx.current_local_vars = set()
        for p in func.parameters:
            if p.name:
                self._ctx.current_local_vars.add(p.name)
                if p.type_name:
                    self._ctx.var_types[p.name] = p.type_name

        # Make constructor parameters optional for known base classes
        is_base_class = self._ctx.current_class_name in self._ctx.known_contract_methods
        optional_suffix = '?' if is_base_class else ''

        params = ', '.join([
            f'{p.name}{optional_suffix}: {self._type_converter.solidity_type_to_ts(p.type_name)}'
            for p in func.parameters
        ])
        lines.append(f'{self.indent()}constructor({params}) {{')
        self.indent_level += 1

        # Add super() call for derived classes - must be first statement
        if self._ctx.current_base_classes:
            if func.base_constructor_calls:
                for base_call in func.base_constructor_calls:
                    if base_call.base_name in self._ctx.current_base_classes:
                        if base_call.arguments:
                            self._ctx._in_base_constructor_args = True
                            args = ', '.join([
                                self._expr.generate(arg)
                                for arg in base_call.arguments
                            ])
                            self._ctx._in_base_constructor_args = False
                            lines.append(f'{self.indent()}super({args});')
                        else:
                            lines.append(f'{self.indent()}super();')
                        break
                else:
                    lines.append(f'{self.indent()}super();')
            else:
                lines.append(f'{self.indent()}super();')

        if func.body:
            if is_base_class and func.parameters:
                param_checks = [f'{p.name} !== undefined' for p in func.parameters if p.name]
                condition = ' && '.join(param_checks) if param_checks else 'true'
                lines.append(f'{self.indent()}if ({condition}) {{')
                self.indent_level += 1
                for stmt in func.body.statements:
                    lines.append(self._stmt.generate(stmt))
                self.indent_level -= 1
                lines.append(f'{self.indent()}}}')
            else:
                for stmt in func.body.statements:
                    lines.append(self._stmt.generate(stmt))

        self.indent_level -= 1
        lines.append(f'{self.indent()}}}')
        lines.append('')
        return '\n'.join(lines)

    # =========================================================================
    # REGULAR FUNCTIONS
    # =========================================================================

    def generate_function(self, func: FunctionDefinition) -> str:
        """Generate TypeScript code for a function implementation."""
        lines = []

        # Cleared here; statement codegen sets it if the body has inline assembly
        # that can't be faithfully simulated (raw calldata/offset access).
        self._ctx.current_function_unmodelable = False

        # Track local variables for this function
        self._ctx.current_local_vars = set()
        for i, p in enumerate(func.parameters):
            param_name = p.name if p.name else f'_arg{i}'
            self._ctx.current_local_vars.add(param_name)
            if p.type_name:
                self._ctx.var_types[param_name] = p.type_name

        for r in func.return_parameters:
            if r.name:
                self._ctx.current_local_vars.add(r.name)
                if r.type_name:
                    self._ctx.var_types[r.name] = r.type_name

        nf = getattr(func, '_nfunc', None)
        self._ctx.current_nfunc = nf
        self._ctx._ntemp = 0
        params = ', '.join([
            f'{self._generate_param_name(p, i)}: '
            f'{"number" if nf is not None and nf.param_num[i] else self._type_converter.solidity_type_to_ts(p.type_name)}'
            for i, p in enumerate(func.parameters)
        ])
        return_type = self._generate_return_type(func.return_parameters, nf)

        visibility = self._get_visibility_modifier(func.visibility)
        static_prefix = self._get_static_modifier()

        # Check if should add override modifier
        should_override = (func.is_override and func.name in self.inherited_methods) or \
                         (func.name in self.inherited_methods and any(
                             base in self._ctx.runtime_replacement_methods and func.name in self._ctx.runtime_replacement_methods[base]
                             for base in self._ctx.current_base_classes
                         ))
        override_prefix = 'override ' if should_override else ''

        # Rename reserved JS methods that conflict with Object.prototype (for static methods)
        method_name = func.name
        if static_prefix and method_name in RESERVED_JS_METHODS:
            method_name = RESERVED_JS_METHODS[method_name]

        sig_indent = self.indent()
        lines.append(f'{sig_indent}{visibility}{static_prefix}{override_prefix}{method_name}({params}): {return_type} {{')
        self.indent_level += 1

        # Everything appended from here is the function body; if the body turns out
        # to contain un-modelable assembly we discard it back to this marker and
        # emit a throwing stub instead.
        body_start = len(lines)

        # Declare named return parameters at start of function
        named_return_vars = []
        for r in func.return_parameters:
            if r.name:
                if getattr(getattr(r, '_nvar', None), 'num', False):
                    lines.append(f'{self.indent()}let {r.name}: number = 0;')
                else:
                    ts_type = self._type_converter.solidity_type_to_ts(r.type_name)
                    default_val = self._type_converter.default_value(ts_type)
                    lines.append(f'{self.indent()}let {r.name}: {ts_type} = {default_val};')
                named_return_vars.append(r.name)

        if func.body:
            for stmt in func.body.statements:
                lines.append(self._stmt.generate(stmt))
        self._ctx.current_nfunc = None

        # Add implicit return for named return parameters
        if named_return_vars and func.body:
            has_all_paths_return = self._all_paths_return(func.body.statements)
            if not has_all_paths_return:
                if len(named_return_vars) == 1:
                    lines.append(f'{self.indent()}return {named_return_vars[0]};')
                else:
                    lines.append(f'{self.indent()}return [{", ".join(named_return_vars)}];')

        # Add implicit return for functions with unnamed return parameters (default values)
        elif func.body and func.body.statements and return_type != 'void' and not named_return_vars:
            has_all_paths_return = self._all_paths_return(func.body.statements)
            if not has_all_paths_return:
                # Generate default return values for unnamed return parameters
                default_values = [
                    self._type_converter.default_value(
                        self._type_converter.solidity_type_to_ts(r.type_name)
                    )
                    for r in func.return_parameters
                ]
                if len(default_values) == 1:
                    lines.append(f'{self.indent()}return {default_values[0]};')
                else:
                    lines.append(f'{self.indent()}return [{", ".join(default_values)}];')

        # Handle virtual functions with no body
        if not func.body or (func.body and not func.body.statements):
            if named_return_vars:
                if len(named_return_vars) == 1:
                    lines.append(f'{self.indent()}return {named_return_vars[0]};')
                else:
                    lines.append(f'{self.indent()}return [{", ".join(named_return_vars)}];')
            elif return_type != 'void':
                lines.append(f'{self.indent()}throw new Error("Not implemented");')

        # Inline assembly with raw calldata/memory-buffer access can't be faithfully
        # simulated — replace the whole body with a throwing stub (a `throw`
        # satisfies any return type). Such functions are on-chain-only paths the
        # simulation never exercises; fail loudly if one ever does.
        if self._ctx.current_function_unmodelable:
            del lines[body_start:]
            lines.append(
                f'{self.indent()}throw new Error('
                f'"{method_name}: inline assembly with raw calldata/memory-buffer '
                f'access is not modeled in the simulation runtime.");'
            )

        # Rename `_argN` params to the declaring interface's canonical names, now
        # that the body text exists for the collision guard (__argNames metadata is
        # canonicalized unconditionally in ContractGenerator; the signature only
        # follows where no body identifier would collide).
        filled_params = self._interface_filled_params(func, '\n'.join(lines[body_start:]))
        if filled_params is not None:
            lines[body_start - 1] = (
                f'{sig_indent}{visibility}{static_prefix}{override_prefix}'
                f'{method_name}({filled_params}): {return_type} {{'
            )

        self.indent_level -= 1
        lines.append(f'{self.indent()}}}')
        lines.append('')

        self._ctx.current_local_vars = set()
        return '\n'.join(lines)

    # =========================================================================
    # OVERLOADED FUNCTIONS
    # =========================================================================

    def generate_overloaded_function(self, funcs: List[FunctionDefinition]) -> str:
        """Generate TypeScript code for overloaded functions.

        Combines overloaded Solidity functions into a single TypeScript function
        with optional parameters.
        """
        funcs_sorted = sorted(funcs, key=lambda f: len(f.parameters), reverse=True)
        main_func = funcs_sorted[0]
        shorter_funcs = funcs_sorted[1:]

        lines = []

        # Track local variables
        self._ctx.current_local_vars = set()
        for i, p in enumerate(main_func.parameters):
            param_name = p.name if p.name else f'_arg{i}'
            self._ctx.current_local_vars.add(param_name)
            if p.type_name:
                self._ctx.var_types[param_name] = p.type_name
        for r in main_func.return_parameters:
            if r.name:
                self._ctx.current_local_vars.add(r.name)
                if r.type_name:
                    self._ctx.var_types[r.name] = r.type_name

        min_param_count = min(len(f.parameters) for f in funcs)

        param_strs = []
        for i, p in enumerate(main_func.parameters):
            param_name = self._generate_param_name(p, i)
            param_type = self._type_converter.solidity_type_to_ts(p.type_name)
            if i >= min_param_count:
                param_strs.append(f'{param_name}?: {param_type}')
            else:
                param_strs.append(f'{param_name}: {param_type}')

        return_type = self._generate_return_type(main_func.return_parameters)

        visibility = self._get_visibility_modifier(main_func.visibility)

        is_override = any(f.is_override for f in funcs) and main_func.name in self.inherited_methods
        override_prefix = 'override ' if is_override else ''

        method_name = main_func.name

        lines.append(f'{self.indent()}{visibility}{override_prefix}{method_name}({", ".join(param_strs)}): {return_type} {{')
        self.indent_level += 1

        # Declare named return parameters
        named_return_vars = []
        for r in main_func.return_parameters:
            if r.name:
                ts_type = self._type_converter.solidity_type_to_ts(r.type_name)
                default_val = self._type_converter.default_value(ts_type)
                lines.append(f'{self.indent()}let {r.name}: {ts_type} = {default_val};')
                named_return_vars.append(r.name)

        if shorter_funcs and main_func.body:
            shorter = shorter_funcs[0]
            if len(shorter.parameters) < len(main_func.parameters):
                for i in range(len(shorter.parameters), len(main_func.parameters)):
                    extra_param = main_func.parameters[i]
                    extra_name = extra_param.name if extra_param.name else f'_arg{i}'

                    if shorter.body and shorter.body.statements:
                        for stmt in shorter.body.statements:
                            if isinstance(stmt, VariableDeclarationStatement):
                                for decl in stmt.declarations:
                                    if decl and decl.name == extra_name:
                                        init_expr = self._expr.generate(stmt.initial_value) if stmt.initial_value else 'undefined'
                                        lines.append(f'{self.indent()}if ({extra_name} === undefined) {{')
                                        lines.append(f'{self.indent()}  {extra_name} = {init_expr};')
                                        lines.append(f'{self.indent()}}}')
                                        break
                            else:
                                # Self-delegating shorter overload (e.g. `_f(a) { _f(a, g(a)); }`):
                                # the extra argument's expression in the delegated call IS the
                                # default for the merged optional parameter. Without this, the
                                # merged method would silently use `undefined`.
                                call = None
                                if isinstance(stmt, ExpressionStatement):
                                    call = stmt.expression
                                elif isinstance(stmt, ReturnStatement):
                                    call = stmt.expression
                                from ..parser.ast_nodes import FunctionCall, Identifier
                                if (isinstance(call, FunctionCall)
                                        and isinstance(call.function, Identifier)
                                        and call.function.name == main_func.name
                                        and len(call.arguments) > i):
                                    init_expr = self._expr.generate(call.arguments[i])
                                    lines.append(f'{self.indent()}if ({extra_name} === undefined) {{')
                                    lines.append(f'{self.indent()}  {extra_name} = {init_expr};')
                                    lines.append(f'{self.indent()}}}')
                                    break

            for stmt in main_func.body.statements:
                lines.append(self._stmt.generate(stmt))

        elif main_func.body:
            for stmt in main_func.body.statements:
                lines.append(self._stmt.generate(stmt))

        if named_return_vars and main_func.body:
            has_explicit_return = False
            if main_func.body.statements:
                last_stmt = main_func.body.statements[-1]
                has_explicit_return = isinstance(last_stmt, ReturnStatement)
            if not has_explicit_return:
                if len(named_return_vars) == 1:
                    lines.append(f'{self.indent()}return {named_return_vars[0]};')
                else:
                    lines.append(f'{self.indent()}return [{", ".join(named_return_vars)}];')

        self.indent_level -= 1
        lines.append(f'{self.indent()}}}')
        lines.append('')

        self._ctx.current_local_vars = set()
        return '\n'.join(lines)

    # =========================================================================
    # FUNCTION SIGNATURES
    # =========================================================================

    def generate_function_signature(
        self,
        func: FunctionDefinition,
        for_interface: bool = False,
        interface_property_names: Optional[Set[str]] = None,
    ) -> str:
        """Generate function signature for interface or method declaration.

        Args:
            func: The function definition
            for_interface: If True, may generate property syntax for declared state variable getters
            interface_property_names: Set of function names that should be generated as properties
                (from interface-properties.json). Only used when for_interface=True.
        """
        # For interfaces, declared property names generate property syntax instead of methods.
        # This handles the Solidity ambiguity where auto-generated getters for public state
        # variables look identical to hand-written functions in interface declarations.
        if (for_interface and
            interface_property_names and
            func.name in interface_property_names and
            not func.parameters and
            len(func.return_parameters) == 1):
            return_type = self._type_converter.solidity_type_to_ts(func.return_parameters[0].type_name)
            return f'{func.name}: {return_type}'

        params = ', '.join([
            f'{self._generate_param_name(p, i)}: {self._type_converter.solidity_type_to_ts(p.type_name)}'
            for i, p in enumerate(func.parameters)
        ])
        return_type = self._generate_return_type(func.return_parameters)
        return f'{func.name}({params}): {return_type}'

    # =========================================================================
    # HELPERS
    # =========================================================================

    def _generate_param_name(self, param: VariableDeclaration, index: int) -> str:
        """Generate a parameter name, using _ for unnamed parameters."""
        if param.name:
            return param.name
        return f'_arg{index}'

    def _interface_filled_params(self, func: FunctionDefinition, body_text: str) -> Optional[str]:
        """Params string with unnamed params renamed to the declaring interface's
        canonical names, or None when nothing changes. Source-named params always
        keep their name (the body references them); a canonical candidate is
        skipped when the word already appears in the body — an unnamed param's
        name is free to choose ONLY if nothing in the body could collide with or
        shadow it (locals, named returns, `this.x` state reads, call targets)."""
        registry = self._ctx._registry
        if registry is None or all(p.name for p in func.parameters):
            return None
        canonical = registry.get_canonical_param_names(
            self._ctx.current_class_name, func.name, len(func.parameters)
        )
        if not canonical:
            return None
        taken = {p.name for p in func.parameters if p.name}
        names: List[str] = []
        changed = False
        for i, p in enumerate(func.parameters):
            if p.name:
                names.append(p.name)
                continue
            candidate = canonical[i]
            if candidate in taken or re.search(rf'\b{re.escape(candidate)}\b', body_text):
                names.append(f'_arg{i}')
            else:
                names.append(candidate)
                taken.add(candidate)
                changed = True
        if not changed:
            return None
        return ', '.join(
            f'{n}: {self._type_converter.solidity_type_to_ts(p.type_name)}'
            for n, p in zip(names, func.parameters)
        )

    def _generate_return_type(self, params: List[VariableDeclaration], nf=None) -> str:
        """Generate return type from return parameters."""
        if not params:
            return 'void'
        types = ['number' if nf is not None and nf.ret_num[i]
                 else self._type_converter.solidity_type_to_ts(p.type_name)
                 for i, p in enumerate(params)]
        if len(params) == 1:
            return types[0]
        return f'[{", ".join(types)}]'

    def _all_paths_return(self, statements: List[Statement]) -> bool:
        """Check if all code paths through statements end with a return."""
        if not statements:
            return False

        last_stmt = statements[-1]

        if isinstance(last_stmt, ReturnStatement):
            return True

        if isinstance(last_stmt, IfStatement):
            if last_stmt.false_body is None:
                return False

            if isinstance(last_stmt.true_body, Block):
                true_returns = self._all_paths_return(last_stmt.true_body.statements)
            elif isinstance(last_stmt.true_body, ReturnStatement):
                true_returns = True
            else:
                true_returns = False

            if isinstance(last_stmt.false_body, Block):
                false_returns = self._all_paths_return(last_stmt.false_body.statements)
            elif isinstance(last_stmt.false_body, ReturnStatement):
                false_returns = True
            elif isinstance(last_stmt.false_body, IfStatement):
                false_returns = self._all_paths_return([last_stmt.false_body])
            else:
                false_returns = False

            return true_returns and false_returns

        return False

    def set_inherited_methods(self, methods: Set[str]) -> None:
        """Set the inherited methods for override detection."""
        self.inherited_methods = methods

    def _get_visibility_modifier(self, visibility: str) -> str:
        """Everything is emitted public: Solidity visibility is consensus-side
        encapsulation, meaningless in the client mirror — and off-chain consumers
        (e.g. munch's move-dynamic resolvers) read internal helpers directly."""
        return ''

    def _get_static_modifier(self) -> str:
        """Get static modifier. Libraries use instance methods (not static)."""
        return ''
