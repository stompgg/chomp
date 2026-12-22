"""Lower inline assembly (the front end's Yul AST) to Rust.

A small, general emitter over the Yul subset the engine uses. Every value has a static kind:

- ``word``: a 256-bit value, emitted as a `U256` expression. Yul variables holding words become
  `U256` locals; Solidity variables are converted to and from words by their declared type.
- ``bool``: the 0/1 result of a comparison or `iszero`, kept as a Rust `bool` until a word is
  needed (`U256::from(b as u8)`), so conditions read naturally.
- ``mem``: a pointer into a Solidity memory object (`bytes` or a dynamic array): the object
  (a Solidity variable) plus a byte offset from its length word, emitted as a `usize`.
- ``cd``: a pointer into a calldata array (`x.offset` plus a byte offset), emitted as a `usize`.
- ``slot``: a storage slot of a struct-typed Solidity variable (`x.slot`, `add(x.slot, k)`).
  Storage is modelled member by member, so `sload` packs the slot's members into a word and
  `sstore` unpacks one back, using the struct's slot layout.

Supported: `let`, assignment (to Yul or Solidity variables), `if`, `for` (with `break` /
`continue`), nested blocks; `add sub mul div mod and or xor not shl shr eq lt gt iszero`;
`sload`/`sstore` on struct slots; `mstore` of a length word (lowered to `truncate`, as
memory-safe code only shrinks) or of a data word into `bytes`; `mload` of a length word or of
a `bytes` data word; `calldataload` of an aligned word of a `uint256[]` / `bytes32[]` calldata
array. Anything else raises `YulLoweringError` with the source line, which fails the run.
"""

from dataclasses import dataclass
from typing import Dict, List, Optional, Tuple

from ..parser.ast_nodes import AssemblyBlock, Identifier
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
    YulLet,
    YulLiteral,
    YulNode,
    YulOffsetAccess,
    YulSlotAccess,
    walk_yul,
)
from ..type_system.slots import SLOT0_FREE_FIELD
from .rust_types import rust_ident, slot_free_type
from .soltypes import SolType


class YulLoweringError(Exception):
    """An assembly construct the Rust backend cannot lower. `line` is the source line."""

    def __init__(self, message: str, line: int = 0):
        super().__init__(message)
        self.line = line


@dataclass(frozen=True)
class _Val:
    kind: str          # 'word' | 'bool' | 'mem' | 'cd' | 'slot'
    code: str = ''     # word / bool: Rust expression; mem / cd: usize byte offset
    base: str = ''     # mem / cd / slot: the Solidity variable it points into
    index: int = 0     # slot: slot index from the variable's first slot


@dataclass
class _Var:
    kind: str          # 'word' | 'mem' | 'cd' | 'slot'
    rust: str = ''     # the Rust local (word / mem / cd)
    base: str = ''
    index: int = 0


_WRAPPING = {'add': 'wrapping_add', 'sub': 'wrapping_sub', 'mul': 'wrapping_mul'}
_CHECKED_DIV = {'div': 'checked_div', 'mod': 'checked_rem'}
_BITWISE = {'and': '&', 'or': '|', 'xor': '^'}
_SHIFTS = {'shl': '<<', 'shr': '>>'}
_COMPARE = {'eq': '==', 'lt': '<', 'gt': '>'}
_ARITY = {
    **{op: 2 for op in (*_WRAPPING, *_CHECKED_DIV, *_BITWISE, *_SHIFTS, *_COMPARE)},
    'not': 1, 'iszero': 1, 'sload': 1, 'mload': 1, 'calldataload': 1,
}


def u256_literal(value: int) -> str:
    limbs = [(value >> (64 * i)) & 0xFFFFFFFFFFFFFFFF for i in range(4)]
    return f'U256::from_limbs([{", ".join(f"{l}u64" for l in limbs)}])'


def _int_literal(code: str) -> Optional[int]:
    return int(code) if code.isdigit() else None


class RustYulLowering:
    """Lowers one assembly block. Built per block by the statement generator."""

    def __init__(self, ctx, expr, types, symbols):
        self._ctx = ctx
        self._expr = expr
        self._types = types
        self._symbols = symbols
        self._scopes: List[Dict[str, _Var]] = []
        self._loops: List[dict] = []
        self._assigned: set = set()

    # ------------------------------------------------------------------
    # Entry point and statements
    # ------------------------------------------------------------------

    def lower(self, block: AssemblyBlock) -> str:
        if block.yul is None:
            raise YulLoweringError(f'Yul parse error: {block.yul_error}', block.line)
        self._assigned = {n.name for n in walk_yul(block.yul) if isinstance(n, YulAssignment)}
        stmts = block.yul.statements
        # Yul locals are scoped to the assembly block; keep them out of the function scope.
        if any(isinstance(s, YulLet) for s in stmts):
            return self._braced(lambda: self._statements(stmts))
        self._scopes.append({})
        try:
            return '\n'.join(self._statements(stmts))
        finally:
            self._scopes.pop()

    def _ind(self) -> str:
        return self._ctx.indent()

    def _braced(self, body, head: str = '') -> str:
        """`{head}{` + body lines one level deeper, in a fresh Yul scope + `}`."""
        outer = self._ind()
        self._ctx.indent_level += 1
        self._scopes.append({})
        try:
            lines = body()
        finally:
            self._scopes.pop()
            self._ctx.indent_level -= 1
        return '\n'.join([f'{outer}{head}{{'] + lines + [f'{outer}}}'])

    def _statements(self, stmts: List[YulNode]) -> List[str]:
        out = []
        for s in stmts:
            code = self._statement(s)
            if code:
                out.append(code)
        return out

    def _statement(self, s: YulNode) -> str:
        if isinstance(s, YulLet):
            return self._let(s)
        if isinstance(s, YulAssignment):
            return self._assign(s)
        if isinstance(s, YulIf):
            cond = self._as_bool(self._value(s.condition), s.line)
            return self._braced(lambda: self._statements(s.body.statements), f'if {cond} ')
        if isinstance(s, YulFor):
            return self._for(s)
        if isinstance(s, YulBreak):
            return self._jump(s, continue_=False)
        if isinstance(s, YulContinue):
            return self._jump(s, continue_=True)
        if isinstance(s, YulBlock):
            return self._braced(lambda: self._statements(s.statements))
        if isinstance(s, YulExpressionStatement) and isinstance(s.expression, YulFunctionCall):
            return self._call_statement(s.expression)
        raise YulLoweringError(f'unsupported Yul statement {_describe(s)}', s.line)

    def _lookup(self, name: str) -> Optional[_Var]:
        for scope in reversed(self._scopes):
            if name in scope:
                return scope[name]
        return None

    def _let(self, s: YulLet) -> str:
        if self._lookup(s.name) is not None:
            raise YulLoweringError(f'Yul variable {s.name} redeclared', s.line)
        if s.value is None:
            v = _Val('word', 'U256::ZERO')
        else:
            v = self._value(s.value)
        if v.kind == 'slot':
            self._scopes[-1][s.name] = _Var('slot', base=v.base, index=v.index)
            return ''
        rust = rust_ident(s.name)
        mut = 'mut ' if s.name in self._assigned else ''
        if v.kind in ('mem', 'cd'):
            self._scopes[-1][s.name] = _Var(v.kind, rust, v.base)
            return f'{self._ind()}let {mut}{rust}: usize = {v.code};'
        self._scopes[-1][s.name] = _Var('word', rust)
        return f'{self._ind()}let {mut}{rust}: U256 = {self._as_word(v, s.line)};'

    def _assign(self, s: YulAssignment) -> str:
        v = self._value(s.value)
        var = self._lookup(s.name)
        if var is not None:
            if var.kind == 'word' and v.kind in ('word', 'bool'):
                return f'{self._ind()}{var.rust} = {self._as_word(v, s.line)};'
            if var.kind == v.kind and var.kind in ('mem', 'cd') and var.base == v.base:
                return f'{self._ind()}{var.rust} = {v.code};'
            raise YulLoweringError(
                f'assignment of a {v.kind} value to Yul variable {s.name} ({var.kind})', s.line)
        # A Solidity variable: narrow the word to its declared type.
        if v.kind == 'bool':
            lhs, t = self._expr.emit_typed(Identifier(name=s.name))
            if t is not None and t.kind == 'bool':
                return f'{self._ind()}{lhs} = {v.code};'
        word = self._as_word(v, s.line)
        lhs, t = self._expr.emit_typed(Identifier(name=s.name))
        conv = self._from_word(word, t, s.line, f'Solidity variable {s.name}')
        return f'{self._ind()}{lhs} = {conv};'

    def _for(self, s: YulFor) -> str:
        has_continue = _binds_continue(s.body)
        label = self._ctx.fresh_temp('yul')[2:] if has_continue else ''
        frame = {'body': f"'{label}b" if label else None, 'loop': f"'{label}l" if label else None}

        def emit():
            lines = self._statements(s.init.statements) if s.init else []
            cond = self._as_bool(self._value(s.condition), s.line)
            head = f"{frame['loop']}: while {cond} " if label else f'while {cond} '

            def loop_body():
                self._loops.append(frame)
                try:
                    body = (self._braced(lambda: self._statements(s.body.statements),
                                         f"{frame['body']}: ")
                            if label else None)
                    inner = [body] if label else self._statements(s.body.statements)
                finally:
                    self._loops.pop()
                return inner + self._statements(s.post.statements if s.post else [])

            return lines + [self._braced(loop_body, head)]

        # The init block's variables are scoped to the loop.
        return self._braced(emit)

    def _jump(self, s: YulNode, continue_: bool) -> str:
        if not self._loops:
            raise YulLoweringError(f'{_describe(s)} outside a for loop', s.line)
        frame = self._loops[-1]
        if continue_:
            # `continue` must still run the post block, which follows the labeled body.
            return f"{self._ind()}break {frame['body']};" if frame['body'] else \
                f'{self._ind()}continue;'
        # An unlabeled `break` inside a labeled block is rejected by Rust (E0695).
        return f"{self._ind()}break {frame['loop']};" if frame['loop'] else f'{self._ind()}break;'

    def _call_statement(self, call: YulFunctionCall) -> str:
        if call.name == 'sstore' and len(call.arguments) == 2:
            return self._sstore(call)
        if call.name == 'mstore' and len(call.arguments) == 2:
            return self._mstore(call)
        raise YulLoweringError(f'unsupported Yul statement {call.name}(...)', call.line)

    # ------------------------------------------------------------------
    # Expressions
    # ------------------------------------------------------------------

    def _value(self, e: YulExpression) -> _Val:
        if isinstance(e, YulLiteral):
            if e.kind in ('number', 'hex'):
                return _Val('word', u256_literal(_literal_int(e)))
            if e.kind == 'bool':
                return _Val('bool', 'true' if e.value == 'true' else 'false')
            raise YulLoweringError(f'unsupported Yul literal {e.value}', e.line)
        if isinstance(e, YulIdentifier):
            return self._identifier(e)
        if isinstance(e, YulSlotAccess):
            return _Val('slot', base=e.variable)
        if isinstance(e, YulOffsetAccess):
            t = self._sol_type(e.variable, e.line)
            if t.kind != 'array' or t.size is not None:
                raise YulLoweringError(f'{e.variable}.offset on a non-array', e.line)
            return _Val('cd', '0', e.variable)
        if isinstance(e, YulFunctionCall):
            return self._call(e)
        raise YulLoweringError(f'unsupported Yul expression {_describe(e)}', e.line)

    def _identifier(self, e: YulIdentifier) -> _Val:
        var = self._lookup(e.name)
        if var is not None:
            if var.kind == 'slot':
                return _Val('slot', base=var.base, index=var.index)
            if var.kind in ('mem', 'cd'):
                return _Val(var.kind, var.rust, var.base)
            return _Val('word', var.rust)
        if '.' in e.name:
            raise YulLoweringError(f'unsupported Yul member access {e.name}', e.line)
        code, t = self._sol_typed(e.name, e.line)
        if _is_memory_object(t):
            return _Val('mem', '0', e.name)  # a memory object: points at its length word
        if t.kind == 'bool':
            return _Val('bool', code)  # Yul sees a Solidity bool as the word 0 or 1
        return _Val('word', self._to_word(code, t, e.line, f'Solidity variable {e.name}'))

    def _call(self, c: YulFunctionCall) -> _Val:
        name, args = c.name, c.arguments
        if name not in _ARITY:
            raise YulLoweringError(f'unsupported Yul builtin {name}()', c.line)
        if len(args) != _ARITY[name]:
            raise YulLoweringError(f'Yul {name}() with {len(args)} arguments', c.line)
        if name == 'sload':
            return _Val('word', self._sload(self._value(args[0]), c.line))
        if name == 'mload':
            return _Val('word', self._mload(self._value(args[0]), c.line))
        if name == 'calldataload':
            return _Val('word', self._calldataload(self._value(args[0]), c.line))
        if name == 'iszero':
            v = self._value(args[0])
            if v.kind == 'bool':
                return _Val('bool', f'(!{v.code})')
            return _Val('bool', f'{_atom(self._as_word(v, c.line))}.is_zero()')
        if name == 'not':
            return _Val('word', f'(!{self._as_word(self._value(args[0]), c.line)})')
        if name == 'add':
            kinds = [self._kind_of(a) for a in args]
            ptr_at = next((i for i, k in enumerate(kinds) if k != 'word'), None)
            if ptr_at is not None:
                ptr, off = self._value(args[ptr_at]), args[1 - ptr_at]
                if ptr.kind == 'slot':
                    k = _literal_int(off)
                    if k is None:
                        raise YulLoweringError('a storage slot offset must be a literal', c.line)
                    return _Val('slot', base=ptr.base, index=ptr.index + k)
                return _Val(ptr.kind, self._offset_add(ptr.code, off), ptr.base)
        a, b = self._value(args[0]), self._value(args[1])
        if name in _BITWISE and a.kind == 'bool' and b.kind == 'bool':
            return _Val('bool', f'({a.code} {_BITWISE[name]} {b.code})')
        if name == 'eq' and a.kind == 'bool' and b.kind == 'bool':
            return _Val('bool', f'({a.code} == {b.code})')
        if name in _SHIFTS:
            shift = _literal_int(args[0])
            value = self._as_word(b, c.line)
            if shift is None:
                return _Val('word', f'({value} {_SHIFTS[name]} {self._as_word(a, c.line)})')
            if shift >= 256:
                return _Val('word', 'U256::ZERO')
            return _Val('word', f'({value} {_SHIFTS[name]} {shift}usize)')
        wa, wb = self._as_word(a, c.line), self._as_word(b, c.line)
        if name in _WRAPPING:
            return _Val('word', f'{_atom(wa)}.{_WRAPPING[name]}({wb})')
        if name in _CHECKED_DIV:
            # Yul division by zero yields zero.
            return _Val('word', f'{_atom(wa)}.{_CHECKED_DIV[name]}({wb}).unwrap_or_default()')
        if name in _BITWISE:
            return _Val('word', f'({wa} {_BITWISE[name]} {wb})')
        if name in _COMPARE:
            return _Val('bool', f'({wa} {_COMPARE[name]} {wb})')
        raise YulLoweringError(f'unsupported Yul builtin {name}()', c.line)

    def _as_word(self, v: _Val, line: int = 0) -> str:
        if v.kind == 'word':
            return v.code
        if v.kind == 'bool':
            return f'U256::from({v.code} as u8)'
        raise YulLoweringError(f'a {v.kind} pointer used as a plain value', line)

    def _as_bool(self, v: _Val, line: int = 0) -> str:
        return v.code if v.kind == 'bool' else f'!{_atom(self._as_word(v, line))}.is_zero()'

    def _kind_of(self, e: YulExpression) -> str:
        """The kind `_value(e)` will have, without emitting anything for it."""
        if isinstance(e, YulSlotAccess):
            return 'slot'
        if isinstance(e, YulOffsetAccess):
            return 'cd'
        if isinstance(e, YulIdentifier):
            var = self._lookup(e.name)
            if var is not None:
                return var.kind
            if '.' not in e.name and _is_memory_object(self._sol_type(e.name, e.line)):
                return 'mem'
            return 'word'
        if isinstance(e, YulFunctionCall) and e.name == 'add' and len(e.arguments) == 2:
            return next((k for k in map(self._kind_of, e.arguments) if k != 'word'), 'word')
        return 'word'

    def _offset(self, e: YulExpression) -> str:
        """A word expression used as a byte offset, as `usize` (overflow panics)."""
        k = _literal_int(e)
        if k is not None:
            return str(k)
        if isinstance(e, YulFunctionCall) and len(e.arguments) == 2:
            if e.name in ('add', 'mul'):
                op = '+' if e.name == 'add' else '*'
                return f'({self._offset(e.arguments[0])} {op} {self._offset(e.arguments[1])})'
            shift = _literal_int(e.arguments[0])
            if e.name == 'shl' and shift is not None:
                return f'({self._offset(e.arguments[1])} << {shift})'
        if isinstance(e, YulIdentifier) and self._lookup(e.name) is None and '.' not in e.name:
            code, t = self._sol_typed(e.name, e.line)
            if t.is_native:
                return f'({code} as usize)'
            return f'rt::usize({self._to_word(code, t, e.line, f"Solidity variable {e.name}")})'
        v = self._value(e)
        return f'rt::usize({self._as_word(v, e.line)})'

    def _offset_add(self, base: str, e: YulExpression) -> str:
        off = self._offset(e)
        a, b = _int_literal(base), _int_literal(off)
        if a is not None and b is not None:
            return str(a + b)
        if a == 0:
            return off
        return f'{base} + {off}'

    # ------------------------------------------------------------------
    # Solidity values <-> words
    # ------------------------------------------------------------------

    def _sol_typed(self, name: str, line: int) -> Tuple[str, SolType]:
        """(Rust code, SolType) of a Solidity identifier referenced from assembly."""
        code, t = self._expr.emit_typed(Identifier(name=name))
        if t is None or t.kind == 'unknown':
            raise YulLoweringError(f'unknown identifier {name} in assembly', line)
        return code, t

    def _sol_type(self, name: str, line: int) -> SolType:
        return self._sol_typed(name, line)[1]

    def _to_word(self, code: str, t: SolType, line: int, what: str) -> str:
        if t.kind == 'uint' and t.is_wide:
            return code
        conv = self.member_to_word(code, t)
        if conv is None or t.kind == 'int':
            # Yul sees signed values sign-extended; members are packed zero-extended.
            raise YulLoweringError(f'{what} of type {_type_name(t)} used in assembly', line)
        return conv

    def _from_word(self, word: str, t: SolType, line: int, what: str) -> str:
        if t is not None and t.kind == 'uint' and t.is_wide:
            return word
        if t is not None and t.kind == 'bool':
            return f'{_atom(word)} != U256::ZERO'  # Solidity reads any nonzero word as true
        bits = t.bits if t is not None and t.kind in ('uint', 'int') else 8
        conv = self.member_from_word(word, t, bits) if t is not None and t.kind != 'int' else None
        if conv is None:
            raise YulLoweringError(f'assignment to {what} of type {_type_name(t)}', line)
        return conv

    def member_to_word(self, code: str, t: SolType) -> Optional[str]:
        """Widen a member to its slot bits. None when the type isn't modeled."""
        if t is None:
            return None
        if t.kind in ('address', 'interface', 'contract'):
            return f'rt::address_to_u256({code})'
        if t.kind == 'bool':
            return f'U256::from({code} as u8)'
        if t.kind == 'enum':
            return f'U256::from({code} as u8)'
        if t.kind == 'uint':
            return f'U256::from({code})'
        if t.kind == 'int' and t.is_native and not t.is_odd_width:
            return f'U256::from({code} as u{t.mapped_bits})'
        if t.kind == 'bytes_fixed' and t.bytes_n == 32:
            return f'rt::b256_to_u256({code})'
        return None

    def member_from_word(self, src: str, t: SolType, bits: int) -> Optional[str]:
        """Narrow a slot-bit slice back to a member. None when unmodeled."""
        if t is None:
            return None
        if t.kind in ('address', 'interface', 'contract'):
            return f'rt::address_from_u256({src})'
        if t.kind == 'bool':
            return f'rt::mask_bits({src}, {bits}) != U256::ZERO'
        if t.kind == 'enum':
            from .definition import enum_from_u8_fn
            return (
                f'{rust_ident(t.name)}::{enum_from_u8_fn()}'
                f'(rt::mask_bits({src}, {bits}).wrapping_to::<u8>())'
            )
        if t.kind == 'uint':
            return f'rt::mask_bits({src}, {bits}).wrapping_to::<{self._types.rust_type(t)}>()'
        if t.kind == 'int' and t.is_native and not t.is_odd_width:
            return f'(rt::mask_bits({src}, {bits}).wrapping_to::<u{t.mapped_bits}>() as i{t.mapped_bits})'
        if t.kind == 'bytes_fixed' and t.bytes_n == 32:
            return f'rt::u256_to_b256({src})'
        return None

    # ------------------------------------------------------------------
    # Storage slots
    # ------------------------------------------------------------------

    def _slot_place(self, v: _Val, line: int):
        """(place code, slot layout, member SolTypes) for a slot value."""
        if v.kind != 'slot':
            raise YulLoweringError(f'storage access through a {v.kind} value', line)
        place, t = self._expr.emit_typed(Identifier(name=v.base))
        layout = None
        if t is not None and t.kind == 'struct' and t.name:
            if v.index == 0:
                layout = self._symbols.slot_layouts.get(t.name)
            else:
                layout = self._symbols.slot_layout_at(t.name, v.index)
                # Only slot 0 has a generated member for undeclared bits.
                if layout is not None and layout.has_free_bits:
                    layout = None
        if layout is None:
            raise YulLoweringError(
                f'slot {v.index} of {v.base} has no modelled layout (only struct slots are)', line)
        return place, layout, dict(self._symbols.structs.get(t.name, []))

    def _sload(self, slot: _Val, line: int) -> str:
        place, layout, ftypes = self._slot_place(slot, line)
        p = self._ctx.fresh_temp('sl')
        terms = []
        for f in layout.fields:
            conv = self.member_to_word(f'{p}.{rust_ident(f.name)}', ftypes.get(f.name))
            if conv is None:
                raise YulLoweringError(f'sload of {slot.base}: member {f.name} is not modelled', line)
            terms.append(conv if f.bit_offset == 0 else f'({conv} << {f.bit_offset}usize)')
        if slot.index == 0 and layout.has_free_bits:
            free = f'{p}.{SLOT0_FREE_FIELD}'
            if slot_free_type(layout) != 'U256':
                free = f'U256::from({free})'
            terms.append(f'({free} << {layout.free_offset}usize)')
        packed = ' | '.join(terms) if terms else 'U256::ZERO'
        return f'{{ let {p} = &{place}; {packed} }}'

    def _sstore(self, call: YulFunctionCall) -> str:
        slot = self._value(call.arguments[0])
        place, layout, ftypes = self._slot_place(slot, call.line)
        value = self._as_word(self._value(call.arguments[1]), call.line)
        v = self._ctx.fresh_temp('sv')
        p = self._ctx.fresh_temp('sp')
        assigns = []
        for f in layout.fields:
            src = v if f.bit_offset == 0 else f'({v} >> {f.bit_offset}usize)'
            conv = self.member_from_word(src, ftypes.get(f.name), f.bit_width)
            if conv is None:
                raise YulLoweringError(
                    f'sstore to {slot.base}: member {f.name} is not modelled', call.line)
            assigns.append(f'{p}.{rust_ident(f.name)} = {conv};')
        if slot.index == 0 and layout.has_free_bits:
            free = f'({v} >> {layout.free_offset}usize)'
            if slot_free_type(layout) != 'U256':
                free = f'{free}.wrapping_to::<{slot_free_type(layout)}>()'
            assigns.append(f'{p}.{SLOT0_FREE_FIELD} = {free};')
        return f'{self._ind()}{{ let {v} = {value}; let {p} = &mut {place}; {" ".join(assigns)} }}'

    # ------------------------------------------------------------------
    # Memory and calldata
    # ------------------------------------------------------------------

    def _mem_object(self, ptr: _Val, line: int, op: str) -> Tuple[str, SolType]:
        if ptr.kind != 'mem':
            raise YulLoweringError(f'{op} through a {ptr.kind} value (only memory objects)', line)
        code, t = self._expr.emit_typed(Identifier(name=ptr.base))
        return code, t

    def _mstore(self, call: YulFunctionCall) -> str:
        ptr = self._value(call.arguments[0])
        obj, t = self._mem_object(ptr, call.line, 'mstore')
        if ptr.code == '0':
            # Writing the length word: memory-safe code only shrinks an object.
            return f'{self._ind()}{obj}.truncate({self._offset(call.arguments[1])});'
        if t.kind != 'bytes':
            raise YulLoweringError(f'mstore into the elements of array {ptr.base}', call.line)
        value = self._as_word(self._value(call.arguments[1]), call.line)
        o = self._ctx.fresh_temp('mo')
        return (f'{self._ind()}{{ let {o} = {_data_offset(ptr.code)}; '
                f'{obj}[{o}..{o} + 32].copy_from_slice(&{_atom(value)}.to_be_bytes::<32>()); }}')

    def _mload(self, ptr: _Val, line: int) -> str:
        obj, t = self._mem_object(ptr, line, 'mload')
        if ptr.code == '0':
            return f'U256::from({obj}.len())'
        if t.kind != 'bytes':
            raise YulLoweringError(f'mload of the elements of array {ptr.base}', line)
        o = self._ctx.fresh_temp('mo')
        return f'{{ let {o} = {_data_offset(ptr.code)}; U256::from_be_slice(&{obj}[{o}..{o} + 32]) }}'

    def _calldataload(self, ptr: _Val, line: int) -> str:
        if ptr.kind != 'cd':
            raise YulLoweringError(f'calldataload through a {ptr.kind} value', line)
        code, t = self._expr.emit_typed(Identifier(name=ptr.base))
        elem = t.elem
        o = self._ctx.fresh_temp('co')
        index = f'{code}[{o} / 32]'
        if elem is not None and elem.kind == 'uint' and elem.is_wide:
            word = index
        elif elem is not None and elem.kind == 'bytes_fixed' and elem.bytes_n == 32:
            word = f'rt::b256_to_u256({index})'
        else:
            raise YulLoweringError(
                f'calldataload from {ptr.base}: only uint256[] / bytes32[] are modelled', line)
        return (f'{{ let {o} = {ptr.code}; '
                f'assert!({o} % 32 == 0, "unaligned calldataload"); {word} }}')


def _literal_int(e: YulExpression) -> Optional[int]:
    if isinstance(e, YulLiteral) and e.kind == 'hex':
        return int(e.value, 16)
    if isinstance(e, YulLiteral) and e.kind == 'number':
        return int(e.value, 10)
    return None


def _data_offset(ptr: str) -> str:
    """Index into a `bytes` object's data for a pointer `ptr` bytes past its length word."""
    k = _int_literal(ptr)
    return str(k - 32) if k is not None else f'{ptr} - 32'


def _atom(code: str) -> str:
    """`code` safe as the receiver of a method call."""
    return f'({code})' if code.startswith('{') else code


def _is_memory_object(t: SolType) -> bool:
    return t.kind == 'bytes' or (t.kind == 'array' and t.size is None)


def _binds_continue(block: Optional[YulBlock]) -> bool:
    """Whether a `continue` in `block` binds to the loop owning it (not to a nested loop)."""
    if block is None:
        return False
    for s in block.statements:
        if isinstance(s, YulContinue):
            return True
        if isinstance(s, YulBlock) and _binds_continue(s):
            return True
        if isinstance(s, YulIf) and _binds_continue(s.body):
            return True
    return False


def _describe(node) -> str:
    if isinstance(node, YulFunctionCall):
        return f'{node.name}(...)'
    names = {'YulFunctionDefinition': 'function definition', 'YulSwitch': 'switch',
             'YulLeave': 'leave', 'YulBreak': 'break', 'YulContinue': 'continue'}
    return names.get(type(node).__name__, type(node).__name__)


def _type_name(t: Optional[SolType]) -> str:
    if t is None:
        return 'unknown'
    if t.kind in ('uint', 'int'):
        return f'{t.kind}{t.bits}'
    return t.name or t.kind
