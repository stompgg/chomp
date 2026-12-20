"""Cross-file symbol table for the Rust backend.

Built in a pre-pass over every parsed source unit before any emission. The
TS backend gets by with the looser ``TypeRegistry`` (names + string types)
because everything is bigint; Rust emission needs full ``SolType`` fidelity
for function signatures (parameter passing mode, widening at call sites),
struct fields (fixed-array sizes), and constants (const-evaluated values so
fixed array sizes and const initializers can be materialized).
"""

from dataclasses import dataclass, field
from typing import Dict, List, Optional, Tuple

# Sentinel import kept light; FuncSig.param_lowered entries are
# (contract_name, state_var_name, key SolType) tuples or None.

from ..parser.ast_nodes import (
    BinaryOperation,
    ContractDefinition,
    DeleteStatement,
    Expression,
    FunctionCall,
    FunctionDefinition,
    Identifier,
    IndexAccess,
    Literal,
    MemberAccess,
    SourceUnit,
    TernaryOperation,
    TupleExpression,
    TypeCast,
    UnaryOperation,
    VariableDeclaration,
)
from ..parser.visitor import iter_child_nodes, walk_nodes
from .soltypes import SolType, parse_elementary, UNKNOWN


@dataclass
class FuncSig:
    name: str
    container: Optional[str]           # contract/library/interface name, None for free fns
    container_kind: str                # 'contract' | 'library' | 'interface' | ''
    param_names: List[str]
    param_types: List[SolType]
    return_types: List[SolType]
    mutability: str                    # '', 'view', 'pure', 'payable'
    # Phase 2: does this function (transitively) need `world: &mut World`?
    # True when it touches contract state, msg/block env, or makes a
    # world-routed call (aliased interface / external interface / a callee
    # that itself needs world). Computed as a call-graph fixed point.
    needs_world: bool = False
    # Per-parameter storage lowering: None = normal passing; otherwise
    # (contract, mapping_state_var, key SolType) — the parameter was a
    # `T storage` ref into that root mapping and is passed as its KEY
    # (a world-taking callee cannot also borrow world through an argument).
    param_lowered: List = field(default_factory=list)
    # Indices of `bytes memory` params passed as `&[u8]` (read-only; see _compute_ro_bytes).
    ro_bytes: set = field(default_factory=set)

    def return_type(self) -> SolType:
        if not self.return_types:
            return SolType('tuple', members=())
        if len(self.return_types) == 1:
            return self.return_types[0]
        return SolType('tuple', members=tuple(self.return_types))


@dataclass
class ConstSig:
    name: str
    sol_type: SolType
    value: Optional[int]               # const-evaluated numeric value, if any
    initial_value: Optional[Expression]
    container: Optional[str] = None    # library/contract that declares it, None = file scope
    is_lazy: bool = False              # emitted as LazyLock (non-const-evaluable initializer)


class RustSymbols:
    """Symbol table spanning every file handed to the Rust backend."""

    def __init__(self):
        self.enums: Dict[str, List[str]] = {}
        self.structs: Dict[str, List[Tuple[str, SolType]]] = {}
        # struct name -> ordered raw TypeName list (for emission-time detail)
        self.struct_type_names: Dict[str, list] = {}
        # struct name -> raw AST definition (slot-layout computation)
        self.struct_defs: Dict[str, object] = {}
        # struct name -> slot-0 SlotLayout, for structs whose raw slot is read
        # or written by Yul.
        self.slot_layouts: Dict[str, object] = {}
        # Keyed by (container, name): the same constant name can exist at file
        # scope AND inside contracts with different types (live example:
        # Constants.sol's uint256 SWITCH_PRIORITY vs FairCPU's uint32 one) —
        # a bare-name table silently clobbers and mistypes emissions.
        self.constants: Dict[Tuple[Optional[str], str], ConstSig] = {}
        self.interfaces: set = set()
        self.libraries: set = set()
        self.contracts: set = set()
        # (container or None, fn name) -> FuncSig ; overloads keep the longest
        self.functions: Dict[Tuple[Optional[str], str], FuncSig] = {}
        # type/contract name -> rust module path segments, e.g. ('types', 'TypeCalcLib')
        self.module_of: Dict[str, Tuple[str, ...]] = {}
        # state variables per contract: name -> SolType
        self.state_vars: Dict[str, Dict[str, SolType]] = {}
        # function bodies for the needs_world scan: (container, name) -> FunctionDefinition
        self.function_defs: Dict[Tuple[Optional[str], str], 'FunctionDefinition'] = {}
        # Phase-2 world configuration (set by the driver before compute_needs_world)
        self.stateful_contracts: set = set()        # contracts with world-resident state
        self.interface_aliases: Dict[str, str] = {} # IEngine -> Engine (transpiled impl)
        self.external_interfaces: set = set()       # routed to world.ext (harness mocks)
        self.stub_calls: set = set()                # bare fn names emitted as stubs
        self.noop_calls: set = set()                # bare fn names whose calls are dropped
        self.stub_functions: set = set()            # fn names whose bodies are stubbed
        self.skip_bases: set = set()                # bases excluded from linearization
        self.dispatch_interfaces: set = set()       # interfaces routed through dispatchers
        # (leaf, defining_container, fname, arity) -> static super-dispatch target
        self.super_targets: Dict[Tuple[str, str, str, int], Tuple[str, str]] = {}
        self.base_contract_names: set = set()       # contracts emitted only flattened
        self.included_containers: Optional[set] = None  # containers whose files are emitted
        self.ext_calls: Dict[Tuple[str, str], Optional['FuncSig']] = {}
        self.flatten_bases: Dict[str, list] = {}
        self.contract_defs: Dict[str, object] = {}  # name -> ContractDefinition
        # (container, name) -> [(FuncSig, FunctionDefinition)] per overload
        self.overloads: Dict[Tuple[Optional[str], str], list] = {}
        # State-variable mapping names some contract deletes entries from; '*' when a delete goes
        # through a mapping-typed local or parameter. Computed on first use.
        self._deleted_mappings: Optional[set] = None
        self.dense_mappings: set = set()

    def is_dense_mapping(self, t: SolType) -> bool:
        """Whether mapping type `t` is configured as dense (`denseMappings`)."""
        return bool(self.dense_mappings) and \
            f'{_sol_type_name(t.key)} => {_sol_type_name(t.value)}' in self.dense_mappings

    def mapping_handles_allowed(self, var: str) -> bool:
        """Whether generated code may resolve entries of the top-level state mapping `var` once
        to a slot handle (`Mapping::slot`, then `at_mut`). A handle stays exact until its entry is
        removed, so this is false when any contract deletes `var[k]` (matched by name, which covers
        inherited and shadowing declarations alike), and false for every mapping once a delete goes
        through a mapping-typed local or parameter that could alias one."""
        if self._deleted_mappings is None:
            self._deleted_mappings = self._scan_mapping_deletes()
        return '*' not in self._deleted_mappings and var not in self._deleted_mappings

    def _scan_mapping_deletes(self) -> set:
        state_names = {n for vars_ in self.state_vars.values() for n in vars_}
        out: set = set()
        for cdef in self.contract_defs.values():
            for fn in list(cdef.functions) + list(cdef.modifiers):
                declared = set()
                deletes = []
                stack = [fn]
                while stack:
                    node = stack.pop()
                    if isinstance(node, VariableDeclaration):
                        declared.add(node.name)
                    elif isinstance(node, DeleteStatement) and isinstance(node.expression, IndexAccess):
                        deletes.append(node.expression.base)
                    stack.extend(iter_child_nodes(node))
                for base in deletes:
                    if not isinstance(base, Identifier):
                        continue  # nested mapping: the top-level entry is untouched
                    if base.name in declared or base.name not in state_names:
                        out.add('*')
                    else:
                        out.add(base.name)
        return out

    # ------------------------------------------------------------------
    # Construction
    # ------------------------------------------------------------------

    @classmethod
    def build(cls, asts: Dict[str, SourceUnit]) -> 'RustSymbols':
        """``asts`` maps source-relative paths (no extension) to SourceUnits."""
        sym = cls()
        # Pass 1: names only, so SolType resolution in pass 2 sees everything.
        for rel_path, ast in asts.items():
            module = cls._module_path(rel_path)
            for enum in ast.enums:
                sym.enums[enum.name] = list(enum.members)
                sym.module_of[enum.name] = module
            for struct in ast.structs:
                sym.structs.setdefault(struct.name, [])
                sym.module_of[struct.name] = module
            for contract in ast.contracts:
                sym.module_of[contract.name] = module
                sym.contract_defs[contract.name] = contract
                if contract.kind == 'interface':
                    sym.interfaces.add(contract.name)
                elif contract.kind == 'library':
                    sym.libraries.add(contract.name)
                else:
                    sym.contracts.add(contract.name)
                for enum in contract.enums:
                    sym.enums[enum.name] = list(enum.members)
                    sym.module_of[enum.name] = module
                for struct in contract.structs:
                    sym.structs.setdefault(struct.name, [])
                    sym.module_of[struct.name] = module

        resolver = _TypeResolver(sym)

        # Pass 2: constants FIRST (all scopes), then const-eval, and only
        # then structs/signatures — fixed-array sizes named by constants
        # (uint256[MOVE_LANES_PER_MON]) must resolve regardless of file
        # order or constant-to-constant indirection, or the field silently
        # degrades to Vec<T>.
        for rel_path, ast in asts.items():
            module = cls._module_path(rel_path)
            for const in ast.constants:
                sym._record_constant(const, resolver, container=None)
                sym.module_of.setdefault(const.name, module)
            for contract in ast.contracts:
                for var in contract.state_variables:
                    if var.mutability == 'constant':
                        sym._record_constant(var, resolver, container=contract.name)

        evaluator = ConstEvaluator(sym)
        for _ in range(4):  # small fixed-point for cross-references
            progressed = False
            for const in sym.constants.values():
                if const.value is None and const.initial_value is not None and not const.is_lazy:
                    val = evaluator.eval(const.initial_value, const.sol_type)
                    if val is not None:
                        const.value = val
                        progressed = True
            if not progressed:
                break
        # Decide const vs LazyLock now, so references and definitions agree:
        # lazy iff the initializer is neither const-evaluated numeric nor a
        # literal-like cast (address(0xdead), bytes32(0), ...).
        for const in sym.constants.values():
            if const.value is None and const.initial_value is not None:
                const.is_lazy = not _initializer_is_literal_like(const.initial_value)

        # Pass 3: structs, state vars, and function signatures — every
        # constant-sized array now sees its evaluated size.
        for rel_path, ast in asts.items():
            for struct in ast.structs:
                sym._record_struct(struct, resolver)
            for contract in ast.contracts:
                for struct in contract.structs:
                    sym._record_struct(struct, resolver)
                state_types: Dict[str, SolType] = {}
                for var in contract.state_variables:
                    state_types[var.name] = resolver.resolve(var.type_name)
                sym.state_vars[contract.name] = state_types
                for func in contract.functions:
                    if not func.name:
                        continue
                    sig = FuncSig(
                        name=func.name,
                        container=contract.name,
                        container_kind=contract.kind,
                        param_names=[
                            p.name if p.name else f'_arg{i}'
                            for i, p in enumerate(func.parameters)
                        ],
                        param_types=[resolver.resolve(p.type_name) for p in func.parameters],
                        return_types=[resolver.resolve(r.type_name) for r in func.return_parameters],
                        mutability=func.mutability,
                    )
                    key = (contract.name, func.name)
                    sym.overloads.setdefault(key, []).append((sig, func))
                    existing = sym.functions.get(key)
                    if existing is None or len(sig.param_types) > len(existing.param_types):
                        sym.functions[key] = sig
                        sym.function_defs[key] = func
        sym._discover_slot_overlays(asts)
        return sym

    def lookup_overload(self, container: Optional[str], name: str, nargs: int):
        """Exact-arity overload resolution: returns (FuncSig, name_suffix)
        where the suffix is '' for the longest (canonical) overload and
        '__{arity}' for shorter siblings (Rust has no overloading)."""
        key = (container, name)
        cands = self.overloads.get(key)
        if cands is None:
            for base in self.flatten_bases.get(container, []):
                cands = self.overloads.get((base, name))
                if cands is not None:
                    break
        if not cands:
            return None
        longest = max(len(s.param_types) for s, _ in cands)
        for s, _ in cands:
            if len(s.param_types) == nargs:
                suffix = '' if len(s.param_types) == longest else f'__{nargs}'
                return (s, suffix)
        return None

    # ------------------------------------------------------------------
    # Phase 2: needs_world call-graph fixed point
    # ------------------------------------------------------------------

    def linearize_bases(self, name: str) -> list:
        """Non-interface base chain in Solidity MRO order (most-derived
        bases first). `contract X is A, B` linearizes X, B, A — bases
        right-to-left, transitive, keep-first. (True C3 only differs on
        diamonds, which this codebase does not have.) skip_bases (e.g.
        solady Ownable — assembly-slot machinery, dead on sim paths) are
        excluded; calls into them go through noopCalls/stubCalls."""
        cdef = self.contract_defs.get(name)
        if cdef is None:
            return []
        skip = self.skip_bases
        out: list = []
        for base in reversed(getattr(cdef, 'base_contracts', [])):
            bdef = self.contract_defs.get(base)
            if bdef is None or getattr(bdef, 'kind', '') == 'interface' or base in skip:
                continue
            for b in [base] + self.linearize_bases(base):
                if b not in out:
                    out.append(b)
        return out

    def configure_world(self, stateful_contracts, interface_aliases, external_interfaces,
                        stub_calls=(), flatten=None, included_containers=None,
                        stub_functions=(), noop_calls=(),
                        dispatch_interfaces=(), skip_bases=(), dense_mappings=()) -> None:
        self.skip_bases = set(skip_bases)
        # Mapping types ('uint256 => EffectInstance') backed by rt::DenseMapping.
        self.dense_mappings = {_norm_mapping_spec(m) for m in dense_mappings}
        self.stub_functions = set(stub_functions)
        self.stateful_contracts = set(stateful_contracts)
        self.interface_aliases = dict(interface_aliases)
        self.external_interfaces = set(external_interfaces)
        self.stub_calls = set(stub_calls)
        self.noop_calls = set(noop_calls)
        self.dispatch_interfaces = set(dispatch_interfaces)
        self.flatten_bases = dict(flatten or {})
        self.included_containers = set(included_containers) if included_containers else None
        # (leaf, defining_container, fname, arity) -> emitted fn name; filled
        # during contract emission, consulted by super-call resolution.
        self.emitted_fn_names: Dict[Tuple[str, str, str, int], str] = {}
        # (leaf, defining_container, fname, arity) -> (emitted_name,
        # target_defining_container): the static super-dispatch target.
        self.super_targets: Dict[Tuple[str, str, str, int], Tuple[str, str]] = {}

        # Auto-flatten: every emitted concrete/abstract contract folds its
        # transitive non-interface bases into its own module (config entries
        # override). Stateful status is DERIVED: any contract with merged
        # mutable state or a constructor gets a <Name>State in World.
        for name, cdef in self.contract_defs.items():
            if getattr(cdef, 'kind', '') not in ('contract', 'abstract'):
                continue
            if self.included_containers is not None and name not in self.included_containers:
                continue
            self.flatten_bases.setdefault(name, self.linearize_bases(name))
        for name, cdef in self.contract_defs.items():
            if getattr(cdef, 'kind', '') != 'contract':
                continue
            if self.included_containers is not None and name not in self.included_containers:
                continue
            defs = [cdef] + [self.contract_defs.get(b) for b in self.flatten_bases.get(name, [])]
            has_state = any(
                v.mutability != 'constant'
                for d in defs if d is not None
                for v in d.state_variables
            )
            has_ctor = any(d is not None and d.constructor is not None for d in defs)
            if has_state or has_ctor:
                self.stateful_contracts.add(name)

        # Contracts that appear as somebody's flatten base are emitted ONLY
        # flattened (no standalone module, no World field). This codebase
        # never deploys a contract that is also inherited from.
        self.base_contract_names = {
            b for bases in self.flatten_bases.values() for b in bases
        }

        # Flattened bases live inside the child's state struct: their state
        # vars and functions behave as the child's for the world analysis.
        for child, bases in self.flatten_bases.items():
            if child in self.stateful_contracts:
                for base in bases:
                    self.stateful_contracts.add(base)
                    # Merge base state vars into the child's set so world
                    # paths resolve to world.<child>.<var>.
                    merged = dict(self.state_vars.get(child, {}))
                    for k, v in self.state_vars.get(base, {}).items():
                        merged.setdefault(k, v)
                    self.state_vars[child] = merged
                    if self.included_containers is not None:
                        self.included_containers.add(base)

    def implements(self, name: str, iface: str) -> bool:
        """Transitive base walk (contracts AND interfaces)."""
        seen: set = set()
        stack = [name]
        while stack:
            n = stack.pop()
            if n == iface:
                return True
            if n in seen:
                continue
            seen.add(n)
            cdef = self.contract_defs.get(n)
            if cdef is not None:
                stack.extend(getattr(cdef, 'base_contracts', []))
        return False

    def dispatchable_contracts(self) -> list:
        """Concrete, included, non-base-only contracts — the ContractId
        universe for address-based dispatch and deploy_all."""
        out = []
        seen: set = set()
        for name, cdef in sorted(self.contract_defs.items()):
            if name in seen:
                continue
            seen.add(name)
            if getattr(cdef, 'kind', '') != 'contract':
                continue
            if name in self.base_contract_names:
                continue
            if self.included_containers is not None and name not in self.included_containers:
                continue
            out.append(name)
        return out

    def constructor_needs_world(self, leaf: str) -> bool:
        """True when the leaf's constructor CHAIN (own body, base-ctor args,
        base bodies) reads env (msg/block/tx/this) or calls a world-needing
        function — `construct` then takes `world: &mut World`."""
        found = [False]

        def visit(node):
            cls = type(node).__name__
            if cls == 'Identifier' and node.name == 'this':
                found[0] = True
            elif cls == 'MemberAccess':
                b = node.expression
                if type(b).__name__ == 'Identifier' and b.name in ('msg', 'block', 'tx'):
                    found[0] = True
            elif cls == 'FunctionCall':
                fn = node.function
                fcls = type(fn).__name__
                if fcls == 'Identifier':
                    if fn.name in self.noop_calls:
                        return
                    sig = self.lookup_function(leaf, fn.name) or self.functions.get((None, fn.name))
                    if sig is not None and sig.needs_world:
                        found[0] = True
                elif fcls == 'MemberAccess':
                    # Mirrors compute_needs_world's member-call classification, but
                    # consults final needs_world flags directly (this scan runs after
                    # the phase-2 fixed point) instead of building call edges.
                    base = fn.expression
                    bcls = type(base).__name__
                    if bcls == 'Identifier' and base.name == 'super':
                        for b in self.linearize_bases(leaf):
                            sig = self.functions.get((b, fn.member))
                            if sig is not None and sig.needs_world:
                                found[0] = True
                                break
                    elif bcls == 'Identifier' and (
                        base.name in self.libraries or base.name in self.contracts
                    ):
                        sig = self.functions.get((base.name, fn.member))
                        if sig is not None and sig.needs_world:
                            found[0] = True
                    else:
                        # Interface-value method call: external/dispatch interfaces
                        # always route via world; aliased dispatch inherits the
                        # impl's neediness (a public-state-var getter through an
                        # alias is a world field read).
                        for iface in (self.external_interfaces
                                      | self.dispatch_interfaces):
                            if (iface, fn.member) in self.functions:
                                found[0] = True
                                break
                        else:
                            for iface, alias in self.interface_aliases.items():
                                if (iface, fn.member) in self.functions:
                                    if fn.member in self.state_vars.get(alias, {}) \
                                            and (alias, fn.member) not in self.functions:
                                        found[0] = True
                                    else:
                                        sig = self.functions.get((alias, fn.member))
                                        if sig is not None and sig.needs_world:
                                            found[0] = True
                                    break
                            else:
                                for cname in self.contracts:
                                    sig = self.functions.get((cname, fn.member))
                                    if sig is not None and sig.needs_world:
                                        found[0] = True
                                        break

        def walk(root):
            for node in walk_nodes(root):
                if found[0]:
                    return
                visit(node)

        def scan_chain(cname):
            cdef = self.contract_defs.get(cname)
            if cdef is None or cdef.constructor is None:
                return
            walk(cdef.constructor.body)
            for bcc in getattr(cdef.constructor, 'base_constructor_calls', []):
                walk(bcc.arguments)
                scan_chain(bcc.base_name)

        scan_chain(leaf)
        return found[0]

    def world_state_contracts(self) -> list:
        """Contracts that own a <Name>State field in World: derived-stateful,
        concrete, included, and not base-only."""
        out = []
        for name in sorted(self.stateful_contracts):
            cdef = self.contract_defs.get(name)
            if cdef is None or getattr(cdef, 'kind', '') != 'contract':
                continue
            if name in self.base_contract_names:
                continue
            if self.included_containers is not None and name not in self.included_containers:
                continue
            out.append(name)
        return out

    def world_field_of(self, container: str) -> str:
        """World field owning this container's state (child for flattened bases)."""
        for child, bases in self.flatten_bases.items():
            if container in bases:
                return child
        return container

    def compute_needs_world(self) -> None:
        """Seed + propagate `needs_world` over the call graph.

        Seeds: touching a state variable of the enclosing stateful contract,
        msg./block./tx. access, or a method call through an interface-typed
        expression (alias or external dispatch always routes via world).
        Propagation: any caller of a needy function is needy.
        """
        from ..parser.ast_nodes import (
            Block as _Block, Expression as _Expr, Statement as _Stmt,
        )

        # Build per-function seed + call edges. EVERY overload body is
        # scanned (they share one FuncSig; the union decides).
        edges: Dict[Tuple[Optional[str], str], set] = {}
        scan_items = []
        for key, cands in self.overloads.items():
            for _sig, fd in cands:
                scan_items.append((key, fd))
        for key, func in scan_items:
            container, _ = key
            state_names = set(self.state_vars.get(container, {}).keys()) \
                if container in self.stateful_contracts else set()
            local_names = {p.name for p in func.parameters if p.name}
            seed = [False]
            callees: set = set()
            iface_param_names = {}
            for p in func.parameters:
                if p.type_name is not None and p.type_name.name in (
                    set(self.interface_aliases) | self.external_interfaces | self.interfaces
                ):
                    iface_param_names[p.name] = p.type_name.name

            def visit(node, _seed=seed, _callees=callees, _state=state_names,
                      _locals=local_names, _container=container,
                      _iface_params=iface_param_names):
                cls = type(node).__name__
                if cls == 'Identifier':
                    if node.name in _state:
                        _seed[0] = True
                    elif node.name == 'this':
                        _seed[0] = True  # address(this) -> world.env.current_contract
                elif cls == 'MemberAccess':
                    base = node.expression
                    if type(base).__name__ == 'Identifier' and base.name in ('msg', 'block', 'tx'):
                        _seed[0] = True
                elif cls == 'FunctionCall':
                    fn = node.function
                    fcls = type(fn).__name__
                    if fcls == 'Identifier':
                        _callees.add((_container, fn.name))
                        _callees.add((None, fn.name))
                        # constructor-style interface cast has no call edge
                    elif fcls == 'MemberAccess':
                        base = fn.expression
                        bcls = type(base).__name__
                        if bcls == 'Identifier' and base.name == 'super':
                            # Static super dispatch: the target is one of the
                            # defining contract's own bases (conservatively
                            # edge to all of them — over-approximating
                            # needs_world is always safe).
                            for b in self.linearize_bases(_container or ''):
                                _callees.add((b, fn.member))
                        elif bcls == 'Identifier' and (
                            base.name in self.libraries or base.name in self.contracts
                        ):
                            _callees.add((base.name, fn.member))
                        else:
                            # Possible interface-value method call: engine.getX(...),
                            # config.teamRegistry.getTeams(...). Aliased dispatch
                            # only propagates neediness through the callee edge
                            # (a pure impl keeps its callers pure); external
                            # dispatch always needs world (it lives on world.ext).
                            for iface in (self.external_interfaces
                                          | self.dispatch_interfaces):
                                if (iface, fn.member) in self.functions:
                                    _seed[0] = True
                                    break
                            for iface, alias in self.interface_aliases.items():
                                if (iface, fn.member) in self.functions:
                                    if fn.member in self.state_vars.get(alias, {}) \
                                            and (alias, fn.member) not in self.functions:
                                        # public-state-var getter: emitted as
                                        # a world field read at the call site
                                        _seed[0] = True
                                    else:
                                        _callees.add((alias, fn.member))
                                    break
                            # Concrete contract-typed values route statically
                            # into that contract's module (edge by member
                            # name — over-approximate, always safe).
                            for cname in self.contracts:
                                if (cname, fn.member) in self.functions:
                                    _callees.add((cname, fn.member))

            for node in walk_nodes(func.body):
                visit(node)
            # No blanket seed for stateful contracts: precision keeps pure
            # bit-helpers worldless — fewer borrow conflicts at call sites
            # and no world threading through hot math.
            sig = self.functions.get(key)
            if sig is not None:
                sig.needs_world = sig.needs_world or seed[0]
            edges.setdefault(key, set()).update(callees)

        # Fixed point
        changed = True
        while changed:
            changed = False
            for key, callees in edges.items():
                sig = self.functions.get(key)
                if sig is None or sig.needs_world:
                    continue
                for callee_key in callees:
                    callee = self.functions.get(callee_key)
                    if callee is None:
                        callee = self.lookup_function(callee_key[0], callee_key[1])
                    if callee is not None and callee.needs_world:
                        sig.needs_world = True
                        changed = True
                        break

        self._compute_param_lowering()
        self._compute_ro_bytes()

    def _compute_ro_bytes(self) -> None:
        """`bytes memory` params of internal functions that are only READ become `&[u8]`.

        Solidity passes memory values to internal calls by reference; the default emission clones
        the `Vec<u8>` into each callee instead. A param qualifies when every use of it in the body
        is `abi.decode`'s data argument or an argument to an internal call whose matching param
        also qualifies (call-graph fixed point) — then no code path writes or keeps it, and a
        shared borrow is exactly Solidity's aliasing. Marks the AST param (`_ro_bytes`) and records
        the indices on the signature (`ro_bytes`).
        """
        cands = {}   # (key, index) -> [callee edges (key, index)]
        params = {}  # (key, index) -> VariableDeclaration
        for key, overloads in self.overloads.items():
            if len(overloads) != 1:
                continue
            sig, func = overloads[0]
            if func.visibility not in ('internal', 'private') or func.body is None:
                continue
            for i, (p, pt) in enumerate(zip(func.parameters, sig.param_types)):
                if pt.kind != 'bytes' or not p.name \
                        or getattr(p, 'storage_location', '') not in ('memory', ''):
                    continue
                uses = allowed = 0
                edges = []
                for node in walk_nodes(func.body):
                    cls = type(node).__name__
                    if cls == 'Identifier' and node.name == p.name:
                        uses += 1
                    elif cls == 'FunctionCall':
                        fn = node.function
                        args = node.arguments
                        is_decode = type(fn).__name__ == 'MemberAccess' and fn.member == 'decode' \
                            and type(fn.expression).__name__ == 'Identifier' and fn.expression.name == 'abi'
                        for j, a in enumerate(args):
                            if type(a).__name__ != 'Identifier' or a.name != p.name:
                                continue
                            if is_decode and j == 0:
                                allowed += 1
                            elif type(fn).__name__ == 'Identifier':
                                callee = self.functions.get((key[0], fn.name)) and (key[0], fn.name) \
                                    or self.functions.get((None, fn.name)) and (None, fn.name)
                                if callee:
                                    allowed += 1
                                    edges.append((callee, j))
                if uses == allowed:
                    cands[(key, i)] = edges
                    params[(key, i)] = p
        changed = True
        while changed:
            changed = False
            for c, edges in list(cands.items()):
                if any(e not in cands for e in edges):
                    del cands[c]
                    changed = True
        for (key, i), p in params.items():
            if (key, i) in cands:
                p._ro_bytes = True
                self.functions[key].ro_bytes.add(i)

    def _compute_param_lowering(self) -> None:
        """`T storage` params of world-taking functions become KEY params.

        A world-taking callee cannot also borrow world through an argument
        (double &mut). Structs reachable from exactly one root mapping of a
        stateful contract (BattleConfig <- battleConfig, BattleData <-
        battleData) are re-derived inside the callee from the passed key.
        """
        # struct name -> (contract, state var, key type) for unique roots
        roots: Dict[str, Tuple[str, str, SolType]] = {}
        ambiguous: set = set()
        for contract in self.stateful_contracts:
            for var_name, st in self.state_vars.get(contract, {}).items():
                if st.kind == 'mapping' and st.value is not None \
                        and st.value.kind == 'struct':
                    sname = st.value.name
                    if sname in roots or sname in ambiguous:
                        ambiguous.add(sname)
                        roots.pop(sname, None)
                    else:
                        roots[sname] = (contract, var_name, st.key or UNKNOWN)

        # Every overload sig shares the canonical needs_world, then gets its
        # own lowering (arities differ).
        for key, cands in self.overloads.items():
            canonical = self.functions.get(key)
            for sig, func in cands:
                if canonical is not None:
                    sig.needs_world = canonical.needs_world
                lowered = []
                for p, pt in zip(func.parameters, sig.param_types):
                    entry = None
                    if sig.needs_world and getattr(p, 'storage_location', '') == 'storage':
                        if pt.kind == 'struct' and pt.name in roots:
                            entry = roots[pt.name]
                        else:
                            # No single key addresses this place — a nested
                            # mapping, or a struct reached through one (an
                            # array inside a mapped struct). Lower to a
                            # SELECTOR closure that re-derives the place from
                            # world per use (funnel: world::sel).
                            entry = ('!selector', pt, None)
                    lowered.append(entry)
                while len(lowered) < len(sig.param_types):
                    lowered.append(None)
                sig.param_lowered = lowered

    # Ext-call accumulation (ExternalCalls trait generation)
    def record_ext_call(self, iface: str, method: str) -> None:
        self.ext_calls[(iface, method)] = self.lookup_function(iface, method)

    @staticmethod
    def _module_path(rel_path: str) -> Tuple[str, ...]:
        parts = rel_path.replace('\\', '/').split('/')
        segs = []
        for i, p in enumerate(parts):
            if i < len(parts) - 1:
                segs.append(_sanitize_module(p))
            else:
                segs.append(p)  # file stem keeps its exact (PascalCase) name
        return tuple(segs)

    def _record_struct(self, struct, resolver) -> None:
        fields = []
        tns = []
        for member in struct.members:
            fields.append((member.name, resolver.resolve(member.type_name)))
            tns.append((member.name, member.type_name))
        self.structs[struct.name] = fields
        self.struct_type_names[struct.name] = tns
        self.struct_defs[struct.name] = struct

    def _discover_slot_overlays(self, asts) -> None:
        """Record slot-0 layouts for structs whose raw slot is touched by Yul."""
        from ..type_system.slots import discover_slot_layouts

        self.slot_layouts = discover_slot_layouts(
            asts.values(),
            enum_names=set(self.enums),
            struct_names=set(self.structs),
            struct_defs=self.struct_defs,
        )

    def slot_layout_at(self, name: str, index: int):
        """Layout of slot `index` of struct `name`, or None when it isn't exactly known."""
        from ..type_system.slots import slot_at

        struct = self.struct_defs.get(name)
        if struct is None:
            return None
        return slot_at(
            struct,
            index,
            enum_names=set(self.enums),
            struct_names=set(self.structs),
            structs=self.struct_defs,
        )

    def _record_constant(self, var, resolver, container) -> None:
        self.constants[(container, var.name)] = ConstSig(
            name=var.name,
            sol_type=resolver.resolve(var.type_name),
            value=None,
            initial_value=var.initial_value,
            container=container,
        )

    def lookup_constant(self, name: str, container: Optional[str] = None) -> Optional['ConstSig']:
        """Scoped constant resolution: the current container's own constant
        shadows a file-scope one of the same name (Solidity scoping); a
        file-scope constant is preferred over some other contract's."""
        if container is not None:
            sig = self.constants.get((container, name))
            if sig is not None:
                return sig
        sig = self.constants.get((None, name))
        if sig is not None:
            return sig
        matches = [s for (cont, n), s in sorted(
            self.constants.items(), key=lambda kv: (kv[0][0] or '', kv[0][1])
        ) if n == name]
        if len(matches) == 1:
            return matches[0]
        return None

    # ------------------------------------------------------------------
    # Queries
    # ------------------------------------------------------------------

    def lookup_function(self, container: Optional[str], name: str) -> Optional[FuncSig]:
        sig = self.functions.get((container, name))
        if sig is not None:
            return sig
        # Flattened inheritance: a child's bare call may resolve to a base
        # (Engine -> MappingAllocator).
        for base in self.flatten_bases.get(container, []):
            sig = self.functions.get((base, name))
            if sig is not None:
                return sig
        return None


def _sanitize_module(name: str) -> str:
    """Directory name -> valid Rust module identifier (game-layer -> game_layer)."""
    out = name.replace('-', '_').replace('.', '_')
    if out and out[0].isdigit():
        out = '_' + out
    return out


def _initializer_is_literal_like(expr: Expression) -> bool:
    """True for initializers the Rust backend can emit in a `const` context:
    plain literals and (nested) casts of literals — e.g. ``address(0x57B)``,
    ``bytes32(0)``. Runtime computations (hashing, abi encoding) are not."""
    if isinstance(expr, Literal):
        return expr.kind in ('number', 'hex', 'bool')
    if isinstance(expr, UnaryOperation) and expr.operator == '-':
        return _initializer_is_literal_like(expr.operand)
    if isinstance(expr, TypeCast):
        return _initializer_is_literal_like(expr.expression)
    if isinstance(expr, FunctionCall) and isinstance(expr.function, Identifier) \
            and len(expr.arguments) == 1:
        if parse_elementary(expr.function.name) is not None or expr.function.name == 'payable':
            return _initializer_is_literal_like(expr.arguments[0])
    if isinstance(expr, TupleExpression) and len(expr.components) == 1:
        return _initializer_is_literal_like(expr.components[0])
    return False


class _TypeResolver:
    """TypeName -> SolType without a codegen context (symbols only)."""

    def __init__(self, symbols: RustSymbols):
        self._symbols = symbols

    def resolve(self, tn) -> SolType:
        if tn is None:
            return UNKNOWN
        if tn.is_mapping:
            return SolType(
                'mapping',
                key=self.resolve(tn.key_type),
                value=self.resolve(tn.value_type),
            )
        base = self._resolve_name(tn.name)
        if tn.is_array:
            size = None
            size_expr = getattr(tn, 'array_size', None)
            if isinstance(size_expr, Literal) and size_expr.kind == 'number':
                size = int(str(size_expr.value), 0)
            elif isinstance(size_expr, Identifier):
                const = self._symbols.lookup_constant(size_expr.name)
                if const is not None and const.value is not None:
                    size = int(const.value)
                else:
                    # May not be evaluated yet during pass 2; try direct literal.
                    init = const.initial_value if const else None
                    if isinstance(init, Literal) and init.kind == 'number':
                        size = int(str(init.value), 0)
            dims = getattr(tn, 'array_dimensions', 1) or 1
            arr = SolType('array', elem=base, size=size)
            for _ in range(dims - 1):
                arr = SolType('array', elem=arr, size=None)
            return arr
        return base

    def _resolve_name(self, name: str) -> SolType:
        elem = parse_elementary(name)
        if elem is not None:
            return elem
        if '.' in name:
            name = name.split('.')[-1]
        sym = self._symbols
        if name in sym.enums:
            return SolType('enum', name=name)
        if name in sym.structs:
            return SolType('struct', name=name)
        if name in sym.interfaces:
            return SolType('interface', name=name)
        if name in sym.libraries:
            return SolType('library', name=name)
        if name in sym.contracts:
            return SolType('contract', name=name)
        return SolType('unknown', name=name)


class ConstEvaluator:
    """Evaluate constant initializer expressions to Python ints.

    Handles the shapes that appear in this codebase's ``Constants.sol`` and
    library constants: literals (incl. hex + ``_`` separators), unary minus,
    the full binary operator set, ``type(T).max/min``, integer casts
    (masking / sign behavior matching Solidity), references to other
    constants, and parenthesized tuples. Time units are already desugared by
    the parser into ``lit * seconds`` multiplications.

    Solidity evaluates constant expressions over UNTYPED literals in
    arbitrary-precision rational arithmetic (``10 / 4 * 2`` is exactly 5),
    while any subexpression involving a TYPED value (a declared constant,
    a cast, ``type(T).max``) uses that type's truncating integer semantics.
    Internally values are (Fraction, typed) pairs to reproduce both.

    Returns None for anything non-numeric (e.g. ``sha256(abi.encode(...))``,
    address literals) — those become LazyLock statics or special-cased
    emissions instead — and for a non-integral FINAL value (which could not
    have type-checked in the Solidity source anyway).
    """

    _MAX_POW_EXP = 100_000

    def __init__(self, symbols: RustSymbols):
        self._symbols = symbols

    def eval(self, expr: Expression, target: Optional[SolType] = None) -> Optional[int]:
        from fractions import Fraction
        r = self._eval(expr)
        if r is None:
            return None
        frac, _typed = r
        if frac.denominator != 1:
            return None
        return int(frac)

    def _eval(self, expr: Expression):
        from fractions import Fraction

        def lit(v: int, typed: bool):
            return (Fraction(v), typed)

        if isinstance(expr, Literal):
            if expr.kind in ('number', 'hex'):
                try:
                    return lit(int(str(expr.value).replace('_', ''), 0), False)
                except ValueError:
                    return None
            if expr.kind == 'bool':
                return lit(1 if expr.value == 'true' else 0, False)
            return None
        if isinstance(expr, Identifier):
            const = self._symbols.lookup_constant(expr.name)
            if const is not None and const.value is not None:
                return lit(const.value, True)
            return None
        if isinstance(expr, UnaryOperation):
            r = self._eval(expr.operand)
            if r is None:
                return None
            v, typed = r
            if expr.operator == '-':
                return (-v, typed)
            if expr.operator == '~':
                if v.denominator != 1:
                    return None
                return lit((~int(v)) & ((1 << 256) - 1), typed)
            return None
        if isinstance(expr, TupleExpression) and len(expr.components) == 1:
            return self._eval(expr.components[0])
        if isinstance(expr, BinaryOperation):
            lr = self._eval(expr.left)
            rr = self._eval(expr.right)
            if lr is None or rr is None:
                return None
            l, lt = lr
            r, rt = rr
            typed = lt or rt
            op = expr.operator
            if op == '+':
                return (l + r, typed)
            if op == '-':
                return (l - r, typed)
            if op == '*':
                return (l * r, typed)
            if op == '/':
                if r == 0:
                    return None
                if not typed:
                    return (l / r, False)  # exact rational division
                # Typed division truncates toward zero (Solidity int semantics)
                if l.denominator != 1 or r.denominator != 1:
                    return None
                li, ri = int(l), int(r)
                q = abs(li) // abs(ri)
                return lit(q if (li >= 0) == (ri >= 0) else -q, True)
            if op == '%':
                if r == 0 or l.denominator != 1 or r.denominator != 1:
                    return None
                li, ri = int(l), int(r)
                m = abs(li) % abs(ri)
                return lit(m if li >= 0 else -m, typed)
            if op == '**':
                if r.denominator != 1:
                    return None
                exp = int(r)
                if abs(exp) > self._MAX_POW_EXP:
                    return None
                if l not in (0, 1, -1) and abs(exp) > 4096:
                    return None  # guard pathological blowups
                if exp < 0:
                    if typed or l == 0:
                        return None  # negative exponents are rational-only
                    return (Fraction(1) / (l ** -exp), False)
                return (l ** exp, typed)
            if op in ('<<', '>>', '&', '|', '^'):
                if l.denominator != 1 or r.denominator != 1:
                    return None
                li, ri = int(l), int(r)
                if op == '<<':
                    if ri > self._MAX_POW_EXP or ri < 0:
                        return None
                    return lit(li << ri, typed)
                if op == '>>':
                    if ri < 0:
                        return None
                    return lit(li >> ri, typed)
                if op == '&':
                    return lit(li & ri, typed)
                if op == '|':
                    return lit(li | ri, typed)
                return lit(li ^ ri, typed)
            return None
        if isinstance(expr, TypeCast):
            return self._eval_cast(expr.type_name.name, expr.expression)
        if isinstance(expr, FunctionCall):
            func = expr.function
            # type(T).max/min arrives as MemberAccess over FunctionCall
            if isinstance(func, Identifier):
                t = parse_elementary(func.name)
                if t is not None and len(expr.arguments) == 1:
                    return self._eval_cast(func.name, expr.arguments[0])
            return None
        if isinstance(expr, MemberAccess):
            base = expr.expression
            if isinstance(base, FunctionCall) and isinstance(base.function, Identifier) \
                    and base.function.name == 'type' and base.arguments:
                arg = base.arguments[0]
                if isinstance(arg, Identifier):
                    t = parse_elementary(arg.name)
                    if t is not None and t.is_integer:
                        if expr.member == 'max':
                            if t.kind == 'uint':
                                return lit((1 << t.bits) - 1, True)
                            return lit((1 << (t.bits - 1)) - 1, True)
                        if expr.member == 'min':
                            if t.kind == 'uint':
                                return lit(0, True)
                            return lit(-(1 << (t.bits - 1)), True)
            # Library-qualified constant: Lib.CONST
            if isinstance(base, Identifier):
                const = self._symbols.lookup_constant(expr.member, base.name)
                if const is not None and const.value is not None:
                    from fractions import Fraction as _F
                    return (_F(const.value), True)
            return None
        if isinstance(expr, TernaryOperation):
            c = self._eval(expr.condition)
            if c is None:
                return None
            branch = expr.true_expression if c[0] != 0 else expr.false_expression
            return self._eval(branch)
        return None

    def _eval_cast(self, type_name: str, inner: Expression):
        from fractions import Fraction
        r = self._eval(inner)
        if r is None:
            return None
        v, _typed = r
        if v.denominator != 1:
            return None  # fractional -> integer conversion is a Solidity error
        t = parse_elementary(type_name)
        if t is None or not t.is_integer:
            return None
        vi = int(v) & ((1 << t.bits) - 1)
        if t.kind == 'int' and vi >= (1 << (t.bits - 1)):
            vi -= 1 << t.bits
        return (Fraction(vi), True)


def _sol_type_name(t: Optional[SolType]) -> str:
    """Solidity spelling of a mapping key/value type, as `denseMappings` writes it."""
    if t is None:
        return '?'
    if t.kind in ('uint', 'int'):
        return f'{t.kind}{t.bits}'
    if t.kind == 'bytes_fixed':
        return f'bytes{t.bytes_n}'
    if t.kind in ('enum', 'struct', 'interface', 'contract', 'library'):
        return t.name
    return t.kind


def _norm_mapping_spec(spec: str) -> str:
    key, _, value = spec.partition('=>')
    return f'{key.strip()} => {value.strip()}'
