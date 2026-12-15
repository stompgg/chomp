"""
Type registry for discovered Solidity types.

The TypeRegistry performs a first pass over Solidity source files to discover
all types (structs, enums, contracts, interfaces, etc.) before code generation.
"""

from typing import Dict, Set, List, Optional
from pathlib import Path


class TypeRegistry:
    """
    Registry of discovered types from Solidity source files.

    Performs a first pass over Solidity files to discover:
    - Structs
    - Enums
    - Constants
    - Interfaces
    - Contracts (with their methods and state variables)
    - Libraries
    """

    def __init__(self):
        self.structs: Set[str] = set()
        # struct name -> raw AST definition (storage slot-layout computation)
        self.struct_defs: Dict[str, 'StructDefinition'] = {}
        self.enums: Set[str] = set()
        self.constants: Set[str] = set()
        # Literal numeric values of constants (e.g. MOVE_LANES_PER_MON -> 4), so codegen can
        # resolve constant-sized fixed arrays at transpile time (avoids a Structs<->Constants
        # import cycle that a symbolic reference would create).
        self.constant_values: dict = {}
        # Constant initializers and declared types, for transpile-time range analysis:
        # file-level by name, contract-level per contract.
        self.constant_defs: Dict[str, tuple] = {}
        self.contract_constant_defs: Dict[str, Dict[str, tuple]] = {}
        # Enum name -> member names in declaration order.
        self.enum_members: Dict[str, List[str]] = {}

        self.interfaces: Set[str] = set()
        self.contracts: Set[str] = set()
        self.libraries: Set[str] = set()
        # Per-contract constant members. Library constants emit as `static readonly`, so a
        # qualified reference must resolve against the class, not the module singleton that
        # library *functions* use.
        self.contract_constants: Dict[str, Set[str]] = {}
        self.contract_methods: Dict[str, Set[str]] = {}
        self.contract_vars: Dict[str, Set[str]] = {}
        self.known_public_state_vars: Set[str] = set()
        self.known_public_mappings: Set[str] = set()  # Track public mappings for getter generation
        self.method_return_types: Dict[str, Dict[str, str]] = {}
        self.contract_paths: Dict[str, str] = {}
        self.contract_structs: Dict[str, Set[str]] = {}
        self.contract_bases: Dict[str, List[str]] = {}
        self.struct_paths: Dict[str, str] = {}
        self.struct_fields: Dict[str, Dict[str, str]] = {}
        # Interface method signatures: {interface_name: [{name, params: [(name, type)], returns: [type]}]}
        self.interface_methods: Dict[str, List[dict]] = {}


    def _record_constant_value(self, const) -> None:
        """Record a constant's literal numeric value when statically resolvable."""
        init = getattr(const, 'initial_value', None)
        if init is not None and init.__class__.__name__ == 'Literal' and getattr(init, 'kind', '') == 'number':
            try:
                self.constant_values[const.name] = int(str(init.value), 0)
            except ValueError:
                pass

    def discover_from_source(self, source: str, rel_path: Optional[str] = None) -> None:
        """Discover types from a single Solidity source string."""
        # Import here to avoid circular imports
        from ..lexer import Lexer
        from ..parser import Parser

        lexer = Lexer(source)
        tokens = lexer.tokenize()
        parser = Parser(tokens)
        ast = parser.parse()
        self.discover_from_ast(ast, rel_path)

    def discover_from_file(self, filepath: str, rel_path: Optional[str] = None) -> None:
        """Discover types from a Solidity file."""
        with open(filepath, 'r') as f:
            source = f.read()
        self.discover_from_source(source, rel_path)

    def discover_from_directory(self, directory: str, pattern: str = '**/*.sol') -> None:
        """Discover types from all Solidity files in a directory."""
        base_dir = Path(directory)
        for sol_file in base_dir.glob(pattern):
            try:
                rel_path = sol_file.relative_to(base_dir).with_suffix('')
                self.discover_from_file(str(sol_file), str(rel_path))
            except Exception as e:
                print(f"Warning: Could not parse {sol_file} for type discovery: {e}")

    def discover_from_ast(self, ast: 'SourceUnit', rel_path: Optional[str] = None) -> None:
        """Extract type information from a parsed AST."""
        # Top-level structs
        for struct in ast.structs:
            self.structs.add(struct.name)
            self.struct_defs[struct.name] = struct
            if rel_path and rel_path != 'Structs':
                self.struct_paths[struct.name] = rel_path
            self.struct_fields[struct.name] = {}
            for member in struct.members:
                if member.type_name:
                    is_array = getattr(member.type_name, 'is_array', False)
                    self.struct_fields[struct.name][member.name] = (member.type_name.name, is_array)

        # Top-level enums
        for enum in ast.enums:
            self.enums.add(enum.name)
            self.enum_members[enum.name] = list(enum.members)

        # Top-level constants
        for const in ast.constants:
            if const.mutability == 'constant':
                self.constants.add(const.name)
                self._record_constant_value(const)
                if const.initial_value is not None:
                    self.constant_defs[const.name] = (const.initial_value, const.type_name)

        # Contracts, interfaces, libraries
        for contract in ast.contracts:
            name = contract.name
            kind = contract.kind

            if kind == 'interface':
                self.interfaces.add(name)
                # Track interface method signatures for TypeScript interface generation
                iface_methods = []
                for func in contract.functions:
                    if func.name:
                        params = []
                        for p in func.parameters:
                            p_name = p.name if p.name else '_arg'
                            p_type = p.type_name.name if p.type_name else 'uint256'
                            params.append((p_name, p_type))
                        returns = []
                        for r in func.return_parameters:
                            r_type = r.type_name.name if r.type_name else 'uint256'
                            returns.append(r_type)
                        iface_methods.append({
                            'name': func.name,
                            'params': params,
                            'returns': returns,
                        })
                if iface_methods:
                    self.interface_methods[name] = iface_methods
            elif kind == 'library':
                self.libraries.add(name)
                self.contracts.add(name)
            else:
                self.contracts.add(name)

            if rel_path:
                self.contract_paths[name] = rel_path

            self.contract_bases[name] = contract.base_contracts or []

            # Contract-local structs
            contract_local_structs: Set[str] = set()
            for struct in contract.structs:
                self.structs.add(struct.name)
                self.struct_defs[struct.name] = struct
                contract_local_structs.add(struct.name)
                # Also record struct fields (same as top-level structs)
                self.struct_fields[struct.name] = {}
                for member in struct.members:
                    if member.type_name:
                        is_array = getattr(member.type_name, 'is_array', False)
                        self.struct_fields[struct.name][member.name] = (member.type_name.name, is_array)
            self.contract_structs[name] = contract_local_structs

            # Contract-local enums
            for enum in contract.enums:
                self.enums.add(enum.name)
                self.enum_members[enum.name] = list(enum.members)

            # Methods and return types
            methods = set()
            return_types: Dict[str, str] = {}
            for func in contract.functions:
                if func.name:
                    methods.add(func.name)
                    if func.return_parameters and len(func.return_parameters) == 1:
                        ret_type = func.return_parameters[0].type_name
                        if ret_type and ret_type.name:
                            return_types[func.name] = ret_type.name
            if contract.constructor:
                methods.add('constructor')
            if methods:
                self.contract_methods[name] = methods
            if return_types:
                self.method_return_types[name] = return_types

            # State variables
            state_vars = set()
            const_vars = set()
            for var in contract.state_variables:
                state_vars.add(var.name)
                if var.mutability == 'constant':
                    self.constants.add(var.name)
                    const_vars.add(var.name)
                    self._record_constant_value(var)
                    if var.initial_value is not None:
                        self.contract_constant_defs.setdefault(name, {})[var.name] = (
                            var.initial_value, var.type_name)
                if var.visibility == 'public' and var.mutability not in ('constant', 'immutable'):
                    self.known_public_state_vars.add(var.name)
                    # Track public mappings specifically for getter method generation
                    if var.type_name and var.type_name.is_mapping:
                        self.known_public_mappings.add(var.name)
            if state_vars:
                self.contract_vars[name] = state_vars
            if const_vars:
                self.contract_constants[name] = const_vars

    def merge(self, other: 'TypeRegistry') -> None:
        """Merge another registry into this one."""
        self.structs.update(other.structs)
        self.struct_defs.update(other.struct_defs)
        self.enums.update(other.enums)
        self.constants.update(other.constants)
        self.constant_defs.update(other.constant_defs)
        for name, defs in other.contract_constant_defs.items():
            self.contract_constant_defs.setdefault(name, {}).update(defs)
        self.enum_members.update(other.enum_members)
        self.interfaces.update(other.interfaces)
        self.contracts.update(other.contracts)
        self.libraries.update(other.libraries)

        for name, methods in other.contract_methods.items():
            if name in self.contract_methods:
                self.contract_methods[name].update(methods)
            else:
                self.contract_methods[name] = methods.copy()

        for name, vars in other.contract_vars.items():
            if name in self.contract_vars:
                self.contract_vars[name].update(vars)
            else:
                self.contract_vars[name] = vars.copy()

        for name, consts in other.contract_constants.items():
            if name in self.contract_constants:
                self.contract_constants[name].update(consts)
            else:
                self.contract_constants[name] = consts.copy()

        self.known_public_state_vars.update(other.known_public_state_vars)
        self.known_public_mappings.update(other.known_public_mappings)

        for name, ret_types in other.method_return_types.items():
            if name in self.method_return_types:
                self.method_return_types[name].update(ret_types)
            else:
                self.method_return_types[name] = ret_types.copy()

        for name, path in other.contract_paths.items():
            if name not in self.contract_paths:
                self.contract_paths[name] = path

        for name, structs in other.contract_structs.items():
            if name in self.contract_structs:
                self.contract_structs[name].update(structs)
            else:
                self.contract_structs[name] = structs.copy()

        for name, bases in other.contract_bases.items():
            if name not in self.contract_bases:
                self.contract_bases[name] = bases.copy()

        for struct_name, fields in other.struct_fields.items():
            if struct_name in self.struct_fields:
                self.struct_fields[struct_name].update(fields)
            else:
                self.struct_fields[struct_name] = fields.copy()

        for iface_name, methods in other.interface_methods.items():
            if iface_name not in self.interface_methods:
                self.interface_methods[iface_name] = methods.copy()

    def get_inherited_structs(self, contract_name: str) -> Dict[str, str]:
        """
        Get structs inherited from base contracts.

        Returns a dict mapping struct_name -> defining_contract_name.
        """
        inherited: Dict[str, str] = {}
        bases = self.contract_bases.get(contract_name, [])
        for base in bases:
            if base in self.contract_structs:
                for struct_name in self.contract_structs[base]:
                    if struct_name not in inherited:
                        inherited[struct_name] = base
            ancestor_structs = self.get_inherited_structs(base)
            for struct_name, defining_contract in ancestor_structs.items():
                if struct_name not in inherited:
                    inherited[struct_name] = defining_contract
        return inherited

    def get_all_inherited_vars(self, contract_name: str) -> Set[str]:
        """Get all state variables inherited from base contracts (transitively)."""
        inherited: Set[str] = set()
        bases = self.contract_bases.get(contract_name, [])
        for base in bases:
            if base in self.contract_vars:
                inherited.update(self.contract_vars[base])
            inherited.update(self.get_all_inherited_vars(base))
        return inherited

    def get_all_inherited_methods(
        self,
        contract_name: str,
        exclude_interfaces: bool = True
    ) -> Set[str]:
        """
        Get all methods inherited from base contracts (transitively).

        Args:
            contract_name: The contract to get inherited methods for
            exclude_interfaces: If True, skip interfaces (for TypeScript override)
        """
        inherited: Set[str] = set()
        bases = self.contract_bases.get(contract_name, [])
        for base in bases:
            if exclude_interfaces:
                is_interface = (
                    (base.startswith('I') and len(base) > 1 and base[1].isupper())
                    or base in self.interfaces
                )
                if is_interface:
                    continue
            if base in self.contract_methods:
                inherited.update(self.contract_methods[base])
            inherited.update(self.get_all_inherited_methods(base, exclude_interfaces))
        return inherited

    def get_canonical_param_names(
        self,
        contract_name: str,
        method_name: str,
        arity: int,
    ) -> Optional[List[str]]:
        """
        Canonical parameter names for `method_name`, from the interface that
        declares it — searched breadth-first through `contract_name`'s transitive
        base chain, so every override of a hook resolves to identical names.

        Returns None unless a declaring interface names every parameter of a
        matching-arity overload (partially-named declarations would produce
        misleading metadata).
        """
        seen: Set[str] = set()
        queue = list(self.contract_bases.get(contract_name, []))
        while queue:
            base = queue.pop(0)
            if base in seen:
                continue
            seen.add(base)
            for method in self.interface_methods.get(base, []):
                if method['name'] != method_name or len(method['params']) != arity:
                    continue
                names = [n for n, _t in method['params']]
                if all(n and not n.startswith('_arg') for n in names):
                    return names
            queue.extend(self.contract_bases.get(base, []))
        return None

    def get_interface_property_names(self, interface_name: str) -> Set[str]:
        """
        Auto-detect which parameterless interface methods are state variable getters.

        Checks all contracts that implement this interface. If any implementing
        contract has a public state variable matching the method name, the method
        is treated as a property (not a function) in the TypeScript interface.
        """
        iface_methods = self.interface_methods.get(interface_name, [])
        if not iface_methods:
            return set()

        # Find all contracts that list this interface in their bases
        implementors: List[str] = []
        for contract_name, bases in self.contract_bases.items():
            if interface_name in bases and contract_name not in self.interfaces:
                implementors.append(contract_name)

        if not implementors:
            return set()

        # Collect all state variable names from implementors (including inherited)
        implementor_vars: Set[str] = set()
        for impl in implementors:
            if impl in self.contract_vars:
                implementor_vars.update(self.contract_vars[impl])
            implementor_vars.update(self.get_all_inherited_vars(impl))

        # Match: parameterless methods with 1 return value whose name is a state variable
        property_names: Set[str] = set()
        for method in iface_methods:
            if not method['params'] and len(method['returns']) == 1:
                if method['name'] in implementor_vars:
                    property_names.add(method['name'])

        return property_names

    def build_qualified_name_cache(self, current_file_type: str = '') -> Dict[str, str]:
        """
        Build a cached lookup dictionary for qualified names.

        This optimization avoids repeated set lookups in get_qualified_name().
        """
        cache: Dict[str, str] = {}

        if current_file_type != 'Structs':
            for name in self.structs:
                if name not in self.struct_paths:
                    cache[name] = f'Structs.{name}'

        if current_file_type != 'Enums':
            for name in self.enums:
                cache[name] = f'Enums.{name}'

        if current_file_type != 'Constants':
            for name in self.constants:
                cache[name] = f'Constants.{name}'

        return cache
