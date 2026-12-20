"""
Statement generation for Solidity to TypeScript transpilation.

This module handles the generation of TypeScript code from Solidity statement
AST nodes, including control flow, variable declarations, and special statements.
"""

from typing import List, Optional, TYPE_CHECKING

if TYPE_CHECKING:
    from .context import CodeGenerationContext
    from .expression import ExpressionGenerator
    from .type_converter import TypeConverter

from .base import BaseGenerator
from .yul import YulTranspiler
from ..parser.ast_nodes import (
    Statement,
    Block,
    ExpressionStatement,
    VariableDeclarationStatement,
    IfStatement,
    ForStatement,
    WhileStatement,
    DoWhileStatement,
    ReturnStatement,
    EmitStatement,
    RevertStatement,
    BreakStatement,
    ContinueStatement,
    DeleteStatement,
    AssemblyStatement,
    Expression,
    BinaryOperation,
    IndexAccess,
    MemberAccess,
    Identifier,
    FunctionCall,
    TupleExpression,
    VariableDeclaration,
)


class StatementGenerator(BaseGenerator):
    """
    Generates TypeScript code from Solidity statement AST nodes.

    This class handles all statement types including:
    - Blocks (groups of statements)
    - Variable declarations
    - Control flow (if, for, while, do-while)
    - Returns, breaks, continues
    - Emit (events) and revert
    - Delete statements
    - Assembly blocks (Yul)
    """

    def __init__(
        self,
        ctx: 'CodeGenerationContext',
        expr_generator: 'ExpressionGenerator',
        type_converter: 'TypeConverter',
    ):
        """
        Initialize the statement generator.

        Args:
            ctx: The code generation context
            expr_generator: The expression generator
            type_converter: The type converter
        """
        super().__init__(ctx)
        self._expr = expr_generator
        self._type_converter = type_converter
        self._yul_transpiler = YulTranspiler(known_constants=ctx.known_constants)

    # =========================================================================
    # MAIN DISPATCH
    # =========================================================================

    def generate(self, stmt: Statement) -> str:
        """Generate TypeScript code from a statement AST node.

        Args:
            stmt: The statement AST node

        Returns:
            The TypeScript code string
        """
        if isinstance(stmt, Block):
            return self.generate_block(stmt)
        elif isinstance(stmt, VariableDeclarationStatement):
            return self.generate_variable_declaration_statement(stmt)
        elif isinstance(stmt, IfStatement):
            return self.generate_if_statement(stmt)
        elif isinstance(stmt, ForStatement):
            return self.generate_for_statement(stmt)
        elif isinstance(stmt, WhileStatement):
            return self.generate_while_statement(stmt)
        elif isinstance(stmt, DoWhileStatement):
            return self.generate_do_while_statement(stmt)
        elif isinstance(stmt, ReturnStatement):
            return self.generate_return_statement(stmt)
        elif isinstance(stmt, EmitStatement):
            return self.generate_emit_statement(stmt)
        elif isinstance(stmt, RevertStatement):
            return self.generate_revert_statement(stmt)
        elif isinstance(stmt, BreakStatement):
            return f'{self.indent()}break;'
        elif isinstance(stmt, ContinueStatement):
            return f'{self.indent()}continue;'
        elif isinstance(stmt, DeleteStatement):
            return self.generate_delete_statement(stmt)
        elif isinstance(stmt, AssemblyStatement):
            return self.generate_assembly_statement(stmt)
        elif isinstance(stmt, ExpressionStatement):
            return self._generate_expression_statement(stmt)

        return f'{self.indent()}// Unknown statement'

    # =========================================================================
    # BLOCKS
    # =========================================================================

    def generate_block(self, block: Block) -> str:
        """Generate TypeScript code for a block of statements."""
        lines = []
        lines.append(f'{self.indent()}{{')
        self.indent_level += 1
        for stmt in block.statements:
            lines.append(self.generate(stmt))
        self.indent_level -= 1
        lines.append(f'{self.indent()}}}')
        return '\n'.join(lines)

    # =========================================================================
    # EXPRESSION STATEMENTS
    # =========================================================================

    def _generate_expression_statement(self, stmt: ExpressionStatement) -> str:
        """Generate expression statement with special handling for nested mapping assignments."""
        expr = stmt.expression

        # Check if this is an assignment to a mapping
        if isinstance(expr, BinaryOperation) and expr.operator in ('=', '+=', '-=', '*=', '/='):
            left = expr.left

            # Check for nested IndexAccess on left side (mapping[key1][key2] = value)
            if isinstance(left, IndexAccess) and isinstance(left.base, IndexAccess):
                # This is a nested mapping access like mapping[a][b] = value
                init_lines = self._generate_nested_mapping_init(left.base)
                main_expr = f'{self.indent()}{self._expr.generate(expr)};'
                if init_lines:
                    return init_lines + '\n' + main_expr
                return main_expr

            # Check for compound assignment on simple mapping (mapping[key] += value)
            if isinstance(left, IndexAccess) and expr.operator in ('+=', '-=', '*=', '/='):
                left_expr = self._expr.generate(left)
                init_line = f'{self.indent()}{left_expr} ??= 0n;'
                main_expr = f'{self.indent()}{self._expr.generate(expr)};'
                return init_line + '\n' + main_expr

        tuple_lines = self._num_tuple_assignment(expr)
        if tuple_lines is not None:
            return tuple_lines
        return f'{self.indent()}{self._expr.gen_effect(expr)};'

    # -- number-typed tuple targets ------------------------------------------------------------

    def _source_reprs(self, src, n: int):
        """Per-component (is_num, range) of a tuple-valued source, or None if not a call."""
        nf = getattr(src, '_nfunc', None) if isinstance(src, FunctionCall) else None
        rngs = getattr(src, '_ncomp_rngs', None) or [None] * n
        if nf is not None and len(nf.ret_num) == n:
            return [(nf.ret_num[i], rngs[i]) for i in range(n)]
        return [(False, rngs[i]) for i in range(n)]

    def _convert_component(self, code: str, src_num: bool, dst_num: bool, r) -> str:
        if src_num == dst_num:
            return code
        if dst_num:
            return self._expr.big_code_to_num(code, r)
        return self._expr.num_code_to_big(code, r)

    def _temp_name(self) -> str:
        n = getattr(self._ctx, '_ntemp', 0)
        self._ctx._ntemp = n + 1
        return f'__t{n}'

    def _num_tuple_assignment(self, expr) -> Optional[str]:
        """`(a, b) = src` where a target's representation differs from the source's."""
        if not (isinstance(expr, BinaryOperation) and expr.operator == '='
                and isinstance(expr.left, TupleExpression)):
            return None
        comps = expr.left.components
        dst = [bool(getattr(getattr(c, '_nvar', None), 'num', False)) if isinstance(c, Identifier)
               else False for c in comps]
        if isinstance(expr.right, TupleExpression) and len(expr.right.components) == len(comps):
            if not any(dst):
                return None
            parts = [self._expr.gen_num(r) if d else self._expr.generate(r)
                     for d, r in zip(dst, expr.right.components)]
            names = ', '.join(self._expr.generate(c) if c is not None and not d else
                              (c.name if c is not None else '') for c, d in zip(comps, dst))
            return f'{self.indent()}[{names}] = [{", ".join(parts)}];'
        src = self._source_reprs(expr.right, len(comps))
        if all(sn == d for (sn, _), d, c in zip(src, dst, comps) if c is not None):
            if not any(dst):
                return None
            names = ', '.join(c.name if c is not None and d else
                              (self._expr.generate(c) if c is not None else '')
                              for c, d in zip(comps, dst))
            return f'{self.indent()}[{names}] = {self._expr.generate(expr.right)};'
        t = self._temp_name()
        lines = [f'{self.indent()}const {t} = {self._expr.generate(expr.right)};']
        for i, (c, d) in enumerate(zip(comps, dst)):
            if c is None:
                continue
            target = c.name if d else self._expr.generate(c)
            sn, r = src[i]
            lines.append(f'{self.indent()}{target} = {self._convert_component(f"{t}[{i}]", sn, d, r)};')
        return '\n'.join(lines)

    def _generate_nested_mapping_init(self, access: IndexAccess) -> str:
        """Generate initialization for nested mapping intermediate keys."""
        lines = []

        # Check if this is actually a mapping (not an array)
        base_var_name = self._type_converter.base_var_name(access)
        if base_var_name and base_var_name in self._ctx.var_types:
            type_info = self._ctx.var_types[base_var_name]
            if type_info and not type_info.is_mapping:
                return ''

        base_expr = self._expr.generate(access)

        # Recursively handle deeper nesting
        if isinstance(access.base, IndexAccess):
            deeper_init = self._generate_nested_mapping_init(access.base)
            if deeper_init:
                lines.append(deeper_init)

        init_value = self._type_converter.mapping_init_value(access)
        lines.append(f'{self.indent()}{base_expr} ??= {init_value};')

        return '\n'.join(lines)

    # =========================================================================
    # VARIABLE DECLARATIONS
    # =========================================================================

    def generate_variable_declaration_statement(self, stmt: VariableDeclarationStatement) -> str:
        """Generate TypeScript code for a variable declaration statement."""
        # Track declared variable names and types
        for decl in stmt.declarations:
            if decl and decl.name:
                self._ctx.current_local_vars.add(decl.name)
                if decl.type_name:
                    self._ctx.var_types[decl.name] = decl.type_name

        # Filter out None declarations for counting
        non_none_decls = [d for d in stmt.declarations if d is not None]

        # If there's only one actual declaration and no None entries, use simple let
        if len(stmt.declarations) == 1 and stmt.declarations[0] is not None:
            decl = stmt.declarations[0]
            if getattr(getattr(decl, '_nvar', None), 'num', False):
                return f'{self.indent()}let {decl.name}: number = {self._num_init(stmt.initial_value)};'
            ts_type = self._type_converter.solidity_type_to_ts(decl.type_name)
            if stmt.initial_value:
                # Check if this is a storage reference to a struct in a mapping
                storage_init = self._get_storage_init_statement(decl, stmt.initial_value, ts_type)
                if storage_init:
                    return storage_init

                init_expr = self._expr.generate(stmt.initial_value)
                init_expr = self._type_converter.add_mapping_default(
                    stmt.initial_value,
                    ts_type,
                    init_expr,
                    decl.type_name,
                )
                # bytes32 initialized with string literal: convert to hex-padded bytes32
                init_expr = self._type_converter.convert_bytes_string_literal(
                    decl.type_name,
                    stmt.initial_value,
                    init_expr,
                )
                init = f' = {init_expr}'
            else:
                default_val = self._type_converter.default_value(ts_type, decl.type_name)
                init = f' = {default_val}'
            return f'{self.indent()}let {decl.name}: {ts_type}{init};'
        else:
            # Tuple declaration
            decls = stmt.declarations
            dst = [bool(getattr(getattr(d, '_nvar', None), 'num', False)) if d else False for d in decls]
            if any(dst) and stmt.initial_value is not None:
                src = self._source_reprs(stmt.initial_value, len(decls))
                if any(sn != d for (sn, _), d, dd in zip(src, dst, decls) if dd is not None):
                    t = self._temp_name()
                    lines = [f'{self.indent()}const {t} = {self._expr.generate(stmt.initial_value)};']
                    for i, (d, isn) in enumerate(zip(decls, dst)):
                        if d is None:
                            continue
                        sn, r = src[i]
                        ts = 'number' if isn else self._type_converter.solidity_type_to_ts(d.type_name)
                        lines.append(f'{self.indent()}let {d.name}: {ts} = '
                                     f'{self._convert_component(f"{t}[{i}]", sn, isn, r)};')
                    return '\n'.join(lines)
            names = ', '.join([d.name if d else '' for d in stmt.declarations])
            init = self._expr.generate(stmt.initial_value) if stmt.initial_value else ''

            # Check if this is an abi.decode with small integer types that need BigInt conversion
            small_int_conversions = self._get_small_int_conversions_from_decode(stmt)
            if small_int_conversions:
                # Use temp names for small int values, then convert to bigint
                temp_names = []
                for d in stmt.declarations:
                    if d and d.name in small_int_conversions:
                        temp_names.append(f'_{d.name}')
                    else:
                        temp_names.append(d.name if d else '')
                temp_names_str = ', '.join(temp_names)

                lines = [f'{self.indent()}let [{temp_names_str}] = {init};']
                for var_name in small_int_conversions:
                    lines.append(f'{self.indent()}let {var_name} = BigInt(_{var_name});')
                return '\n'.join(lines)

            # `let`, not `const` — Solidity permits reassigning tuple-destructured locals
            # (e.g. Engine._concatTeams onto getTeams results), matching the single-decl policy.
            return f'{self.indent()}let [{names}] = {init};'

    def _num_init(self, init) -> str:
        """Initializer of a number-typed local (mapping reads keep their zero default)."""
        if init is None:
            return '0'
        if getattr(init, '_nk', None) in ('num', 'lit'):
            return self._expr.gen_num(init)
        code = self._type_converter.add_mapping_default(
            init, 'bigint', self._expr.generate(init), None)
        return self._expr.big_code_to_num(code, getattr(init, '_nr', None))

    def _get_storage_init_statement(
        self,
        decl: VariableDeclaration,
        init_value: Expression,
        ts_type: str
    ) -> Optional[str]:
        """Generate storage initialization for struct references from mappings."""
        if decl.storage_location != 'storage':
            return None

        if not (ts_type.startswith('Structs.') or ts_type in self._ctx.known_structs):
            return None

        if not isinstance(init_value, IndexAccess):
            return None

        is_mapping_access = False
        mapping_var_name = None

        if isinstance(init_value.base, Identifier):
            var_name = init_value.base.name
            if var_name in self._ctx.var_types:
                type_info = self._ctx.var_types[var_name]
                is_mapping_access = type_info.is_mapping
                mapping_var_name = var_name

        if isinstance(init_value.base, MemberAccess):
            if isinstance(init_value.base.expression, Identifier) and init_value.base.expression.name == 'this':
                member_name = init_value.base.member
                if member_name in self._ctx.var_types:
                    type_info = self._ctx.var_types[member_name]
                    is_mapping_access = type_info.is_mapping
                    mapping_var_name = member_name

        if not is_mapping_access:
            return None

        mapping_expr = self._expr.generate(init_value.base)
        key_expr = self._expr.generate(init_value.index)

        needs_number_key = False
        if mapping_var_name and mapping_var_name in self._ctx.var_types:
            type_info = self._ctx.var_types[mapping_var_name]
            if type_info.is_mapping and type_info.key_type:
                key_type_name = type_info.key_type.name if type_info.key_type.name else ''
                needs_number_key = key_type_name.startswith('uint') or key_type_name.startswith('int')

        if needs_number_key and not key_expr.startswith('Number('):
            key_expr = f'Number({key_expr})'

        default_value = self._type_converter.default_value(ts_type, decl.type_name)

        # One expression, so the key is evaluated (and the entry looked up) once, as in Solidity.
        return f'{self.indent()}let {decl.name}: {ts_type} = ({mapping_expr}[{key_expr}] ??= {default_value});'

    def _get_small_int_conversions_from_decode(self, stmt: VariableDeclarationStatement) -> List[str]:
        """Get list of variable names that need BigInt conversion from abi.decode.

        When abi.decode decodes small integer types (int8-int32, uint8-uint32),
        viem returns number instead of bigint. Since the transpiler assumes all
        integers are bigint, we need to convert these values.

        Returns list of variable names that need conversion.
        """
        if not stmt.initial_value:
            return []

        # Check if initial value is abi.decode call
        if not isinstance(stmt.initial_value, FunctionCall):
            return []

        func = stmt.initial_value.function
        if not isinstance(func, MemberAccess):
            return []

        if not isinstance(func.expression, Identifier) or func.expression.name != 'abi':
            return []

        if func.member != 'decode':
            return []

        # Get the types argument (second argument to abi.decode)
        if len(stmt.initial_value.arguments) < 2:
            return []

        types_arg = stmt.initial_value.arguments[1]

        # For multi-value decode, types_arg should be a TupleExpression
        from ..parser.ast_nodes import TupleExpression, TypeCast
        if not isinstance(types_arg, TupleExpression):
            return []

        small_int_types = {
            'int8', 'int16', 'int24', 'int32',
            'uint8', 'uint16', 'uint24', 'uint32',
        }

        # Map type indices to variable names that need conversion
        conversions = []
        for type_comp, decl in zip(types_arg.components, stmt.declarations):
            if decl is None:
                continue

            type_name = None
            if isinstance(type_comp, Identifier):
                # Check if it's an enum (enums should stay as number, not converted)
                if type_comp.name in self._ctx.known_enums:
                    continue
                type_name = type_comp.name
            elif isinstance(type_comp, TypeCast):
                type_name = type_comp.type_name.name

            if type_name and type_name in small_int_types:
                conversions.append(decl.name)

        return conversions

    # =========================================================================
    # CONTROL FLOW
    # =========================================================================

    def _generate_body_statements(self, body: Statement, lines: List[str]) -> None:
        """Generate statements from a body (Block or single statement)."""
        if isinstance(body, Block):
            for s in body.statements:
                lines.append(self.generate(s))
        else:
            lines.append(self.generate(body))

    def generate_if_statement(self, stmt: IfStatement) -> str:
        """Generate TypeScript code for an if statement."""
        lines = []
        cond = self._expr.generate(stmt.condition)
        lines.append(f'{self.indent()}if ({cond}) {{')
        self.indent_level += 1
        self._generate_body_statements(stmt.true_body, lines)
        self.indent_level -= 1
        lines.append(f'{self.indent()}}}')

        if stmt.false_body:
            if isinstance(stmt.false_body, IfStatement):
                lines[-1] = f'{self.indent()}}} else {self.generate_if_statement(stmt.false_body).strip()}'
            else:
                lines.append(f'{self.indent()}else {{')
                self.indent_level += 1
                self._generate_body_statements(stmt.false_body, lines)
                self.indent_level -= 1
                lines.append(f'{self.indent()}}}')

        return '\n'.join(lines)

    def generate_for_statement(self, stmt: ForStatement) -> str:
        """Generate TypeScript code for a for statement."""
        lines = []

        init = ''
        if stmt.init:
            if isinstance(stmt.init, VariableDeclarationStatement):
                decl = stmt.init.declarations[0]
                if decl.name:
                    self._ctx.current_local_vars.add(decl.name)
                    if decl.type_name:
                        self._ctx.var_types[decl.name] = decl.type_name
                ts_type = self._type_converter.solidity_type_to_ts(decl.type_name)
                if getattr(getattr(decl, '_nvar', None), 'num', False):
                    init = f'let {decl.name}: number = {self._num_init(stmt.init.initial_value)}'
                else:
                    if stmt.init.initial_value:
                        init_val = self._expr.generate(stmt.init.initial_value)
                    else:
                        init_val = self._type_converter.default_value(ts_type)
                    init = f'let {decl.name}: {ts_type} = {init_val}'
            else:
                init = self._expr.generate(stmt.init.expression)

        cond = self._expr.generate(stmt.condition) if stmt.condition else ''
        post = self._expr.gen_effect(stmt.post) if stmt.post else ''

        lines.append(f'{self.indent()}for ({init}; {cond}; {post}) {{')
        self.indent_level += 1
        if stmt.body:
            self._generate_body_statements(stmt.body, lines)
        self.indent_level -= 1
        lines.append(f'{self.indent()}}}')
        return '\n'.join(lines)

    def generate_while_statement(self, stmt: WhileStatement) -> str:
        """Generate TypeScript code for a while statement."""
        lines = []
        cond = self._expr.generate(stmt.condition)
        lines.append(f'{self.indent()}while ({cond}) {{')
        self.indent_level += 1
        self._generate_body_statements(stmt.body, lines)
        self.indent_level -= 1
        lines.append(f'{self.indent()}}}')
        return '\n'.join(lines)

    def generate_do_while_statement(self, stmt: DoWhileStatement) -> str:
        """Generate TypeScript code for a do-while statement."""
        lines = []
        lines.append(f'{self.indent()}do {{')
        self.indent_level += 1
        self._generate_body_statements(stmt.body, lines)
        self.indent_level -= 1
        cond = self._expr.generate(stmt.condition)
        lines.append(f'{self.indent()}}} while ({cond});')
        return '\n'.join(lines)

    # =========================================================================
    # RETURN / BREAK / CONTINUE
    # =========================================================================

    def generate_return_statement(self, stmt: ReturnStatement) -> str:
        """Generate TypeScript code for a return statement."""
        if stmt.expression:
            nf = getattr(self._ctx, 'current_nfunc', None)
            if nf is not None and any(nf.ret_num):
                return self._num_return(nf, stmt.expression)
            return f'{self.indent()}return {self._expr.generate(stmt.expression)};'
        return f'{self.indent()}return;'

    def _num_return(self, nf, e) -> str:
        n = len(nf.ret_num)
        if n == 1:
            return f'{self.indent()}return {self._expr.gen_num(e)};'
        if isinstance(e, TupleExpression) and len(e.components) == n:
            parts = [self._expr.gen_num(c) if nf.ret_num[i] else self._expr.generate(c)
                     for i, c in enumerate(e.components)]
            return f'{self.indent()}return [{", ".join(parts)}];'
        src = self._source_reprs(e, n)
        if all(sn == d for (sn, _), d in zip(src, nf.ret_num)):
            return f'{self.indent()}return {self._expr.generate(e)};'
        t = self._temp_name()
        parts = [self._convert_component(f'{t}[{i}]', src[i][0], nf.ret_num[i], src[i][1])
                 for i in range(n)]
        return (f'{self.indent()}const {t} = {self._expr.generate(e)};\n'
                f'{self.indent()}return [{", ".join(parts)}];')

    # =========================================================================
    # DELETE
    # =========================================================================

    def generate_delete_statement(self, stmt: DeleteStatement) -> str:
        """Generate TypeScript code for a delete statement."""
        if getattr(getattr(stmt.expression, '_nvar', None), 'num', False):
            return f'{self.indent()}{stmt.expression.name} = 0;'
        expr = self._expr.generate(stmt.expression)
        default_value = self._type_converter.delete_default(stmt.expression)
        if default_value is not None:
            return f'{self.indent()}{expr} = {default_value};'
        return f'{self.indent()}delete {expr};'

    # =========================================================================
    # EMIT / REVERT
    # =========================================================================

    def generate_emit_statement(self, stmt: EmitStatement) -> str:
        """Generate TypeScript code for an emit statement (event logging)."""
        if isinstance(stmt.event_call, FunctionCall):
            if isinstance(stmt.event_call.function, Identifier):
                event_name = stmt.event_call.function.name
                # Collect positional args, then named args (event emission doesn't need names)
                all_args = [self._expr.generate(a) for a in stmt.event_call.arguments]
                all_args.extend(self._expr.generate(v) for v in stmt.event_call.named_arguments.values())
                if all_args:
                    return f'{self.indent()}this._emitEvent("{event_name}", {", ".join(all_args)});'
                return f'{self.indent()}this._emitEvent("{event_name}");'
        expr = self._expr.generate(stmt.event_call)
        return f'{self.indent()}this._emitEvent({expr});'

    def generate_revert_statement(self, stmt: RevertStatement) -> str:
        """Generate TypeScript code for a revert statement."""
        if stmt.error_call:
            if isinstance(stmt.error_call, Identifier):
                return f'{self.indent()}throw new Error("{stmt.error_call.name}");'
            elif isinstance(stmt.error_call, FunctionCall):
                error = stmt.error_call.function
                if isinstance(error, (Identifier, MemberAccess)):
                    error_name = error.member if isinstance(error, MemberAccess) else error.name
                    return f'{self.indent()}throw new Error("{error_name}");'
            return f'{self.indent()}throw new Error({self._expr.generate(stmt.error_call)});'
        return f'{self.indent()}throw new Error("Revert");'

    # =========================================================================
    # ASSEMBLY
    # =========================================================================

    def _slot_layout_of(self, var_name: str, index: int = 0):
        """(slot layout, member TypeNames) for a struct-typed local, or None.

        Assembly reaching a raw slot has to be reconciled with the modelled
        fields; only the statement layer knows local variable types.
        """
        from ..type_system.slots import slot_at

        registry = getattr(self._ctx, '_registry', None)
        if registry is None:
            return None
        type_name = self._ctx.var_types.get(var_name)
        if type_name is None or not getattr(type_name, 'name', None):
            return None
        struct = registry.struct_defs.get(type_name.name)
        if struct is None:
            return None
        layout = slot_at(
            struct,
            index,
            enum_names=registry.enums,
            struct_names=registry.structs,
            structs=registry.struct_defs,
        )
        if layout is None:
            return None
        member_types = {m.name: m.type_name for m in struct.members}
        return layout, member_types

    def generate_assembly_statement(self, stmt: AssemblyStatement) -> str:
        """Generate TypeScript code for an assembly block (transpiled from Yul)."""
        # The parsed block when the front end could parse it; else the text, so the
        # transpiler reports the parse error.
        yul = stmt.block.yul if stmt.block.yul is not None else stmt.block.code
        ts_code = self._yul_transpiler.transpile(yul, self._slot_layout_of)
        if self._yul_transpiler.unmodelable:
            self._ctx.current_function_unmodelable = True
        lines = []
        lines.append(f'{self.indent()}// Assembly block (transpiled from Yul)')
        for line in ts_code.split('\n'):
            lines.append(f'{self.indent()}{line}')
        return '\n'.join(lines)
