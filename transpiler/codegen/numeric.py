"""
Range analysis that types provably small integers as JS numbers.

Every Solidity integer transpiles to ``bigint``; bigint arithmetic costs 10-30 ns an op where a
number op costs under one. This pass proves value ranges per contract (locals, loop counters,
and the parameters/returns of in-contract private/internal functions, from their call sites) and
marks the expressions that can run on numbers without changing a single result:

* A value is number-typed only when its range lies inside both its Solidity type's range and
  ``±(2^53 - 1)``. An operation runs on numbers only when its result range also lies inside the
  result type, so checked arithmetic can never revert there and ``unchecked`` arithmetic can never
  wrap: the integer result is the same under bigint, number and EVM semantics. Anything not proven
  stays bigint, and wraps explicitly inside ``unchecked``.
* Bitwise operators and shifts additionally need operands inside the int32 range the JS operators
  work on (shift counts inside ``[0, 31]``); division and modulo need a divisor range excluding 0.
* A range taken from a declared type rather than proven from the code (storage, struct fields,
  external returns, parameters of entry points) is *trusted*: converting such a bigint to a number
  emits ``__nchk``, which throws if the value is outside the type, i.e. where the EVM would already
  have reverted.

The pass only annotates AST nodes; codegen reads the annotations:

* ``node._nk``: ``'num'`` (emits a number), ``'lit'`` (an exact constant, emitted in whichever
  representation the consumer wants) or absent (emits bigint/other, as before).
* ``node._nr``: the node's :class:`Rng` (``None`` when unbounded).
* ``node._nv``: the constant value of a ``'lit'`` node.
* ``Identifier._nvar`` / ``VariableDeclaration._nvar``: the resolved :class:`NVar`.
* ``node._nwrap``: the (signed, bits) an operation inside ``unchecked`` wraps to, when its exact
  result may not fit.
* ``FunctionDefinition._nfunc`` / ``FunctionCall._nfunc``: the callee's :class:`NFunc`.
* ``FunctionDefinition._ncopy``: the number-typed copy (``<name>__n``) emitted after it, for a
  ``copy_methods`` function; ``FunctionCall._ncopy``: True when the call targets that copy (see
  ``_settle_copy_sites``). Other call sites keep the bigint original.
"""

import copy
import re
from typing import Dict, List, Optional, Set, Tuple

from ..parser.ast_nodes import (
    AssemblyStatement,
    BinaryOperation,
    Block,
    BreakStatement,
    ContinueStatement,
    ContractDefinition,
    DeleteStatement,
    DoWhileStatement,
    EmitStatement,
    Expression,
    ExpressionStatement,
    ForStatement,
    FunctionCall,
    FunctionDefinition,
    Identifier,
    IfStatement,
    IndexAccess,
    IndexRangeAccess,
    Literal,
    MemberAccess,
    NewExpression,
    ReturnStatement,
    RevertStatement,
    Statement,
    TernaryOperation,
    TupleExpression,
    TypeCast,
    TypeName,
    UnaryOperation,
    VariableDeclaration,
    VariableDeclarationStatement,
    WhileStatement,
    ArrayLiteral,
)

SAFE = 2 ** 53 - 1
I32_MIN, I32_MAX = -(2 ** 31), 2 ** 31 - 1
# `__BI[i]` (runtime/base.ts) holds BigInt(i) for 0 <= i < BI_TABLE.
BI_TABLE = 1024
_WIDEN_AFTER = 8
_WRAPPING_OPS = ('+', '-', '*', '**', '++', '--')
_ASSIGN_OPS = ('=', '+=', '-=', '*=', '/=', '%=', '|=', '&=', '^=', '<<=', '>>=')
_CMP_OPS = ('<', '>', '<=', '>=', '==', '!=')
_IDENT_RE = re.compile(r'[A-Za-z_$][A-Za-z0-9_$]*')
COPY_SUFFIX = '__n'


class Rng:
    """Closed integer interval; ``trusted`` marks bounds assumed from a declared type."""

    __slots__ = ('lo', 'hi', 'trusted')

    def __init__(self, lo: int, hi: int, trusted: bool = False):
        self.lo = lo
        self.hi = hi
        self.trusted = trusted

    def __eq__(self, other):
        return (isinstance(other, Rng) and self.lo == other.lo and self.hi == other.hi
                and self.trusted == other.trusted)

    def __repr__(self):
        return f'Rng({self.lo}, {self.hi}{", trusted" if self.trusted else ""})'

    def within(self, lo: int, hi: int) -> bool:
        return lo <= self.lo and self.hi <= hi

    @property
    def safe(self) -> bool:
        return self.within(-SAFE, SAFE)

    @property
    def i32(self) -> bool:
        return self.within(I32_MIN, I32_MAX)


EMPTY = object()  # bottom: no value flows here (yet)


def rjoin(a, b):
    if a is EMPTY:
        return b
    if b is EMPTY:
        return a
    if a is None or b is None:
        return None
    return Rng(min(a.lo, b.lo), max(a.hi, b.hi), a.trusted or b.trusted)


def _t(*rs) -> bool:
    return any(r.trusted for r in rs)


# -- integer types --------------------------------------------------------------------------
# An int type is (signed, bits); 'lit' is an untyped literal; None is not an integer.

def parse_int_type(name: str):
    if not name:
        return None
    if name.startswith('uint'):
        w = name[4:]
        return (False, int(w)) if w.isdigit() else ((False, 256) if w == '' else None)
    if name.startswith('int'):
        w = name[3:]
        return (True, int(w)) if w.isdigit() else ((True, 256) if w == '' else None)
    return None


def type_range(t) -> Optional[Rng]:
    if not isinstance(t, tuple):
        return None
    signed, bits = t
    if signed:
        return Rng(-(2 ** (bits - 1)), 2 ** (bits - 1) - 1, True)
    return Rng(0, 2 ** bits - 1, True)


def _fits_type(r: Rng, t) -> bool:
    if t == 'lit' or t == 'enum':
        return True
    tr = type_range(t)
    return tr is not None and r.within(tr.lo, tr.hi)


def common_type(a, b):
    if a == 'lit':
        return b
    if b == 'lit':
        return a
    if isinstance(a, tuple) and isinstance(b, tuple):
        if a[0] != b[0]:
            return None
        return (a[0], max(a[1], b[1]))
    return None


# -- interval arithmetic (mirror semantics: exact integers) --------------------------------

def _trunc_div(a: int, b: int) -> int:
    q = abs(a) // abs(b)
    return q if (a >= 0) == (b > 0) else -q


def r_binop(op: str, a, b):
    """Range of ``a op b`` over exact integers; None when unbounded."""
    if op == '&':
        bounds = [r for r in (a, b) if r is not None and r.lo >= 0]
        if bounds:
            m = min(bounds, key=lambda r: r.hi)
            trusted = all(r.trusted for r in bounds)
            if a is not None and b is not None and a.lo >= 0 and b.lo >= 0:
                return Rng(0, min(a.hi, b.hi), trusted)
            return Rng(0, m.hi, m.trusted)
        return None
    if a is None or b is None:
        if op == '%' and b is not None and (b.lo > 0 or b.hi < 0):
            m = max(abs(b.lo), abs(b.hi)) - 1
            return Rng(-m, m, b.trusted)
        if op == '>>' and a is not None and b is None and a.lo >= 0:
            return Rng(0, a.hi, a.trusted)
        return None
    t = _t(a, b)
    if op == '+':
        return Rng(a.lo + b.lo, a.hi + b.hi, t)
    if op == '-':
        return Rng(a.lo - b.hi, a.hi - b.lo, t)
    if op == '*':
        c = [a.lo * b.lo, a.lo * b.hi, a.hi * b.lo, a.hi * b.hi]
        return Rng(min(c), max(c), t)
    if op == '/':
        if b.lo <= 0 <= b.hi:
            return None
        c = [_trunc_div(x, y) for x in (a.lo, a.hi) for y in (b.lo, b.hi)]
        return Rng(min(c), max(c), t)
    if op == '%':
        if b.lo <= 0 <= b.hi:
            return None
        m = max(abs(b.lo), abs(b.hi)) - 1
        if a.lo >= 0:
            return Rng(0, min(a.hi, m), t)
        return Rng(-min(m, max(abs(a.lo), abs(a.hi))), min(m, max(abs(a.lo), abs(a.hi))), t)
    if op in ('|', '^'):
        if a.lo >= 0 and b.lo >= 0:
            return Rng(0, (1 << max(a.hi.bit_length(), b.hi.bit_length())) - 1, t)
        return None
    if op == '<<':
        if a.lo >= 0 and b.lo >= 0 and b.hi <= 512:
            return Rng(a.lo << b.lo, a.hi << b.hi, t)
        return None
    if op == '>>':
        if b.lo >= 0:
            hi_shift = min(b.hi, 4096)
            if a.lo >= 0:
                return Rng(a.lo >> hi_shift, a.hi >> b.lo, t)
            c = [a.lo >> b.lo, a.lo >> hi_shift, a.hi >> b.lo, a.hi >> hi_shift]
            return Rng(min(c), max(c), t)
        return None
    if op == '**':
        if 0 <= a.lo and a.hi <= 2 ** 64 and 0 <= b.lo and b.hi <= 256:
            return Rng(a.lo ** b.lo, a.hi ** b.hi, t)
        return None
    return None


def binop_num_ok(op: str, a: Optional[Rng], b: Optional[Rng], res: Optional[Rng], res_type) -> Optional[str]:
    """How ``a op b`` runs on numbers exactly ('plain', 'shlmul', 'shrdiv', 'ushr'), or None."""
    if a is None or b is None or res is None:
        return None
    if not (a.safe and b.safe and res.safe):
        return None
    if res_type is None or not _fits_type(res, res_type):
        return None
    if op in ('+', '-', '*'):
        return 'plain'
    if op in ('/', '%'):
        return 'plain' if (b.lo > 0 or b.hi < 0) else None
    if op in ('&', '|', '^'):
        return 'plain' if (a.i32 and b.i32) else None
    if op == '<<':
        if a.i32 and res.i32 and 0 <= b.lo and b.hi <= 31:
            return 'plain'
        if b.lo == b.hi and b.lo >= 0:
            return 'shlmul'
        return None
    if op == '>>':
        if a.i32 and 0 <= b.lo and b.hi <= 31:
            return 'plain'
        if a.within(0, 2 ** 32 - 1) and 0 <= b.lo and b.hi <= 31:
            return 'ushr'
        if a.lo >= 0 and b.lo == b.hi and b.lo >= 0:
            return 'shrdiv'
        return None
    return None


# -- analysis entities ----------------------------------------------------------------------

class NVar:
    """A local, parameter or named return of one function."""

    def __init__(self, name: str, type_name: Optional[TypeName], kind: str):
        self.name = name
        self.type_name = type_name
        self.itype = parse_int_type(type_name.name) if (type_name and not type_name.is_array
                                                         and not type_name.is_mapping) else None
        self.kind = kind  # 'local' | 'param' | 'ret'
        self.loop_counter = False
        self.fixed_big = False
        self.rng = EMPTY
        self.num = False

    def __repr__(self):
        return f'NVar({self.name}, {self.rng}, num={self.num})'


class NFunc:
    def __init__(self, func: FunctionDefinition, specializable: bool):
        self.func = func
        self.name = func.name
        self.specializable = specializable
        self.params: List[NVar] = []
        self.rets: List[Optional[NVar]] = []
        self.ret_itypes = [
            parse_int_type(r.type_name.name) if (r.type_name and not r.type_name.is_array
                                                 and not r.type_name.is_mapping) else None
            for r in func.return_parameters
        ]
        self.ret_rngs = [EMPTY for _ in func.return_parameters]
        self.param_num: List[bool] = []
        self.ret_num: List[bool] = []


class _Loop:
    def __init__(self, upper: Dict[str, int], lower: Dict[str, int], sites: Dict[str, int],
                 nested: Set[str]):
        self.upper = upper
        self.lower = lower
        self.sites = sites
        self.nested = nested


def _target_names(expr) -> List[str]:
    if isinstance(expr, Identifier):
        return [expr.name]
    if isinstance(expr, TupleExpression):
        out = []
        for c in expr.components:
            if c is not None:
                out.extend(_target_names(c))
        return out
    return []


def _count_mod_sites(node, sites: Dict[str, int], nested: Set[str], depth: int) -> None:
    """Count, per variable name, the statements that modify it inside one loop."""
    def visit_expr(e, d):
        if e is None:
            return
        if isinstance(e, BinaryOperation):
            if e.operator in _ASSIGN_OPS:
                for n in _target_names(e.left):
                    sites[n] = sites.get(n, 0) + 1
                    if d > 0:
                        nested.add(n)
            visit_expr(e.left, d)
            visit_expr(e.right, d)
        elif isinstance(e, UnaryOperation):
            if e.operator in ('++', '--', 'delete'):
                for n in _target_names(e.operand):
                    sites[n] = sites.get(n, 0) + 1
                    if d > 0:
                        nested.add(n)
            visit_expr(e.operand, d)
        elif isinstance(e, TernaryOperation):
            visit_expr(e.condition, d)
            visit_expr(e.true_expression, d)
            visit_expr(e.false_expression, d)
        elif isinstance(e, FunctionCall):
            visit_expr(e.function, d)
            for a in e.arguments:
                visit_expr(a, d)
            for a in e.named_arguments.values():
                visit_expr(a, d)
        elif isinstance(e, MemberAccess):
            visit_expr(e.expression, d)
        elif isinstance(e, IndexAccess):
            visit_expr(e.base, d)
            visit_expr(e.index, d)
        elif isinstance(e, TupleExpression):
            for c in e.components:
                visit_expr(c, d)
        elif isinstance(e, TypeCast):
            visit_expr(e.expression, d)

    def visit_stmt(s, d):
        if s is None:
            return
        if isinstance(s, Block):
            for x in s.statements:
                visit_stmt(x, d)
        elif isinstance(s, ExpressionStatement):
            visit_expr(s.expression, d)
        elif isinstance(s, VariableDeclarationStatement):
            for decl in s.declarations:
                if decl is not None and decl.name:
                    # A declaration inside the loop body re-runs every iteration.
                    sites[decl.name] = sites.get(decl.name, 0) + 2
            visit_expr(s.initial_value, d)
        elif isinstance(s, IfStatement):
            visit_expr(s.condition, d)
            visit_stmt(s.true_body, d)
            visit_stmt(s.false_body, d)
        elif isinstance(s, ForStatement):
            visit_stmt(s.init, d + 1)
            visit_expr(s.condition, d + 1)
            visit_expr(s.post, d + 1)
            visit_stmt(s.body, d + 1)
        elif isinstance(s, (WhileStatement, DoWhileStatement)):
            visit_expr(s.condition, d + 1)
            visit_stmt(s.body, d + 1)
        elif isinstance(s, ReturnStatement):
            visit_expr(s.expression, d)
        elif isinstance(s, DeleteStatement):
            for n in _target_names(s.expression):
                sites[n] = sites.get(n, 0) + 1
        elif isinstance(s, AssemblyStatement):
            for n in _IDENT_RE.findall(s.block.code or ''):
                sites[n] = sites.get(n, 0) + 2
        elif isinstance(s, EmitStatement):
            visit_expr(s.event_call, d)
        elif isinstance(s, RevertStatement):
            visit_expr(s.error_call, d)

    if isinstance(node, Statement):
        visit_stmt(node, depth)
    else:
        visit_expr(node, depth)


def _conjuncts(e):
    if isinstance(e, BinaryOperation) and e.operator == '&&':
        return _conjuncts(e.left) + _conjuncts(e.right)
    if isinstance(e, TupleExpression) and len(e.components) == 1 and e.components[0] is not None:
        return _conjuncts(e.components[0])
    return [e]


class NumericAnalyzer:
    """Proves integer ranges for one contract and annotates its AST for number codegen."""

    def __init__(self, contract: ContractDefinition, registry=None,
                 bigint_methods: Optional[Set[str]] = None, level: int = 3,
                 copy_methods: Optional[Set[str]] = None):
        # level 1: for-loop counters; 2: every local; 3: also in-contract function signatures.
        self.level = level
        self.copy_methods = copy_methods or set()
        # Original name -> NFunc of its number-typed copy.
        self.copies: Dict[str, 'NFunc'] = {}
        self._copy_sites: Dict[int, Tuple[FunctionCall, str, List]] = {}
        self._ever_small: Dict[str, List[bool]] = {}
        self._unchecked = False
        self.contract = contract
        self.registry = registry
        self.bigint_methods = bigint_methods or set()
        self.funcs: Dict[str, NFunc] = {}
        self.vars: Dict[int, NVar] = {}
        self.state_types: Dict[str, TypeName] = {
            v.name: v.type_name for v in contract.state_variables if v.type_name
        }
        self.const_values: Dict[str, Optional[int]] = {}
        self._const_exprs: Dict[str, Tuple[Expression, Optional[TypeName]]] = {}
        self._changed = False
        self._iteration = 0
        self._widened: Set[int] = set()
        self._scopes: List[Dict[str, NVar]] = []
        self._loops: List[_Loop] = []
        self._refine: Optional[Tuple[str, Optional[int], Optional[int]]] = None
        self._cur: Optional[NFunc] = None
        self._collect_constants()

    # -- setup ---------------------------------------------------------------------------

    def _collect_constants(self) -> None:
        reg = self.registry
        if reg is not None:
            for name, (expr, tn) in getattr(reg, 'constant_defs', {}).items():
                self._const_exprs[name] = (expr, tn)
            for base in self._all_bases(self.contract.name):
                for name, (expr, tn) in getattr(reg, 'contract_constant_defs', {}).get(base, {}).items():
                    self._const_exprs[name] = (expr, tn)
        for v in self.contract.state_variables:
            if v.mutability == 'constant' and v.initial_value is not None:
                self._const_exprs[v.name] = (v.initial_value, v.type_name)

    def _all_bases(self, name: str) -> List[str]:
        reg = self.registry
        out: List[str] = []
        stack = list(reversed(getattr(reg, 'contract_bases', {}).get(name, []) if reg else []))
        seen = set()
        while stack:
            b = stack.pop()
            if b in seen:
                continue
            seen.add(b)
            out.append(b)
            stack.extend(getattr(reg, 'contract_bases', {}).get(b, []))
        return list(reversed(out))

    def const_value(self, name: str) -> Optional[int]:
        if name in self.const_values:
            return self.const_values[name]
        self.const_values[name] = None  # cycle guard
        entry = self._const_exprs.get(name)
        val = None
        if entry is not None:
            expr, tn = entry
            saved = (self._scopes, self._refine)
            self._scopes, self._refine = [], None
            r, _ = self.ev(expr, record=False)
            self._scopes, self._refine = saved
            if r is not None and r.lo == r.hi and not r.trusted:
                it = parse_int_type(tn.name) if tn else None
                if it is None or _fits_type(r, it):
                    val = r.lo
        self.const_values[name] = val
        return val

    def _has_derived(self) -> bool:
        reg = self.registry
        if reg is None:
            return False
        return any(self.contract.name in bases for bases in getattr(reg, 'contract_bases', {}).values())

    def _collect_functions(self) -> None:
        by_name: Dict[str, List[FunctionDefinition]] = {}
        for f in self.contract.functions:
            if f.name:
                by_name.setdefault(f.name, []).append(f)
        derived = self._has_derived()
        is_library = self.contract.kind == 'library'
        for name, fs in by_name.items():
            if len(fs) != 1:
                continue  # overloads merge into one TS method; leave them bigint
            f = fs[0]
            if f.body is None:
                continue
            closed = (
                f.visibility in ('private', 'internal')
                and not f.is_virtual and not f.is_override and not f.modifiers
                and (f.visibility == 'private' or not (derived or is_library))
            )
            spec = self.level >= 3 and closed and name not in self.bigint_methods
            if self.level >= 2 and closed and name in self.copy_methods:
                # A private copy reached only from call sites whose integer args are proven small.
                clone = copy.deepcopy(f)
                clone.name = name + COPY_SUFFIX
                clone.visibility = 'private'
                f._ncopy = clone
                cf = NFunc(clone, True)
                clone._nfunc = cf
                for i, p in enumerate(clone.parameters):
                    v = self._var_for(p, p.name or f'_arg{i}', 'param')
                    if not p.name:
                        v.fixed_big = True
                        v.rng = type_range(v.itype) if v.itype else None
                    cf.params.append(v)
                for r in clone.return_parameters:
                    cf.rets.append(self._var_for(r, r.name, 'ret') if r.name else None)
                self.copies[name] = cf
                self.funcs[clone.name] = cf
            nf = NFunc(f, spec)
            f._nfunc = nf
            for i, p in enumerate(f.parameters):
                v = self._var_for(p, p.name or f'_arg{i}', 'param')
                if not spec or not p.name:
                    v.fixed_big = True
                    v.rng = type_range(v.itype) if v.itype else None
                nf.params.append(v)
            for r in f.return_parameters:
                nf.rets.append(self._var_for(r, r.name, 'ret') if r.name else None)
            self.funcs[name] = nf

    def _mark_indirect_refs(self) -> None:
        """A function named anywhere but a direct call's callee may have unseen call sites."""
        names = set(self.funcs)
        callees: Set[int] = set()
        found: Set[str] = set()

        def visit(n):
            if isinstance(n, FunctionCall) and isinstance(n.function, Identifier):
                callees.add(id(n.function))
            if isinstance(n, Identifier) and n.name in names and id(n) not in callees:
                found.add(n.name)
            if isinstance(n, MemberAccess) and n.member in names:
                found.add(n.member)
            if isinstance(n, (list, tuple)):
                for x in n:
                    visit(x)
                return
            if not hasattr(n, '__dataclass_fields__'):
                if isinstance(n, dict):
                    for x in n.values():
                        visit(x)
                return
            for f in n.__dataclass_fields__:
                visit(getattr(n, f))

        for f in self.contract.functions:
            visit(f.body)
        for m in self.contract.modifiers:
            visit(m.body)
        if self.contract.constructor is not None:
            visit(self.contract.constructor.body)
        for v in self.contract.state_variables:
            visit(v.initial_value)
        for name in found:
            nf = self.funcs[name]
            if nf.specializable:
                nf.specializable = False
                for p in nf.params:
                    p.fixed_big = True
                    p.rng = type_range(p.itype) if p.itype else None

    def _var_for(self, decl: VariableDeclaration, name: str, kind: str) -> NVar:
        v = self.vars.get(id(decl))
        if v is None:
            v = NVar(name, decl.type_name, kind)
            self.vars[id(decl)] = v
            decl._nvar = v
        return v

    # -- driver ----------------------------------------------------------------------------

    def run(self) -> None:
        if self.contract.kind == 'interface':
            return
        self._collect_functions()
        self._mark_indirect_refs()
        self._mark_assembly_vars()
        self._fixpoint()
        if self.copies:
            # Redirecting a call to a copy narrows ranges downstream, which can settle more sites;
            # each round re-proves every range from scratch under the current routing.
            for _ in range(16):
                if not self._settle_copy_sites():
                    break
                for v in self.vars.values():
                    if not v.fixed_big:
                        v.rng = EMPTY
                for nf in self.funcs.values():
                    nf.ret_rngs = [EMPTY for _ in nf.ret_rngs]
                self._fixpoint()
        # A copy no call site reached is dropped: its parameters never got a range.
        for name, cf in list(self.copies.items()):
            cf.func._used = self._reached(cf)
            if not cf.func._used:
                del self.copies[name]
                del self.funcs[cf.name]
        self._decide()
        # Final pass: every node's range under the settled variable ranges.
        for nf in self.funcs.values():
            self._walk_function(nf)
        for nf in self.funcs.values():
            self._classify_function(nf)

    def _fixpoint(self) -> None:
        copies = set(map(id, self.copies.values()))
        for self._iteration in range(64):
            self._changed = False
            for nf in self.funcs.values():
                # A copy no routed call has reached yet would read its empty parameters as 0.
                if id(nf) in copies and not self._reached(nf):
                    continue
                self._walk_function(nf)
            if not self._changed:
                break

    def _settle_copy_sites(self) -> bool:
        """Route a call to its function's copy when every integer argument is proven small, except
        for parameters no call site ever passes a small value (packed words), which stay bigint,
        and at least one small argument is not a field read (which would convert back and forth).

        A site's state only moves None -> 'on' -> 'off', and a parameter only becomes
        small-at-some-site, so the rounds terminate.
        """
        changed = False
        for e, name, rngs in self._copy_sites.values():
            flags = self._ever_small.setdefault(name, [False] * len(rngs))
            for i, (v, r) in enumerate(zip(self.funcs[name].params, rngs)):
                if not flags[i] and self._small(v, r):
                    flags[i] = changed = True
        for e, name, rngs in self._copy_sites.values():
            state = getattr(e, '_ncopy_state', None)
            if state == 'off':
                continue
            flags = self._ever_small[name]
            params = self.funcs[name].params
            # A field read small only by its declared type would just convert back and forth.
            ok = (all(self._small(params[i], rngs[i]) for i in range(len(rngs)) if flags[i])
                  and any(self._small(p, r) and not (r.trusted and isinstance(a, (MemberAccess, IndexAccess)))
                          for p, r, a in zip(params, rngs, e.arguments)))
            if ok and state is None:
                e._ncopy_state = 'on'
                changed = True
            elif not ok and state == 'on':
                e._ncopy_state = 'off'
                changed = True
        return changed

    @staticmethod
    def _reached(cf: NFunc) -> bool:
        return any(p.rng is not EMPTY for p in cf.params if not p.fixed_big)

    def _small(self, v: NVar, r) -> bool:
        return isinstance(v.itype, tuple) and r is not EMPTY and r is not None and self._num_ok(r, v.itype)

    def _mark_assembly_vars(self) -> None:
        """Locals named inside inline assembly stay bigint: the Yul lowering reads them raw."""
        def visit(s, names: Set[str]):
            if isinstance(s, AssemblyStatement):
                names.update(_IDENT_RE.findall(s.block.code or ''))
            elif isinstance(s, Block):
                for x in s.statements:
                    visit(x, names)
            elif isinstance(s, IfStatement):
                visit(s.true_body, names)
                visit(s.false_body, names)
            elif isinstance(s, ForStatement):
                visit(s.init, names)
                visit(s.body, names)
            elif isinstance(s, (WhileStatement, DoWhileStatement)):
                visit(s.body, names)

        for nf in self.funcs.values():
            names: Set[str] = set()
            visit(nf.func.body, names)
            nf.asm_names = names
            for v in nf.params + [r for r in nf.rets if r is not None]:
                if v.name in names:
                    v.fixed_big = True

    # -- phase 1: ranges ---------------------------------------------------------------

    def _assign(self, v: NVar, r) -> None:
        if v.fixed_big:
            return
        new = rjoin(v.rng, r)
        if new != v.rng:
            if self._iteration >= _WIDEN_AFTER and v.rng is not EMPTY:
                new = None
            v.rng = new
            self._changed = True

    def _ret_join(self, nf: NFunc, i: int, r) -> None:
        new = rjoin(nf.ret_rngs[i], r)
        if new != nf.ret_rngs[i]:
            if self._iteration >= _WIDEN_AFTER and nf.ret_rngs[i] is not EMPTY:
                new = None
            nf.ret_rngs[i] = new
            self._changed = True

    def _lookup(self, name: str) -> Optional[NVar]:
        for scope in reversed(self._scopes):
            if name in scope:
                return scope[name]
        return None

    def _walk_function(self, nf: NFunc) -> None:
        self._cur = nf
        base: Dict[str, NVar] = {}
        for v in nf.params:
            base[v.name] = v
        for v in nf.rets:
            if v is not None:
                base[v.name] = v
                self._assign(v, Rng(0, 0))
        self._scopes = [base]
        self._loops = []
        self._refine = None
        for s in nf.func.body.statements:
            self._stmt(s)
        for i, v in enumerate(nf.rets):
            if v is not None:
                self._ret_join(nf, i, v.rng if not v.fixed_big else self._fixed_rng(v))
        self._scopes = []
        self._cur = None

    @staticmethod
    def _fixed_rng(v: NVar):
        return type_range(v.itype) if v.itype else None

    def _declare(self, decl: VariableDeclaration) -> NVar:
        v = self._var_for(decl, decl.name, 'local')
        if self._cur is not None and v.name in getattr(self._cur, 'asm_names', ()):
            v.fixed_big = True
        self._scopes[-1][decl.name] = v
        return v

    def _stmt(self, s) -> None:
        if s is None:
            return
        if isinstance(s, Block):
            outer, self._unchecked = self._unchecked, self._unchecked or s.is_unchecked
            self._scopes.append({})
            for x in s.statements:
                self._stmt(x)
            self._scopes.pop()
            self._unchecked = outer
        elif isinstance(s, VariableDeclarationStatement):
            self._var_decl(s)
        elif isinstance(s, ExpressionStatement):
            self._effect(s.expression)
        elif isinstance(s, IfStatement):
            self.ev(s.condition)
            self._scopes.append({})
            self._stmt(s.true_body)
            self._scopes.pop()
            self._scopes.append({})
            self._stmt(s.false_body)
            self._scopes.pop()
        elif isinstance(s, ForStatement):
            self._scopes.append({})
            self._stmt(s.init)
            if isinstance(s.init, VariableDeclarationStatement):
                for d in s.init.declarations:
                    if d is not None and getattr(d, '_nvar', None) is not None:
                        d._nvar.loop_counter = True
            self._enter_loop(s.condition, [s.body, s.post])
            self.ev(s.condition)
            self._stmt(s.body)
            if s.post is not None:
                self._effect(s.post)
            self._loops.pop()
            self._scopes.pop()
        elif isinstance(s, WhileStatement):
            self._enter_loop(s.condition, [s.body])
            self.ev(s.condition)
            self._scopes.append({})
            self._stmt(s.body)
            self._scopes.pop()
            self._loops.pop()
        elif isinstance(s, DoWhileStatement):
            self._loops.append(_Loop({}, {}, {}, set()))
            self._scopes.append({})
            self._stmt(s.body)
            self._scopes.pop()
            self.ev(s.condition)
            self._loops.pop()
        elif isinstance(s, ReturnStatement):
            self._return(s)
        elif isinstance(s, DeleteStatement):
            if isinstance(s.expression, Identifier):
                v = self._lookup(s.expression.name)
                if v is not None:
                    s.expression._nvar = v
                    self._assign(v, Rng(0, 0))
            else:
                self.ev(s.expression)
        elif isinstance(s, EmitStatement):
            self.ev(s.event_call)
        elif isinstance(s, RevertStatement):
            if s.error_call is not None:
                self.ev(s.error_call)
        elif isinstance(s, AssemblyStatement):
            for n in _IDENT_RE.findall(s.block.code or ''):
                v = self._lookup(n)
                if v is not None:
                    v.fixed_big = True
        elif isinstance(s, (BreakStatement, ContinueStatement)):
            pass

    def _enter_loop(self, cond, parts) -> None:
        sites: Dict[str, int] = {}
        nested: Set[str] = set()
        for p in parts:
            if p is not None:
                _count_mod_sites(p, sites, nested, 0)
        upper: Dict[str, int] = {}
        lower: Dict[str, int] = {}
        if cond is not None:
            for c in _conjuncts(cond):
                if not isinstance(c, BinaryOperation) or c.operator not in ('<', '<=', '>', '>=', '!='):
                    continue
                op, left, right = c.operator, c.left, c.right
                if not isinstance(left, Identifier) and isinstance(right, Identifier):
                    op = {'<': '>', '<=': '>=', '>': '<', '>=': '<=', '!=': '!='}[op]
                    left, right = right, left
                if not isinstance(left, Identifier):
                    continue
                r, _ = self.ev(right, record=False)
                if r is None:
                    continue
                if op == '<':
                    upper[left.name] = r.hi - 1
                elif op == '<=':
                    upper[left.name] = r.hi
                elif op == '>':
                    lower[left.name] = r.lo + 1
                elif op == '>=':
                    lower[left.name] = r.lo
                elif op == '!=' and r.lo == r.hi == 0:
                    v = self._lookup(left.name)
                    if v is not None and v.rng not in (EMPTY, None) and v.rng.lo >= 0:
                        lower[left.name] = 1
        self._loops.append(_Loop(upper, lower, sites, nested))

    def _modifying(self, name: str):
        """Context manager-ish: refine reads of `name` at its single in-loop modification site."""
        if not self._loops:
            return None
        lp = self._loops[-1]
        if lp.sites.get(name, 0) != 1 or name in lp.nested:
            return None
        hi = lp.upper.get(name)
        lo = lp.lower.get(name)
        if hi is None and lo is None:
            return None
        return (name, lo, hi)

    def _effect(self, e) -> None:
        """An expression in statement position (assignments, ++/--, calls)."""
        name = None
        if isinstance(e, BinaryOperation) and e.operator in _ASSIGN_OPS and isinstance(e.left, Identifier):
            name = e.left.name
        elif isinstance(e, UnaryOperation) and e.operator in ('++', '--') and isinstance(e.operand, Identifier):
            name = e.operand.name
        saved = self._refine
        if name is not None:
            ref = self._modifying(name)
            if ref is not None:
                self._refine = ref
        try:
            self.ev(e)
        finally:
            self._refine = saved

    @staticmethod
    def _is_abi_decode(e) -> bool:
        return (isinstance(e, FunctionCall) and isinstance(e.function, MemberAccess)
                and isinstance(e.function.expression, Identifier)
                and e.function.expression.name == 'abi' and e.function.member == 'decode')

    def _var_decl(self, s: VariableDeclarationStatement) -> None:
        decls = s.declarations
        if self._is_abi_decode(s.initial_value):
            # viem decodes small ints as numbers; the decl codegen re-boxes them as bigint.
            self.ev(s.initial_value)
            for d in decls:
                if d is not None and d.name:
                    self._declare(d).fixed_big = True
            return
        if len(decls) == 1 and decls[0] is not None:
            init_r = None
            if s.initial_value is not None:
                init_r, _ = self.ev(s.initial_value)
            else:
                init_r = Rng(0, 0)
            v = self._declare(decls[0])
            self._assign(v, init_r if s.initial_value is not None else Rng(0, 0))
            return
        comps = self._tuple_rngs(s.initial_value, len(decls))
        for d, r in zip(decls, comps):
            if d is not None and d.name:
                v = self._declare(d)
                self._assign(v, r)

    def _tuple_rngs(self, e, n: int) -> List:
        """Per-component ranges of a tuple-valued expression."""
        if isinstance(e, TupleExpression) and len(e.components) == n:
            return [self.ev(c)[0] if c is not None else None for c in e.components]
        if e is None:
            return [None] * n
        self.ev(e)
        out = [None] * n
        nf = getattr(e, '_nfunc', None) if isinstance(e, FunctionCall) else None
        if nf is not None and len(nf.ret_rngs) == n:
            out = [r if r is not EMPTY else Rng(0, 0) for r in nf.ret_rngs]
        elif isinstance(e, FunctionCall):
            types = self._call_ret_types(e)
            if types is not None and len(types) == n:
                out = [type_range(parse_int_type(t)) if t else None for t in types]
        e._ncomp_rngs = out
        return out

    def _return(self, s: ReturnStatement) -> None:
        nf = self._cur
        if s.expression is None:
            return
        n = len(nf.func.return_parameters)
        if n == 1:
            r, _ = self.ev(s.expression)
            self._ret_join(nf, 0, r)
            if nf.rets[0] is not None:
                self._assign(nf.rets[0], r)
            return
        comps = self._tuple_rngs(s.expression, n)
        for i, r in enumerate(comps):
            self._ret_join(nf, i, r)
            if nf.rets[i] is not None:
                self._assign(nf.rets[i], r)

    def _wrapped(self, e, op: str, r, t, record: bool):
        """The range of `e` after the wrap Solidity applies inside ``unchecked``, marking `e` for it."""
        wraps = (self._unchecked and op in _WRAPPING_OPS and isinstance(t, tuple)
                 and (r is None or not _fits_type(r, t))
                 # Counting up one at a time never reaches the end of a wide type.
                 and not (op == '++' and t[1] >= 64))
        if record:
            e._nwrap = t if wraps else None
        if not wraps:
            return r
        full = type_range(t)
        return Rng(full.lo, full.hi)

    # -- expression ranges -------------------------------------------------------------------

    def ev(self, e, record: bool = True):
        """(range, int type) of `e`; records assignments and call arguments when `record`."""
        if e is None:
            return None, None
        r, t = self._ev(e, record)
        if record:
            e._nr = r
            e._nt = t
        return r, t

    def _ident_rng(self, e: Identifier, record: bool):
        v = self._lookup(e.name)
        if v is not None:
            if record:
                e._nvar = v
            if v.fixed_big:
                return self._fixed_rng(v), v.itype
            r = v.rng if v.rng is not EMPTY else Rng(0, 0)
            ref = self._refine
            if ref is not None and ref[0] == e.name and r is not None:
                lo = r.lo if ref[1] is None else max(r.lo, ref[1])
                hi = r.hi if ref[2] is None else min(r.hi, ref[2])
                if lo <= hi:
                    r = Rng(lo, hi, r.trusted)
            return r, v.itype
        val = self.const_value(e.name) if e.name in self._const_exprs else None
        if val is not None:
            tn = self._const_exprs[e.name][1]
            return Rng(val, val), (parse_int_type(tn.name) if tn else 'lit')
        tn = self.state_types.get(e.name)
        if tn is not None and not tn.is_array and not tn.is_mapping:
            it = parse_int_type(tn.name)
            return type_range(it), it
        return None, None

    def _ev(self, e, record: bool):
        if isinstance(e, Literal):
            if e.kind in ('number', 'hex'):
                try:
                    v = int(e.value.replace('_', ''), 0)
                except ValueError:
                    return None, None
                return Rng(v, v), 'lit'
            return None, None
        if isinstance(e, Identifier):
            return self._ident_rng(e, record)
        if isinstance(e, TupleExpression):
            if len(e.components) == 1 and e.components[0] is not None:
                return self.ev(e.components[0], record)
            for c in e.components:
                if c is not None:
                    self.ev(c, record)
            return None, None
        if isinstance(e, BinaryOperation):
            return self._ev_binary(e, record)
        if isinstance(e, UnaryOperation):
            return self._ev_unary(e, record)
        if isinstance(e, TernaryOperation):
            self.ev(e.condition, record)
            a, ta = self.ev(e.true_expression, record)
            b, tb = self.ev(e.false_expression, record)
            return rjoin(a, b), common_type(ta, tb)
        if isinstance(e, TypeCast):
            return self._ev_cast(e.type_name.name, e.expression, record)
        if isinstance(e, FunctionCall):
            return self._ev_call(e, record)
        if isinstance(e, MemberAccess):
            return self._ev_member(e, record)
        if isinstance(e, IndexAccess):
            self.ev(e.base, record)
            self.ev(e.index, record)
            tn = self.static_type(e)
            it = parse_int_type(tn.name) if tn is not None and not tn.is_array and not tn.is_mapping else None
            return type_range(it), it
        if isinstance(e, IndexRangeAccess):
            self.ev(e.base, record)
            self.ev(e.start, record)
            self.ev(e.end, record)
            return None, None
        if isinstance(e, ArrayLiteral):
            for x in e.elements:
                self.ev(x, record)
            return None, None
        return None, None

    def _ev_binary(self, e: BinaryOperation, record: bool):
        op = e.operator
        if op in _ASSIGN_OPS:
            if op == '=' and isinstance(e.left, TupleExpression):
                comps = self._tuple_rngs(e.right, len(e.left.components)) if record else \
                    [None] * len(e.left.components)
                for c, r in zip(e.left.components, comps):
                    if isinstance(c, Identifier):
                        v = self._lookup(c.name)
                        if v is not None:
                            if record:
                                c._nvar = v
                                self._assign(v, r)
                    elif c is not None:
                        self.ev(c, record)
                return None, None
            if op == '=':
                r, t = self.ev(e.right, record)
                res = r
            else:
                lr, lt = self.ev(e.left, record)
                rr, rt = self.ev(e.right, record)
                t = lt
                res = self._wrapped(e, op[:-1], r_binop(op[:-1], lr, rr), t, record)
                e._nop_r = (lr, rr)
            if isinstance(e.left, Identifier):
                v = self._lookup(e.left.name)
                if v is not None:
                    if record:
                        e.left._nvar = v
                        self._assign(v, res)
                    return res, v.itype
            else:
                self.ev(e.left, record)
            return res, t
        if op in ('&&', '||'):
            self.ev(e.left, record)
            self.ev(e.right, record)
            return None, None
        a, ta = self.ev(e.left, record)
        b, tb = self.ev(e.right, record)
        if op in _CMP_OPS:
            return None, None
        if op in ('<<', '>>'):
            t = ta if ta != 'lit' else 'lit'
        elif op == '**':
            t = ta
        else:
            t = common_type(ta, tb)
        if op == '&' and isinstance(e.left, UnaryOperation) and e.left.operator == '~':
            pass
        return self._wrapped(e, op, r_binop(op, a, b), t, record), t

    def _ev_unary(self, e: UnaryOperation, record: bool):
        op = e.operator
        if op in ('++', '--'):
            r, t = self.ev(e.operand, record)
            res = r_binop('+' if op == '++' else '-', r, Rng(1, 1)) if r is not None else None
            res = self._wrapped(e, op, res, t, record)
            if isinstance(e.operand, Identifier):
                v = self._lookup(e.operand.name)
                if v is not None and record:
                    self._assign(v, res)
            e._nop_r = res
            return (res if e.is_prefix else r), t
        if op == 'delete':
            self.ev(e.operand, record)
            if isinstance(e.operand, Identifier):
                v = self._lookup(e.operand.name)
                if v is not None and record:
                    self._assign(v, Rng(0, 0))
            return None, None
        r, t = self.ev(e.operand, record)
        if op == '!':
            return None, None
        if op == '-':
            exact = Rng(-r.hi, -r.lo, r.trusted) if r is not None else None
            return self._wrapped(e, op, exact, t, record), t
        if r is None:
            return None, t
        if op == '~':
            return Rng(-r.hi - 1, -r.lo - 1, r.trusted), t
        return None, t

    def _ev_cast(self, tname: str, inner, record: bool):
        r, t = self.ev(inner, record)
        it = parse_int_type(tname)
        if it is None:
            return None, None
        signed, bits = it
        tr = type_range(it)
        if t == 'enum':
            # The mirror casts an enum (a TS number) with BigInt(e) & mask.
            if r is not None and r.lo == r.hi and not r.trusted:
                return r, it
            return Rng(0, min(255, tr.hi), True), it
        if r is not None and r.within(tr.lo, tr.hi):
            return r, it
        if bits == 256:
            # The mirror leaves a 256-bit cast's value untouched.
            return r, it
        # The mirror masks (uint) or BigInt.asIntN-wraps (int) a narrowing cast.
        return Rng(tr.lo, tr.hi, False), it

    def _ev_member(self, e: MemberAccess, record: bool):
        base = e.expression
        m = e.member
        if isinstance(base, FunctionCall) and isinstance(base.function, Identifier) \
                and base.function.name == 'type' and base.arguments:
            arg = base.arguments[0]
            if isinstance(arg, Identifier):
                it = parse_int_type(arg.name)
                tr = type_range(it)
                if tr is not None:
                    v = tr.hi if m == 'max' else tr.lo if m == 'min' else None
                    if v is not None:
                        return Rng(v, v), it
            return None, None
        if isinstance(base, Identifier):
            reg = self.registry
            if reg is not None and base.name in getattr(reg, 'enums', set()):
                members = getattr(reg, 'enum_members', {}).get(base.name)
                if members and m in members:
                    i = members.index(m)
                    return Rng(i, i), 'enum'
                return None, 'enum'
            if base.name in ('msg', 'block', 'tx', 'abi'):
                return None, None
            if reg is not None and base.name in getattr(reg, 'contract_constants', {}):
                if m in reg.contract_constants.get(base.name, set()):
                    key = f'{base.name}.{m}'
                    if key not in self._const_exprs:
                        d = getattr(reg, 'contract_constant_defs', {}).get(base.name, {}).get(m)
                        if d is not None:
                            self._const_exprs[key] = d
                    if key in self._const_exprs:
                        val = self.const_value(key)
                        if val is not None:
                            return Rng(val, val), 'lit'
                    return None, None
        self.ev(base, record)
        if m == 'length':
            return Rng(0, 2 ** 32 - 1), (False, 256)
        tn = self.static_type(e)
        if tn is None or tn.is_array or tn.is_mapping:
            return None, None
        reg = self.registry
        if reg is not None and tn.name in getattr(reg, 'enums', set()):
            return None, 'enum'
        it = parse_int_type(tn.name)
        return type_range(it), it

    def _call_ret_types(self, e: FunctionCall) -> Optional[List[str]]:
        """Declared return type names of a call outside this contract's analyzed functions."""
        reg = self.registry
        fn = e.function
        if isinstance(fn, Identifier):
            nf = self.funcs.get(fn.name)
            if nf is not None:
                return [r.type_name.name if r.type_name else '' for r in nf.func.return_parameters]
            if reg is not None:
                for base in self._all_bases(self.contract.name):
                    t = reg.method_return_types.get(base, {}).get(fn.name)
                    if t:
                        return [t]
            return None
        if isinstance(fn, MemberAccess) and reg is not None:
            q = fn.expression
            if isinstance(q, Identifier) and q.name in reg.method_return_types:
                t = reg.method_return_types[q.name].get(fn.member)
                return [t] if t else None
            qt = self.static_type(q)
            iface = None
            if qt is not None:
                iface = qt.name
            elif isinstance(q, FunctionCall) and isinstance(q.function, Identifier):
                iface = q.function.name
            if iface and iface in getattr(reg, 'interface_methods', {}):
                matches = [m for m in reg.interface_methods[iface] if m['name'] == fn.member]
                if len(matches) == 1:
                    return list(matches[0]['returns'])
        return None

    def _ev_call(self, e: FunctionCall, record: bool):
        fn = e.function
        if isinstance(fn, Identifier):
            name = fn.name
            if parse_int_type(name) is not None and len(e.arguments) == 1:
                return self._ev_cast(name, e.arguments[0], record)
            nf = self.funcs.get(name) if self._lookup(name) is None else None
            if nf is not None:
                rngs = [self.ev(a, record)[0] for a in e.arguments]
                cf = self.copies.get(name)
                if cf is not None and record and len(rngs) == len(nf.params):
                    self._copy_sites[id(e)] = (e, name, rngs)
                    e._ncopy = getattr(e, '_ncopy_state', None) == 'on'
                    if e._ncopy:
                        nf = cf
                if record:
                    e._nfunc = nf
                    if nf.specializable:
                        for v, r in zip(nf.params, rngs):
                            self._assign(v, r)
                if len(nf.ret_rngs) == 1:
                    r = nf.ret_rngs[0]
                    return (Rng(0, 0) if r is EMPTY else r), nf.ret_itypes[0]
                return None, None
        else:
            self.ev(fn, record)
        for a in e.arguments:
            self.ev(a, record)
        for a in e.named_arguments.values():
            self.ev(a, record)
        types = self._call_ret_types(e)
        if types is not None and len(types) == 1:
            reg = self.registry
            if reg is not None and types[0] in getattr(reg, 'enums', set()):
                return None, 'enum'
            it = parse_int_type(types[0])
            return type_range(it), it
        return None, None

    # -- static types ------------------------------------------------------------------------

    def static_type(self, e) -> Optional[TypeName]:
        if isinstance(e, Identifier):
            v = getattr(e, '_nvar', None) or self._lookup(e.name)
            if v is not None:
                return v.type_name
            return self.state_types.get(e.name)
        if isinstance(e, MemberAccess):
            if e.member == 'length':
                return TypeName(name='uint256')
            pt = self.static_type(e.expression)
            if pt is None or pt.is_mapping or pt.is_array:
                return None
            reg = self.registry
            if reg is None:
                return None
            sname = pt.name.split('.')[-1]
            fields = reg.struct_fields.get(sname)
            if not fields or e.member not in fields:
                return None
            info = fields[e.member]
            ftype, is_arr = info if isinstance(info, tuple) else (info, False)
            if ftype.startswith('mapping'):
                return None
            return TypeName(name=ftype, is_array=is_arr)
        if isinstance(e, IndexAccess):
            c = self.static_type(e.base)
            if c is None:
                return None
            if c.is_mapping:
                return c.value_type
            if c.is_array:
                dims = getattr(c, 'array_dimensions', 1) or 1
                if dims > 1:
                    return TypeName(name=c.name, is_array=True, array_dimensions=dims - 1)
                return TypeName(name=c.name)
            return None
        if isinstance(e, FunctionCall) and isinstance(e.function, Identifier):
            nf = self.funcs.get(e.function.name)
            if nf is not None and len(nf.func.return_parameters) == 1:
                return nf.func.return_parameters[0].type_name
        return None

    # -- decisions -------------------------------------------------------------------------

    @staticmethod
    def _num_ok(r, itype) -> bool:
        if r is EMPTY:
            return isinstance(itype, tuple)
        return (isinstance(itype, tuple) and r is not None and r.safe and _fits_type(r, itype))

    def _decide(self) -> None:
        for v in self.vars.values():
            allowed = self.level >= 2 or (self.level == 1 and v.loop_counter)
            v.num = allowed and (not v.fixed_big) and self._num_ok(v.rng, v.itype)
            if v.num and v.rng is EMPTY:
                v.rng = Rng(0, 0)
        for nf in self.funcs.values():
            nf.param_num = [v.num if nf.specializable else False for v in nf.params]
            nf.ret_num = []
            for i, it in enumerate(nf.ret_itypes):
                ok = nf.specializable and self._num_ok(nf.ret_rngs[i], it)
                rv = nf.rets[i]
                if rv is not None:
                    # A named return is the returned value: one representation for both.
                    ok = ok and rv.num
                    if not ok:
                        rv.num = False
                nf.ret_num.append(ok)
                if nf.ret_rngs[i] is EMPTY:
                    nf.ret_rngs[i] = Rng(0, 0)

    # -- phase 2: per-node representation ----------------------------------------------------

    def _classify_function(self, nf: NFunc) -> None:
        self._cur = nf
        for s in nf.func.body.statements:
            self._cls_stmt(s)
        self._cur = None

    def _cls_stmt(self, s) -> None:
        if s is None:
            return
        if isinstance(s, Block):
            for x in s.statements:
                self._cls_stmt(x)
        elif isinstance(s, VariableDeclarationStatement):
            if s.initial_value is not None:
                self.cls(s.initial_value)
        elif isinstance(s, ExpressionStatement):
            self.cls(s.expression)
        elif isinstance(s, IfStatement):
            self.cls(s.condition)
            self._cls_stmt(s.true_body)
            self._cls_stmt(s.false_body)
        elif isinstance(s, ForStatement):
            self._cls_stmt(s.init)
            if s.condition is not None:
                self.cls(s.condition)
            if s.post is not None:
                self.cls(s.post)
            self._cls_stmt(s.body)
        elif isinstance(s, (WhileStatement, DoWhileStatement)):
            self.cls(s.condition)
            self._cls_stmt(s.body)
        elif isinstance(s, ReturnStatement):
            if s.expression is not None:
                self.cls(s.expression)
        elif isinstance(s, EmitStatement):
            self.cls(s.event_call)
        elif isinstance(s, RevertStatement):
            if s.error_call is not None:
                self.cls(s.error_call)
        elif isinstance(s, DeleteStatement):
            self.cls(s.expression)

    @staticmethod
    def convertible(e) -> bool:
        """`e` can be emitted as a number (natively, as a constant, or via Number())."""
        k = getattr(e, '_nk', None)
        if k in ('num', 'lit'):
            return True
        r = getattr(e, '_nr', None)
        t = getattr(e, '_nt', None)
        return t not in (None, 'enum') and r is not None and r.safe

    def cls(self, e) -> Optional[str]:
        """Classify `e` bottom-up; returns its `_nk`."""
        if e is None:
            return None
        k = self._cls(e)
        if k is not None:
            e._nk = k
        elif hasattr(e, '_nk'):
            del e._nk
        return k

    def _lit_value(self, e) -> Optional[int]:
        r = getattr(e, '_nr', None)
        if r is not None and r.lo == r.hi and not r.trusted and r.safe:
            return r.lo
        return None

    def _cls(self, e) -> Optional[str]:
        if isinstance(e, Literal):
            v = self._lit_value(e)
            if v is not None:
                e._nv = v
                return 'lit'
            return None
        if isinstance(e, Identifier):
            v = getattr(e, '_nvar', None)
            if v is not None:
                return 'num' if v.num else None
            cv = self._lit_value(e) if e.name in self._const_exprs else None
            if cv is not None:
                e._nv = cv
                return 'lit'
            return None
        if isinstance(e, TupleExpression):
            ks = [self.cls(c) for c in e.components]
            if len(e.components) == 1 and e.components[0] is not None:
                if ks[0] == 'lit':
                    e._nv = e.components[0]._nv
                return ks[0]
            return None
        if isinstance(e, BinaryOperation):
            return self._cls_binary(e)
        if isinstance(e, UnaryOperation):
            return self._cls_unary(e)
        if isinstance(e, TernaryOperation):
            self.cls(e.condition)
            ka = self.cls(e.true_expression)
            kb = self.cls(e.false_expression)
            r = getattr(e, '_nr', None)
            t = getattr(e, '_nt', None)
            if (('num' in (ka, kb)) and self.convertible(e.true_expression)
                    and self.convertible(e.false_expression) and r is not None and r.safe
                    and t is not None and _fits_type(r, t)):
                return 'num'
            return None
        if isinstance(e, (TypeCast, FunctionCall)):
            return self._cls_call(e)
        if isinstance(e, MemberAccess):
            self.cls(e.expression)
            if e.member == 'length' and not self._is_set_length(e):
                return 'num'
            if isinstance(e.expression, Identifier) and getattr(e, '_nt', None) == 'lit':
                v = self._lit_value(e)
                if v is not None:
                    e._nv = v
                    return 'lit'
            return None
        if isinstance(e, IndexAccess):
            self.cls(e.base)
            self.cls(e.index)
            return None
        if isinstance(e, IndexRangeAccess):
            self.cls(e.base)
            self.cls(e.start)
            self.cls(e.end)
            return None
        if isinstance(e, ArrayLiteral):
            for x in e.elements:
                self.cls(x)
            return None
        return None

    def _is_set_length(self, e: MemberAccess) -> bool:
        t = self.static_type(e.expression) if self._scopes else None
        name = t.name if t is not None else ''
        return name in ('AddressSet', 'Uint256Set', 'Bytes32Set', 'Int256Set') or \
            name.startswith('EnumerableSetLib.')

    def _cls_binary(self, e: BinaryOperation) -> Optional[str]:
        op = e.operator
        kl = self.cls(e.left)
        kr = self.cls(e.right)
        if op in _ASSIGN_OPS:
            v = getattr(e.left, '_nvar', None) if isinstance(e.left, Identifier) else None
            if v is not None and v.num and op != '=' and not getattr(e, '_nwrap', None):
                lr, rr = getattr(e, '_nop_r', (None, None))
                mode = binop_num_ok(op[:-1], lr, rr, getattr(e, '_nr', None), v.itype)
                if mode is not None and self.convertible(e.right):
                    e._nmode = mode
            return None
        if op in ('&&', '||'):
            return None
        if op in _CMP_OPS:
            if ('num' in (kl, kr) and self.convertible(e.left) and self.convertible(e.right)):
                e._ncmp = True
            elif hasattr(e, '_ncmp'):
                del e._ncmp
            return None
        r = getattr(e, '_nr', None)
        t = getattr(e, '_nt', None)
        if getattr(e, '_nwrap', None):
            return None
        if kl == 'lit' and kr == 'lit':
            v = self._lit_value(e)
            if v is not None:
                e._nv = v
                return 'lit'
            return None
        lr = getattr(e.left, '_nr', None)
        rr = getattr(e.right, '_nr', None)
        if op == '&':
            # Bit test `x & (1 << b)` with an unbounded b: 0 once b passes x's width.
            for x, y in ((e.left, e.right), (e.right, e.left)):
                if (isinstance(y, BinaryOperation) and y.operator == '<<'
                        and getattr(y.left, '_nv', None) == 1 and getattr(y.left, '_nk', None) == 'lit'
                        and getattr(x, '_nk', None) == 'num'
                        and getattr(x, '_nr', None) is not None and x._nr.within(0, I32_MAX)
                        and getattr(y.right, '_nr', None) is not None and y.right._nr.lo >= 0
                        and self.convertible(y.right)
                        and not (y.right._nr.hi <= 30 and getattr(y, '_nk', None) == 'num')):
                    e._nbittest = (x, y.right)
                    return 'num'
            # `x & ~y` with a nonnegative x: the mirror's ~y = -y - 1 is exact on int32.
            for x, y in ((e.left, e.right), (e.right, e.left)):
                if (isinstance(y, UnaryOperation) and y.operator == '~'
                        and getattr(y.operand, '_nr', None) is not None and y.operand._nr.i32
                        and self.convertible(y.operand)
                        and getattr(x, '_nr', None) is not None and x._nr.within(0, I32_MAX)
                        and self.convertible(x)
                        and 'num' in (getattr(x, '_nk', None), getattr(y.operand, '_nk', None))):
                    y._nk = 'num'
                    e._nmode = 'plain'
                    return 'num'
        mode = binop_num_ok(op, lr, rr, r, t if t is not None else None)
        if mode is None or not (self.convertible(e.left) and self.convertible(e.right)):
            return None
        if 'num' not in (kl, kr):
            return None
        e._nmode = mode
        return 'num'

    def _cls_unary(self, e: UnaryOperation) -> Optional[str]:
        op = e.operator
        k = self.cls(e.operand)
        if op in ('++', '--'):
            v = getattr(e.operand, '_nvar', None) if isinstance(e.operand, Identifier) else None
            return 'num' if (v is not None and v.num) else None
        if op == '-' and not getattr(e, '_nwrap', None):
            r = getattr(e, '_nr', None)
            t = getattr(e, '_nt', None)
            if k == 'lit':
                v = self._lit_value(e)
                if v is not None:
                    e._nv = v
                    return 'lit'
            if k == 'num' and r is not None and r.safe and t is not None and _fits_type(r, t):
                return 'num'
            return None
        return None  # `~` only runs on numbers under a mask (see `&`); `!` is boolean

    def _cls_call(self, e) -> Optional[str]:
        if isinstance(e, TypeCast):
            tname, inner, args = e.type_name.name, e.expression, [e.expression]
        else:
            fn = e.function
            if not isinstance(fn, Identifier):
                self.cls(fn)
            args = list(e.arguments)
            for a in args:
                self.cls(a)
            for a in e.named_arguments.values():
                self.cls(a)
            nf = getattr(e, '_nfunc', None)
            if nf is not None:
                return 'num' if (len(nf.ret_num) == 1 and nf.ret_num[0]) else None
            if not (isinstance(fn, Identifier) and parse_int_type(fn.name) is not None and len(args) == 1):
                return None
            tname, inner = fn.name, args[0]
        if isinstance(e, TypeCast):
            self.cls(inner)
        it = parse_int_type(tname)
        r = getattr(e, '_nr', None)
        if getattr(inner, '_nt', None) == 'enum':
            v = self._lit_value(e)
            if v is not None:
                e._nv = v
                return 'lit'
            if r is not None:
                e._ncast = 'enum'
                return 'num'
            return None
        kin = getattr(inner, '_nk', None)
        if kin == 'lit':
            v = self._lit_value(e)
            if v is not None:
                e._nv = v
                return 'lit'
            return None
        if kin != 'num':
            return None
        if it is None:
            return None
        ir = getattr(inner, '_nr', None)
        tr = type_range(it)
        if ir is not None and ir.within(tr.lo, tr.hi):
            e._ncast = 'id'
            return 'num'
        if (not it[0]) and it[1] <= 31 and ir is not None and ir.i32:
            e._ncast = 'mask'
            return 'num'
        if it[0] and it[1] <= 32 and ir is not None and ir.i32:
            e._ncast = 'sext'
            return 'num'
        return None
