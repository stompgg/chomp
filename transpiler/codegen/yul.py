"""
Yul/Assembly transpiler for inline assembly blocks.

This module handles the conversion of Yul (inline assembly) code to
TypeScript equivalents for storage operations and other low-level functions.
It walks the Yul AST from the shared front end (`parser/yul.py`).
"""

import re
from typing import Dict, List, Optional, Union

from ..parser.yul import (
    YulAssignment,
    YulBlock,
    YulBreak,
    YulContinue,
    YulExpression,
    YulExpressionStatement,
    YulFor,
    YulFunctionCall,
    YulIdentifier,
    YulIf,
    YulLeave,
    YulLet,
    YulLiteral,
    YulNode,
    YulOffsetAccess,
    YulSlotAccess,
    YulSwitch,
    parse_yul,
)

# Bigint literals (decimal or hex) — statically bigint, never need a BigInt() wrap.
_BIGINT_LITERAL_RE = re.compile(r'(?:0x[0-9a-fA-F]+|\d+)n')


# =============================================================================
# YUL CODE GENERATOR (AST -> TypeScript)
# =============================================================================

# Dispatch tables for Yul opcode -> TypeScript translation
_BINARY_OPS = {
    'add': '+', 'sub': '-', 'mul': '*', 'exp': '**',
    'and': '&', 'or': '|', 'xor': '^',
}

_SHIFT_OPS = {'shl': '<<', 'shr': '>>'}

_COMPARISON_OPS = {'eq': '===', 'lt': '<', 'gt': '>'}

# Signed comparisons read both words as two's-complement int256.
_SIGNED_COMPARISON_OPS = {'slt': '<', 'sgt': '>'}

# Division-family ops: x / 0 and x % 0 are 0 on the EVM, where JS BigInt throws. The signed pair
# reads both words as int256 (BigInt division and remainder truncate toward zero, as sdiv and
# smod do) and wraps the result back to a uint256 word.
_DIVISION_OPS = {'div': ('/', False), 'mod': ('%', False), 'sdiv': ('/', True), 'smod': ('%', True)}

_TERNARY_MOD_OPS = {'addmod': '+', 'mulmod': '*'}

_CONTEXT_VALUES = {
    'caller': 'this._msgSender()',
    'callvalue': 'this._msg.value',
    'timestamp': 'BigInt(Math.floor(Date.now() / 1000))',
    'number': '0n  // block number placeholder',
    'gas': '1000000n  // gas placeholder',
    'gasprice': '1000000n  // gas placeholder',
    'origin': 'this._msg.sender',
    'chainid': '31337n  // chainid placeholder',
    'balance': '0n  // balance placeholder',
    'selfbalance': '0n  // selfbalance placeholder',
    'blockhash': '"0x0000000000000000000000000000000000000000000000000000000000000000"',
    'coinbase': '"0x0000000000000000000000000000000000000000"',
    'difficulty': '0n  // difficulty/prevrandao placeholder',
    'prevrandao': '0n  // difficulty/prevrandao placeholder',
    'gaslimit': '30000000n  // gaslimit placeholder',
    'basefee': '0n  // basefee placeholder',
    'datasize': '0n',
    'dataoffset': '0n',
}

_ZERO_OPS = frozenset({
    'mload', 'calldataload', 'returndatasize', 'codesize',
    'extcodesize', 'returndatacopy', 'codecopy', 'extcodecopy',
    'extcodehash', 'calldatacopy', 'calldatasize',
})

# Raw calldata reads. These have no faithful equivalent in the simulation's value
# model — `bytes` are JS strings and there is no calldata address space — so a
# function whose assembly uses them is stubbed (throws) rather than mistranslated.
# Reading another contract's code is stubbed too: deployed code isn't modelled.
_UNMODELABLE_OPS = frozenset({'calldataload', 'calldatacopy', 'calldatasize', 'extcodecopy'})


class YulTranspiler:
    """
    Transpiler for Yul/inline assembly code.

    Converts Yul assembly blocks to equivalent TypeScript code for
    simulation purposes using a proper AST-based approach.

    Key Yul operations and their TypeScript equivalents:
    - sload(slot) -> this._storageRead(slotKey)
    - sstore(slot, value) -> this._storageWrite(slotKey, value)
    - var.slot -> get storage key for variable
    - mstore/mload -> memory operations (usually no-op for simulation)
    """

    def __init__(self, known_constants: set = None):
        """Initialize with optional set of known constant names.

        Args:
            known_constants: Set of constant names that should be prefixed with 'Constants.'
        """
        self._known_constants = known_constants or set()
        self._warnings: List[str] = []
        self._unmodelable = False
        # var name -> (SlotLayout, {member: TypeName}); set per block by the
        # caller, which is the only layer that knows local variable types.
        self._slot_resolver = None

    @property
    def warnings(self) -> List[str]:
        """Get warnings generated during transpilation."""
        return self._warnings

    @property
    def unmodelable(self) -> bool:
        """True if the last transpiled block used raw calldata/offset access that
        cannot be faithfully simulated — the caller should stub the function."""
        return self._unmodelable

    # =====================================================================
    # Whole-slot access against the modelled fields
    # =====================================================================

    def _slot_target(self, expr, slot_vars: Dict[str, str]):
        """(var name, layout, member types) for a slot expression, or None."""
        if self._slot_resolver is None:
            return None
        ref = self._slot_ref(expr, slot_vars)
        if ref is None:
            return None
        name, index = ref
        resolved = self._slot_resolver(name, index)
        if resolved is None:
            return None
        layout, member_types = resolved
        # The shadow store only carries undeclared bits for slot 0.
        if index != 0 and layout.has_free_bits:
            return None
        return name, layout, member_types

    def _slot_ref(self, expr, slot_vars: Dict[str, str]):
        """(var name, slot index) for `x.slot` or `add(x.slot, N)`, or None."""
        if isinstance(expr, YulSlotAccess):
            return expr.variable, 0
        if isinstance(expr, YulIdentifier) and expr.name in slot_vars:
            return slot_vars[expr.name], 0
        if isinstance(expr, YulFunctionCall) and expr.name == 'add' and len(expr.arguments) == 2:
            base, offset = expr.arguments
            ref = self._slot_ref(base, slot_vars)
            if ref is not None and isinstance(offset, YulLiteral) and str(offset.value).isdigit():
                return ref[0], ref[1] + int(offset.value)
        return None

    @staticmethod
    def _member_pack(access: str, tn) -> Optional[str]:
        """Widen a member to its slot bits as a bigint expression."""
        t = (tn.name or '').strip() if tn is not None else ''
        if not t or (tn is not None and (tn.is_array or tn.is_mapping)):
            return None
        if t == 'bool':
            return f'({access} ? 1n : 0n)'
        if t.startswith('uint') or t.startswith('bytes') or t == 'address':
            return f'BigInt({access})'
        if t.startswith('int'):
            bits = t[3:] or '256'
            return f'BigInt.asUintN({bits}, BigInt({access}))'
        # enums are numbers; every other user-defined name is a contract ref
        return f'__addrWord({access})'

    @staticmethod
    def _member_unpack(word: str, tn, bits: int) -> Optional[str]:
        """Narrow a slot-bit slice back to a member value."""
        t = (tn.name or '').strip() if tn is not None else ''
        mask = f'{hex((1 << bits) - 1)}n'
        if not t or (tn is not None and (tn.is_array or tn.is_mapping)):
            return None
        if t == 'bool':
            return f'((({word}) & {mask}) !== 0n)'
        if t.startswith('uint'):
            return f'((({word}) & {mask}))'
        if t.startswith('int'):
            return f'BigInt.asIntN({t[3:] or "256"}, ({word}))'
        if t == 'address' or not (t.startswith('bytes')):
            return f'Contract.at((({word}) & {mask}))'
        return None

    def _emit_slot_read(self, target) -> Optional[str]:
        name, layout, member_types = target
        terms = []
        for f in layout.fields:
            packed = self._member_pack(f'{name}.{f.name}', member_types.get(f.name))
            if packed is None:
                return None
            terms.append(packed if f.bit_offset == 0 else f'({packed} << {f.bit_offset}n)')
        if layout.has_free_bits:
            # Bits no member declares still need somewhere to live; the shadow
            # slot store keeps carrying exactly those.
            terms.append(
                f'(this._storageRead({name} as any) '
                f'& {hex(layout.free_mask)}n)'
            )
        return '(' + ' | '.join(terms) + ')' if terms else '0n'

    def _emit_slot_write(self, target, value: str, prefix: str) -> Optional[str]:
        name, layout, member_types = target
        tmp = '__slotWord'
        # Braces scope the temporary: a function may write many slots.
        lines = [f'{prefix}{{', f'{prefix}const {tmp} = BigInt({value});']
        for f in layout.fields:
            src = tmp if f.bit_offset == 0 else f'({tmp} >> {f.bit_offset}n)'
            tn = member_types.get(f.name)
            if tn is not None and (tn.name or '').strip() == 'address':
                # Addresses are strings compared by value, so an unchanged member must
                # keep its exact spelling.
                bits = f'(({src}) & {hex((1 << f.bit_width) - 1)}n)'
                lines.append(
                    f"{prefix}if (BigInt({name}.{f.name}) !== {bits}) "
                    f"{name}.{f.name} = '0x' + {bits}.toString(16).padStart(40, '0');"
                )
                continue
            val = self._member_unpack(src, tn, f.bit_width)
            if val is None:
                return None
            lines.append(f'{prefix}{name}.{f.name} = {val};')
        if layout.has_free_bits:
            lines.append(
                f'{prefix}this._storageWrite({name} as any, '
                f'{tmp} & {hex(layout.free_mask)}n);'
            )
        lines.append(f'{prefix}}}')
        return '\n'.join(lines)

    def transpile(self, yul_code: Union[str, YulBlock], slot_resolver=None) -> str:
        """
        Transpile a Yul assembly block to TypeScript.

        Args:
            yul_code: The raw Yul code string, or its already-parsed YulBlock

        Returns:
            TypeScript code equivalent
        """
        self._warnings = []
        self._unmodelable = False
        self._slot_resolver = slot_resolver
        slot_vars: Dict[str, str] = {}

        try:
            ast = yul_code if isinstance(yul_code, YulBlock) else parse_yul(yul_code)
            # Flag raw calldata/offset access before codegen — codegen no-ops mstore
            # without descending into its value, so an AST walk is the reliable
            # place to spot calldataload nested inside a discarded write.
            self._scan_unmodelable(ast)
            return self._generate_block_contents(ast, slot_vars, indent=0)
        except SyntaxError as e:
            self._warnings.append(f"Yul parse error: {e}")
            return f'// Yul parse error: {e}'

    def _scan_unmodelable(self, node) -> None:
        """Walk the Yul AST and set `_unmodelable` if it reads raw calldata
        (`calldataload`/`calldatacopy`) or dereferences a calldata/slice `.offset`
        pointer — neither has a faithful equivalent in the simulation."""
        if node is None:
            return
        if isinstance(node, YulOffsetAccess):
            self._unmodelable = True
            return
        if isinstance(node, YulFunctionCall):
            if node.name in _UNMODELABLE_OPS:
                self._unmodelable = True
            for arg in node.arguments:
                self._scan_unmodelable(arg)
            return
        if isinstance(node, YulBlock):
            for stmt in node.statements:
                self._scan_unmodelable(stmt)
            return
        if isinstance(node, (YulLet, YulAssignment)):
            self._scan_unmodelable(node.value)
            return
        if isinstance(node, YulIf):
            self._scan_unmodelable(node.condition)
            self._scan_unmodelable(node.body)
            return
        if isinstance(node, YulFor):
            self._scan_unmodelable(node.init)
            self._scan_unmodelable(node.condition)
            self._scan_unmodelable(node.post)
            self._scan_unmodelable(node.body)
            return
        if isinstance(node, YulSwitch):
            self._scan_unmodelable(node.expression)
            for _val, block in node.cases:
                self._scan_unmodelable(block)
            return
        if isinstance(node, YulExpressionStatement):
            self._scan_unmodelable(node.expression)
            return

    def _generate_block_contents(
        self,
        block: YulBlock,
        slot_vars: Dict[str, str],
        indent: int = 0
    ) -> str:
        """Generate TypeScript code from a YulBlock's statements."""
        lines = []
        for stmt in block.statements:
            line = self._generate_statement(stmt, slot_vars, indent)
            if line:
                lines.append(line)
        return '\n'.join(lines) if lines else '// Assembly: no-op'

    def _generate_statement(
        self,
        stmt: YulNode,
        slot_vars: Dict[str, str],
        indent: int
    ) -> str:
        """Generate TypeScript code from a single Yul statement."""
        prefix = '  ' * indent

        if isinstance(stmt, YulLet):
            return self._generate_let(stmt, slot_vars, prefix)
        elif isinstance(stmt, YulAssignment):
            return self._generate_assignment(stmt, slot_vars, prefix)
        elif isinstance(stmt, YulIf):
            return self._generate_if(stmt, slot_vars, indent, prefix)
        elif isinstance(stmt, YulFor):
            return self._generate_for(stmt, slot_vars, indent, prefix)
        elif isinstance(stmt, YulSwitch):
            return self._generate_switch(stmt, slot_vars, indent, prefix)
        elif isinstance(stmt, YulBreak):
            return f'{prefix}break;'
        elif isinstance(stmt, YulContinue):
            return f'{prefix}continue;'
        elif isinstance(stmt, YulLeave):
            return f'{prefix}return;'
        elif isinstance(stmt, YulExpressionStatement):
            return self._generate_expr_statement(stmt, slot_vars, prefix)
        elif isinstance(stmt, YulBlock):
            # Nested block
            lines = [f'{prefix}{{']
            lines.append(self._generate_block_contents(stmt, slot_vars, indent + 1))
            lines.append(f'{prefix}}}')
            return '\n'.join(lines)

        return ''

    def _generate_let(
        self,
        stmt: YulLet,
        slot_vars: Dict[str, str],
        prefix: str
    ) -> str:
        """Generate: let name = expr;"""
        if stmt.value is None:
            return f'{prefix}let {stmt.name} = 0n;'

        # Check if this is a .slot access
        if isinstance(stmt.value, YulSlotAccess):
            storage_var = stmt.value.variable
            slot_vars[stmt.name] = storage_var
            return f'{prefix}const {stmt.name} = {storage_var} as any;'

        ts_expr = self._generate_expression(stmt.value, slot_vars)
        return f'{prefix}let {stmt.name} = {ts_expr};'

    def _generate_assignment(
        self,
        stmt: YulAssignment,
        slot_vars: Dict[str, str],
        prefix: str
    ) -> str:
        """Generate: name = expr;"""
        if stmt.value is None:
            return f'{prefix}{stmt.name} = 0n;'

        if isinstance(stmt.value, YulSlotAccess):
            storage_var = stmt.value.variable
            slot_vars[stmt.name] = storage_var
            return f'{prefix}{stmt.name} = {storage_var} as any;'

        ts_expr = self._generate_expression(stmt.value, slot_vars)
        return f'{prefix}{stmt.name} = {ts_expr};'

    def _generate_if(
        self,
        stmt: YulIf,
        slot_vars: Dict[str, str],
        indent: int,
        prefix: str
    ) -> str:
        """Generate: if (cond) { body }"""
        cond = self._generate_expression(stmt.condition, slot_vars)
        body = self._generate_block_contents(stmt.body, slot_vars, indent + 1) if stmt.body else ''
        # Yul `if` runs the body when the condition is NONZERO. Make the comparison explicit
        # instead of relying on bigint truthiness — semantically identical, and it avoids
        # tsc's TS2872 (always-truthy) diagnostic on translated boolean-ternary conditions.
        lines = [f'{prefix}if ({self._bi(cond)} !== 0n) {{']
        if body and body != '// Assembly: no-op':
            lines.append(body)
        lines.append(f'{prefix}}}')
        return '\n'.join(lines)

    def _generate_for(
        self,
        stmt: YulFor,
        slot_vars: Dict[str, str],
        indent: int,
        prefix: str
    ) -> str:
        """Generate: for loop from Yul for { init } cond { post } { body }."""
        lines = []

        # Generate init block before loop
        if stmt.init and stmt.init.statements:
            init_code = self._generate_block_contents(stmt.init, slot_vars, indent)
            if init_code and init_code != '// Assembly: no-op':
                lines.append(init_code)

        # Condition
        cond = self._generate_expression(stmt.condition, slot_vars) if stmt.condition else 'true'

        lines.append(f'{prefix}while ({cond}) {{')

        # Body
        if stmt.body and stmt.body.statements:
            body_code = self._generate_block_contents(stmt.body, slot_vars, indent + 1)
            if body_code and body_code != '// Assembly: no-op':
                lines.append(body_code)

        # Post
        if stmt.post and stmt.post.statements:
            post_code = self._generate_block_contents(stmt.post, slot_vars, indent + 1)
            if post_code and post_code != '// Assembly: no-op':
                lines.append(post_code)

        lines.append(f'{prefix}}}')
        return '\n'.join(lines)

    def _generate_switch(
        self,
        stmt: YulSwitch,
        slot_vars: Dict[str, str],
        indent: int,
        prefix: str
    ) -> str:
        """Generate: switch/case as if/else-if chain."""
        expr = self._generate_expression(stmt.expression, slot_vars)
        lines = []
        first = True

        for case_value, case_body in stmt.cases:
            if case_value is None:
                # default case
                if first:
                    lines.append(f'{prefix}{{')
                else:
                    lines.append(f'{prefix}}} else {{')
            else:
                case_val = self._generate_expression(case_value, slot_vars)
                keyword = 'if' if first else '} else if'
                lines.append(f'{prefix}{keyword} ({expr} === {case_val}) {{')
            first = False

            body = self._generate_block_contents(case_body, slot_vars, indent + 1)
            if body and body != '// Assembly: no-op':
                lines.append(body)

        if stmt.cases:
            lines.append(f'{prefix}}}')

        return '\n'.join(lines)

    def _generate_expr_statement(
        self,
        stmt: YulExpressionStatement,
        slot_vars: Dict[str, str],
        prefix: str
    ) -> str:
        """Generate an expression statement (function call)."""
        if stmt.expression is None:
            return ''

        if isinstance(stmt.expression, YulFunctionCall):
            return self._generate_call_statement(stmt.expression, slot_vars, prefix)

        ts_expr = self._generate_expression(stmt.expression, slot_vars)
        return f'{prefix}{ts_expr};'

    def _generate_call_statement(
        self,
        call: YulFunctionCall,
        slot_vars: Dict[str, str],
        prefix: str
    ) -> str:
        """Generate a function call used as a statement."""
        func = call.name

        if func == 'sstore' and len(call.arguments) >= 2:
            slot_expr = call.arguments[0]
            value = self._generate_expression(call.arguments[1], slot_vars)
            target = self._slot_target(slot_expr, slot_vars)
            if target is not None:
                emitted = self._emit_slot_write(target, value, prefix)
                if emitted is not None:
                    return emitted
            if isinstance(slot_expr, YulIdentifier) and slot_expr.name in slot_vars:
                return f'{prefix}this._storageWrite({slot_vars[slot_expr.name]} as any, {value});'
            slot = self._generate_expression(slot_expr, slot_vars)
            return f'{prefix}this._storageWrite({slot}, {value});'
        elif func == 'mstore':
            # mstore(ptr, value) — in Solidity, this is used to resize memory arrays
            # by writing the new length to the array's memory pointer.
            # Detect mstore(arrayVar, countVar) and generate arrayVar.length = Number(countVar)
            if (len(call.arguments) == 2 and
                isinstance(call.arguments[0], YulIdentifier) and
                isinstance(call.arguments[1], YulIdentifier)):
                arr = call.arguments[0].name
                count = call.arguments[1].name
                return f'{prefix}{arr}.length = Number({count});'
            return f'{prefix}// mstore (no-op for simulation)'
        elif func == 'mstore8':
            return f'{prefix}// mstore8 (no-op for simulation)'
        elif func == 'revert':
            return f'{prefix}throw new Error("Revert");'
        elif func == 'pop':
            if call.arguments:
                inner = self._generate_expression(call.arguments[0], slot_vars)
                return f'{prefix}/* pop */ {inner};'
            return f'{prefix}// pop'
        elif func == 'stop':
            return f'{prefix}return;'
        elif func == 'return':
            return f'{prefix}return;'
        elif func == 'invalid':
            return f'{prefix}throw new Error("Invalid");'
        elif func.startswith('log'):
            args_str = ', '.join(self._generate_expression(a, slot_vars) for a in call.arguments)
            return f'{prefix}// {func}({args_str})'
        elif func == 'selfdestruct':
            recipient = (
                self._generate_expression(call.arguments[0], slot_vars)
                if call.arguments else '"0x0000000000000000000000000000000000000000"'
            )
            return f'{prefix}selfdestruct(String({recipient}));'

        # Generic call statement
        args = ', '.join(self._generate_expression(a, slot_vars) for a in call.arguments)
        return f'{prefix}{func}({args});'

    # =========================================================================
    # EXPRESSION GENERATION
    # =========================================================================

    def _generate_expression(
        self,
        expr: YulExpression,
        slot_vars: Dict[str, str]
    ) -> str:
        """Generate TypeScript from a Yul expression."""
        if isinstance(expr, YulLiteral):
            return self._generate_literal(expr)
        elif isinstance(expr, YulIdentifier):
            return self._generate_identifier(expr, slot_vars)
        elif isinstance(expr, YulFunctionCall):
            return self._generate_function_call(expr, slot_vars)
        elif isinstance(expr, YulSlotAccess):
            return f'({expr.variable} as any)'
        elif isinstance(expr, YulOffsetAccess):
            return '0n  // .offset'
        return '0n'

    def _generate_literal(self, lit: YulLiteral) -> str:
        """Generate TypeScript for a Yul literal."""
        if lit.kind == 'hex':
            if re.fullmatch(r'0x[0-9a-fA-F]+', lit.value) is not None:
                return f'{lit.value}n'
            return f'BigInt("{lit.value}")'
        elif lit.kind == 'number':
            return f'{lit.value}n'
        elif lit.kind == 'bool':
            return 'true' if lit.value == 'true' else 'false'
        elif lit.kind == 'string':
            return lit.value
        return lit.value

    def _generate_identifier(self, ident: YulIdentifier, slot_vars: Dict[str, str]) -> str:
        """Generate TypeScript for a Yul identifier."""
        name = ident.name
        if name in slot_vars:
            return name
        if name in self._known_constants:
            return f'Constants.{name}'
        return name

    def _bi(self, expr: str) -> str:
        """Wrap `expr` in BigInt() unless it is statically bigint-typed.

        Provably-bigint shapes from this generator: bigint literals, the parenthesized
        outputs of the yul op emitters, BigInt(...) conversions, and _storageRead loads.
        Bare identifiers and Constants.* stay wrapped — a constant may be a string.
        """
        if _BIGINT_LITERAL_RE.fullmatch(expr) is not None:
            return expr
        if expr.startswith('BigInt'):
            return expr
        if expr.startswith('this._storageRead('):
            return expr
        if expr.startswith('(') and expr.endswith(')') and ' as any' not in expr:
            return expr
        return f'BigInt({expr})'

    def _generate_function_call(
        self,
        call: YulFunctionCall,
        slot_vars: Dict[str, str]
    ) -> str:
        """Generate TypeScript for a Yul function call expression."""
        func = call.name
        args = call.arguments

        # Storage load (special: slot variable resolution)
        if func == 'sload':
            if args:
                slot_expr = args[0]
                target = self._slot_target(slot_expr, slot_vars)
                if target is not None:
                    emitted = self._emit_slot_read(target)
                    if emitted is not None:
                        return emitted
                if isinstance(slot_expr, YulIdentifier) and slot_expr.name in slot_vars:
                    return f'this._storageRead({slot_vars[slot_expr.name]} as any)'
                slot = self._generate_expression(slot_expr, slot_vars)
                return f'this._storageRead({slot})'
            return 'this._storageRead(0n)'

        # Binary: (BigInt(left) op BigInt(right))
        if func in _BINARY_OPS and len(args) == 2:
            left = self._bi(self._generate_expression(args[0], slot_vars))
            right = self._bi(self._generate_expression(args[1], slot_vars))
            return f'({left} {_BINARY_OPS[func]} {right})'

        # Ternary mod: ((BigInt(a) op BigInt(b)) % BigInt(m))
        if func in _TERNARY_MOD_OPS and len(args) == 3:
            a = self._bi(self._generate_expression(args[0], slot_vars))
            b = self._bi(self._generate_expression(args[1], slot_vars))
            m = self._bi(self._generate_expression(args[2], slot_vars))
            return f'(({a} {_TERNARY_MOD_OPS[func]} {b}) % {m})'

        if func in _DIVISION_OPS and len(args) == 2:
            op, signed = _DIVISION_OPS[func]
            left = self._bi(self._generate_expression(args[0], slot_vars))
            right = self._bi(self._generate_expression(args[1], slot_vars))
            if signed:
                left, right = f'BigInt.asIntN(256, {left})', f'BigInt.asIntN(256, {right})'
            nonzero_literal = (isinstance(args[1], YulLiteral) and args[1].kind in ('number', 'hex')
                               and int(args[1].value, 0) != 0)
            if nonzero_literal:
                quotient = f'({left} {op} {right})'
                return f'BigInt.asUintN(256, {quotient})' if signed else quotient
            # Evaluate the divisor once (it may be a call), then guard the zero case.
            quotient = f'{left} {op} __d'
            if signed:
                quotient = f'BigInt.asUintN(256, {quotient})'
            return f'((__d) => __d === 0n ? 0n : {quotient})({right})'

        # Unary not
        if func == 'not' and len(args) >= 1:
            operand = self._bi(self._generate_expression(args[0], slot_vars))
            return f'(~{operand})'

        # Shift: args are (shift_amount, value)
        if func in _SHIFT_OPS and len(args) == 2:
            shift = self._bi(self._generate_expression(args[0], slot_vars))
            val = self._bi(self._generate_expression(args[1], slot_vars))
            return f'({val} {_SHIFT_OPS[func]} {shift})'

        # Arithmetic shift right: the word as int256, shifted, wrapped back to uint256.
        if func == 'sar' and len(args) == 2:
            shift = self._bi(self._generate_expression(args[0], slot_vars))
            val = self._bi(self._generate_expression(args[1], slot_vars))
            return f'BigInt.asUintN(256, BigInt.asIntN(256, {val}) >> {shift})'

        # byte extraction
        if func == 'byte' and len(args) == 2:
            pos = self._bi(self._generate_expression(args[0], slot_vars))
            val = self._bi(self._generate_expression(args[1], slot_vars))
            return f'(({val} >> (248n - {pos} * 8n)) & 0xFFn)'

        # signextend
        if func == 'signextend' and len(args) == 2:
            b = self._bi(self._generate_expression(args[0], slot_vars))
            val = self._bi(self._generate_expression(args[1], slot_vars))
            return f'BigInt.asIntN(Number({b} + 1n) * 8, {val})'

        # Comparison: (BigInt(left) op BigInt(right) ? 1n : 0n)
        if func in _COMPARISON_OPS and len(args) == 2:
            left = self._bi(self._generate_expression(args[0], slot_vars))
            right = self._bi(self._generate_expression(args[1], slot_vars))
            return f'({left} {_COMPARISON_OPS[func]} {right} ? 1n : 0n)'

        if func in _SIGNED_COMPARISON_OPS and len(args) == 2:
            left = self._bi(self._generate_expression(args[0], slot_vars))
            right = self._bi(self._generate_expression(args[1], slot_vars))
            return (f'(BigInt.asIntN(256, {left}) {_SIGNED_COMPARISON_OPS[func]} '
                    f'BigInt.asIntN(256, {right}) ? 1n : 0n)')

        # iszero
        if func == 'iszero' and len(args) >= 1:
            operand = self._bi(self._generate_expression(args[0], slot_vars))
            return f'({operand} === 0n ? 1n : 0n)'

        # Memory/calldata zero placeholders
        if func in _ZERO_OPS:
            return '0n'

        # Hashing
        if func == 'keccak256':
            return '0n  // keccak256 (requires memory model)'

        # Context/environment values (static returns)
        if func in _CONTEXT_VALUES:
            return _CONTEXT_VALUES[func]

        # address (special: 0 or 1 arg)
        if func == 'address':
            if not args:
                return 'this._contractAddress'
            return self._generate_expression(args[0], slot_vars)

        # Create/call placeholders
        if func in ('create', 'create2'):
            return '"0x0000000000000000000000000000000000000000"  // create placeholder'

        if func in ('call', 'staticcall', 'delegatecall'):
            return '1n  // call placeholder (success)'

        # Generic: transpile as function call
        ts_args = ', '.join(self._generate_expression(a, slot_vars) for a in args)
        return f'{func}({ts_args})'
