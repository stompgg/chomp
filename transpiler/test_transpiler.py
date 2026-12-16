#!/usr/bin/env python3
"""
Unit tests for the sol2ts transpiler.

Run with: python3 -m pytest transpiler/test_transpiler.py
   or: cd .. && python3 transpiler/test_transpiler.py
"""

import sys
import os
# Add parent directory to path for proper imports - MUST be before other imports
# to avoid conflict with local 'types' package and Python's built-in 'types' module
sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path
from transpiler.codegen.yul import YulTranspiler
from transpiler.lexer import Lexer
from transpiler.parser import Parser
from transpiler.codegen import TypeScriptCodeGenerator
from transpiler.type_system import TypeRegistry


class TestAbiEncodeFunctionReturnTypes(unittest.TestCase):
    """Test that abi.encode correctly infers types from function return values."""


    def test_abi_encode_with_address_returning_function(self):
        """Test that abi.encode with an address-returning function uses address type."""
        source = '''
        contract TestContract {
            function getOwner() public pure returns (address) {
                return address(0);
            }

            function getKey() internal view returns (bytes32) {
                return keccak256(abi.encode(getOwner()));
            }
        }
        '''

        lexer = Lexer(source)
        tokens = lexer.tokenize()
        parser = Parser(tokens)
        ast = parser.parse()

        generator = TypeScriptCodeGenerator()
        output = generator.generate(ast)

        # The output should contain {type: 'address'} for the getOwner() call
        self.assertIn("{type: 'address'}", output,
            "abi.encode should use address type for function returning address")

    def test_abi_encode_mixed_types(self):
        """Test that abi.encode correctly infers types for mixed arguments."""
        source = '''
        contract TestContract {
            function name() public pure returns (string memory) {
                return "Test";
            }

            function getKey(uint256 playerIndex, uint256 monIndex) internal view returns (bytes32) {
                return keccak256(abi.encode(playerIndex, monIndex, name()));
            }
        }
        '''

        lexer = Lexer(source)
        tokens = lexer.tokenize()
        parser = Parser(tokens)
        ast = parser.parse()

        generator = TypeScriptCodeGenerator()
        output = generator.generate(ast)

        # The output should have uint256 for the first two args and string for name()
        self.assertIn("{type: 'uint256'}", output)
        self.assertIn("{type: 'string'}", output)
        # Check the specific pattern
        self.assertIn("[{type: 'uint256'}, {type: 'uint256'}, {type: 'string'}]", output,
            "abi.encode should correctly order types: uint256, uint256, string")


class TestAbiEncodeBasicTypes(unittest.TestCase):
    """Test that abi.encode correctly handles basic literal types."""

    def test_abi_encode_string_literal(self):
        """Test that abi.encode with a string literal uses string type."""
        source = '''
        contract TestContract {
            function getKey() internal view returns (bytes32) {
                return keccak256(abi.encode("hello"));
            }
        }
        '''

        lexer = Lexer(source)
        tokens = lexer.tokenize()
        parser = Parser(tokens)
        ast = parser.parse()

        generator = TypeScriptCodeGenerator()
        output = generator.generate(ast)

        self.assertIn("{type: 'string'}", output,
            "abi.encode should use string type for string literals")

    def test_abi_encode_number_literal(self):
        """Test that abi.encode with a number literal uses uint256 type."""
        source = '''
        contract TestContract {
            function getKey() internal view returns (bytes32) {
                return keccak256(abi.encode(42));
            }
        }
        '''

        lexer = Lexer(source)
        tokens = lexer.tokenize()
        parser = Parser(tokens)
        ast = parser.parse()

        generator = TypeScriptCodeGenerator()
        output = generator.generate(ast)

        self.assertIn("{type: 'uint256'}", output,
            "abi.encode should use uint256 type for number literals")

    def test_keccak_word_of_encode_is_value_memoized(self):
        """uint256(keccak256(abi.encode(...))) over elementary types skips the hex encoding."""
        source = '''
        contract TestContract {
            function mix(uint256 rng, uint256 slot) internal pure returns (uint256) {
                return uint256(keccak256(abi.encode(rng, slot, "TAG")));
            }
        }
        '''
        output = TypeScriptCodeGenerator().generate(Parser(Lexer(source).tokenize()).parse())
        self.assertIn("__keccakAbiWord('uint256,uint256,string', [rng, slot, \"TAG\"])", output)


class TestContractTypeImports(unittest.TestCase):
    """Test that contracts used as types generate proper imports."""

    def test_contract_type_in_state_variable_generates_import(self):
        """Test that contract types used in state variables generate imports."""
        source = '''
        contract OtherContract {
            function doSomething() public {}
        }

        contract TestContract {
            OtherContract immutable OTHER;

            constructor(OtherContract _other) {
                OTHER = _other;
            }
        }
        '''

        # First, build a type registry that knows about OtherContract
        registry = TypeRegistry()
        registry.discover_from_source(source)

        lexer = Lexer(source)
        tokens = lexer.tokenize()
        parser = Parser(tokens)
        ast = parser.parse()

        # Filter to just the TestContract for generation
        ast.contracts = [c for c in ast.contracts if c.name == 'TestContract']

        generator = TypeScriptCodeGenerator(registry)
        output = generator.generate(ast)

        # The output should import OtherContract
        self.assertIn("import { OtherContract }", output,
            "Contract types used in state variables should generate imports")


class TestYulTranspiler(unittest.TestCase):
    """Test the Yul/inline assembly transpiler."""

    def setUp(self):
        from transpiler.codegen.yul import YulTranspiler
        self.transpiler = YulTranspiler()

    def test_simple_sload_sstore(self):
        """Test basic storage read/write via .slot access."""
        yul_code = '''
            let slot := myVar.slot
            if sload(slot) {
                sstore(slot, 0)
            }
        '''
        result = self.transpiler.transpile(yul_code)
        # `.slot` of a storage struct passes the struct ref straight through — the runtime
        # accessors key object refs by their symbol-stored word.
        self.assertIn('const slot = myVar as any;', result)
        self.assertIn('_storageRead(myVar as any)', result)
        self.assertIn('_storageWrite(myVar as any', result)

    def test_unmodelable_calldata_assembly_flagged(self):
        """Raw calldata reads / calldata .offset have no faithful simulation, so
        the transpiler flags the block as unmodelable (the function generator then
        replaces the whole body with a throwing stub)."""
        # calldataload nested inside a discarded mstore — codegen no-ops the
        # mstore, so detection must come from the AST walk, not codegen traversal.
        self.transpiler.transpile('mstore(ptr, shl(104, calldataload(add(src, 0x20))))')
        self.assertTrue(self.transpiler.unmodelable)

        # calldata slice .offset pointer.
        self.transpiler.transpile('let src := entries.offset')
        self.assertTrue(self.transpiler.unmodelable)

    def test_modelable_assembly_not_flagged(self):
        """Benign assembly — including the array-resize mstore(arrayVar, lenVar)
        pattern other Engine functions rely on — must NOT be flagged."""
        self.transpiler.transpile('result.length := idx')  # parsed as assignment; never calldata
        self.assertFalse(self.transpiler.unmodelable)

        self.transpiler.transpile('mstore(result, idx)')  # array-resize mstore
        self.assertFalse(self.transpiler.unmodelable)

        self.transpiler.transpile('let slot := myVar.slot\nif sload(slot) { sstore(slot, 0) }')
        self.assertFalse(self.transpiler.unmodelable)

    # Exact translation of every value opcode. Distinct operands make operand order visible:
    # shl/shr/sar take (shift, value), sub/div/mod/lt/gt are order-sensitive, and the signed
    # family reads words as int256 and wraps results back to uint256.
    OPERATOR_TRANSLATIONS = {
        'add(a, b)': '(BigInt(a) + BigInt(b))',
        'sub(a, b)': '(BigInt(a) - BigInt(b))',
        'mul(a, b)': '(BigInt(a) * BigInt(b))',
        'exp(a, b)': '(BigInt(a) ** BigInt(b))',
        'div(a, b)': '((__d) => __d === 0n ? 0n : BigInt(a) / __d)(BigInt(b))',
        'div(a, 10)': '(BigInt(a) / 10n)',
        'mod(a, b)': '((__d) => __d === 0n ? 0n : BigInt(a) % __d)(BigInt(b))',
        'sdiv(a, b)': ('((__d) => __d === 0n ? 0n : BigInt.asUintN(256, BigInt.asIntN(256, BigInt(a)) / __d))'
                       '(BigInt.asIntN(256, BigInt(b)))'),
        'smod(a, b)': ('((__d) => __d === 0n ? 0n : BigInt.asUintN(256, BigInt.asIntN(256, BigInt(a)) % __d))'
                       '(BigInt.asIntN(256, BigInt(b)))'),
        'and(a, b)': '(BigInt(a) & BigInt(b))',
        'or(a, b)': '(BigInt(a) | BigInt(b))',
        'xor(a, b)': '(BigInt(a) ^ BigInt(b))',
        'not(a)': '(~BigInt(a))',
        'shl(a, b)': '(BigInt(b) << BigInt(a))',
        'shr(a, b)': '(BigInt(b) >> BigInt(a))',
        'sar(a, b)': 'BigInt.asUintN(256, BigInt.asIntN(256, BigInt(b)) >> BigInt(a))',
        'byte(a, b)': '((BigInt(b) >> (248n - BigInt(a) * 8n)) & 0xFFn)',
        'lt(a, b)': '(BigInt(a) < BigInt(b) ? 1n : 0n)',
        'gt(a, b)': '(BigInt(a) > BigInt(b) ? 1n : 0n)',
        'slt(a, b)': '(BigInt.asIntN(256, BigInt(a)) < BigInt.asIntN(256, BigInt(b)) ? 1n : 0n)',
        'sgt(a, b)': '(BigInt.asIntN(256, BigInt(a)) > BigInt.asIntN(256, BigInt(b)) ? 1n : 0n)',
        'eq(a, b)': '(BigInt(a) === BigInt(b) ? 1n : 0n)',
        'iszero(a)': '(BigInt(a) === 0n ? 1n : 0n)',
    }

    def test_operator_translation_exact(self):
        for yul, ts in self.OPERATOR_TRANSLATIONS.items():
            with self.subTest(yul=yul):
                self.assertEqual(YulTranspiler().transpile(f'let x := {yul}').strip(), f'let x = {ts};')

    @unittest.skipUnless(shutil.which('node'), 'node not installed')
    def test_operator_semantics_match_evm(self):
        """Evaluate every translation in node over edge-case words and compare with EVM semantics
        (mod 2^256: the TS port leaves add/sub/mul unwrapped, which a mask downstream recovers)."""
        M = 1 << 256
        def s(x):
            return x - M if x >> 255 else x
        def trunc_div(x, y):
            q = abs(x) // abs(y)
            return q if (x < 0) == (y < 0) else -q
        evm = {
            'add': lambda a, b: a + b, 'sub': lambda a, b: a - b, 'mul': lambda a, b: a * b,
            'div': lambda a, b: a // b if b else 0, 'mod': lambda a, b: a % b if b else 0,
            'sdiv': lambda a, b: trunc_div(s(a), s(b)) if b else 0,
            'smod': lambda a, b: (abs(s(a)) % abs(s(b))) * (-1 if s(a) < 0 else 1) if b else 0,
            'and': lambda a, b: a & b, 'or': lambda a, b: a | b, 'xor': lambda a, b: a ^ b,
            'lt': lambda a, b: int(a < b), 'gt': lambda a, b: int(a > b),
            'slt': lambda a, b: int(s(a) < s(b)), 'sgt': lambda a, b: int(s(a) > s(b)),
            'eq': lambda a, b: int(a == b),
            'shl': lambda a, b: b << a, 'shr': lambda a, b: b >> a, 'sar': lambda a, b: s(b) >> a,
            'byte': lambda a, b: (b >> (248 - 8 * a)) & 0xFF,
        }
        words = [0, 1, 7, (1 << 255) + 3, M - 1, M - 2, 1 << 200]
        shifts = [0, 1, 4, 64, 255]
        cases = []
        for op, ref in evm.items():
            lhs = shifts if op in ('shl', 'shr', 'sar') else ([0, 5, 31] if op == 'byte' else words)
            for a in lhs:
                for b in words:
                    cases.append((op, a, b, ref(a, b) % M))
        lines = []
        for i, (op, a, b, _) in enumerate(cases):
            expr = YulTranspiler().transpile(f'let x := {op}(a, b)').strip()[len('let x = '):-1]
            lines.append(f'{{ const a = {a}n, b = {b}n; out.push((BigInt.asUintN(256, {expr})).toString()); }}')
        script = 'const out = [];\n' + '\n'.join(lines) + '\nconsole.log(out.join(" "));'
        got = subprocess.run(['node'], input=script, capture_output=True, text=True, check=True).stdout.split()
        for (op, a, b, want), g in zip(cases, got):
            with self.subTest(op=op, a=a, b=b):
                self.assertEqual(int(g), want)

    def test_for_loop(self):
        """Test Yul for loop transpilation."""
        yul_code = '''
            for { let i := 0 } lt(i, 10) { i := add(i, 1) } {
                sstore(i, i)
            }
        '''
        result = self.transpiler.transpile(yul_code)
        self.assertIn('while (', result)
        self.assertIn('let i =', result)

    def test_switch_case(self):
        """Test Yul switch/case transpilation."""
        yul_code = '''
            switch x
            case 0 { sstore(0, 1) }
            case 1 { sstore(0, 2) }
            default { sstore(0, 3) }
        '''
        result = self.transpiler.transpile(yul_code)
        self.assertIn('if (', result)
        self.assertIn('else', result)

    def test_mstore_mload_noop(self):
        """Test that mstore/mload are no-ops for simulation."""
        yul_code = 'mstore(0x00, 42)'
        result = self.transpiler.transpile(yul_code)
        self.assertIn('no-op', result.lower() if 'no-op' in result else result)

    def test_hex_literals(self):
        """Test hex literal parsing and generation."""
        yul_code = 'let x := 0xff'
        result = self.transpiler.transpile(yul_code)
        self.assertIn('0xffn', result)

    def test_let_without_value(self):
        """Test let declaration without initial value."""
        yul_code = 'let x'
        result = self.transpiler.transpile(yul_code)
        self.assertIn('let x = 0n', result)


    def test_context_functions(self):
        """Test caller, callvalue, address transpilation."""
        yul_code = 'let sender := caller()'
        result = self.transpiler.transpile(yul_code)
        self.assertIn('_msgSender()', result)

    def test_revert_generates_throw(self):
        """Test that revert() generates throw."""
        yul_code = 'revert(0, 0)'
        result = self.transpiler.transpile(yul_code)
        self.assertIn('throw new Error', result)

    def test_break_continue(self):
        """Test break and continue statements."""
        yul_code = '''
            for { let i := 0 } lt(i, 10) { i := add(i, 1) } {
                if eq(i, 5) { break }
                if eq(i, 3) { continue }
            }
        '''
        result = self.transpiler.transpile(yul_code)
        self.assertIn('break;', result)
        self.assertIn('continue;', result)

    def test_known_constants_prefix(self):
        """Test that known constants get Constants. prefix."""
        transpiler_with_constants = type(self.transpiler)(known_constants={'MY_CONST'})
        yul_code = 'let x := MY_CONST'
        result = transpiler_with_constants.transpile(yul_code)
        self.assertIn('Constants.MY_CONST', result)


class TestWholeSlotAccess(unittest.TestCase):
    """Raw slot access must lower onto the modelled struct fields in both backends."""

    ROOT = Path(__file__).resolve().parents[1]

    def _resolver(self, seen):
        from transpiler.parser.ast_nodes import TypeName
        from transpiler.type_system.slots import SlotField, SlotLayout

        fields = (SlotField('p0', 0, 160), SlotField('flag', 160, 8), SlotField('delta', 168, 32))
        layouts = {
            0: SlotLayout(index=0, fields=(SlotField('p1', 0, 160),)),
            1: SlotLayout(index=1, fields=fields + (SlotField('rest', 200, 56),)),
        }
        types = {
            'p0': TypeName(name='address'),
            'p1': TypeName(name='address'),
            'flag': TypeName(name='uint8'),
            'delta': TypeName(name='int32'),
            'rest': TypeName(name='uint56'),
        }

        def resolve(name, index):
            seen.append((name, index))
            return (layouts[index], types) if index in layouts else None

        return resolve

    def test_ts_reads_offset_slot_from_fields(self):
        seen = []
        out = YulTranspiler().transpile('w := sload(add(b.slot, 1))', slot_resolver=self._resolver(seen))
        self.assertEqual(seen, [('b', 1)])
        self.assertIn('b.flag', out)
        self.assertNotIn('_storageRead', out)

    def test_ts_write_keeps_address_a_string(self):
        out = YulTranspiler().transpile('sstore(add(b.slot, 1), w)', slot_resolver=self._resolver([]))
        self.assertNotIn('Contract.at', out)
        self.assertIn('b.delta = BigInt.asIntN(32,', out)
        self.assertRegex(out, r"if \(BigInt\(b\.p0\) !== .*\) b\.p0 = '0x'")

    def test_ts_unknown_offset_is_not_modelled_as_fields(self):
        out = YulTranspiler().transpile('w := sload(add(b.slot, 9))', slot_resolver=self._resolver([]))
        self.assertIn('_storageRead', out)

    def test_generated_engines_have_no_unmodelled_assembly(self):
        from transpiler.config import TranspilerConfig

        with tempfile.TemporaryDirectory() as d:
            for target, out in (('rust', 'rs'), ('ts', 'ts')):
                cmd = [sys.executable, '-m', 'transpiler', 'src/', '-o', f'{d}/{out}']
                cmd += ['--target', 'rust'] if target == 'rust' else ['-d', 'src', '--emit-metadata']
                proc = subprocess.run(cmd, cwd=self.ROOT, capture_output=True, text=True)
                self.assertEqual(proc.returncode, 0, proc.stderr)
                self.assertNotRegex(proc.stdout + proc.stderr, r'(?m)^Error', target)
            rust = Path(d, 'rs/engine/src/Engine.rs').read_text()
            ts = Path(d, 'ts/Engine.ts').read_text()
            # Every source the config does not skip must come out as a .ts file.
            src, ts_root = self.ROOT / 'src', Path(d, 'ts')
            cfg = TranspilerConfig.load()
            expected = {str(p.relative_to(src).with_suffix('.ts')) for p in src.glob('**/*.sol')
                        if cfg.should_emit(str(p.relative_to(src)))}
            emitted = {str(p.relative_to(ts_root)) for p in ts_root.glob('**/*.ts')}
        self.assertEqual(expected - emitted, set())
        self.assertNotIn('unrecognized inline assembly', rust)
        self.assertNotIn('BigInt((battle as any))', ts)


class TestRustMappingReads(unittest.TestCase):
    """Rust mapping reads borrow the entry instead of cloning the whole value."""

    SRC = """
    pragma solidity ^0.8.0;
    struct Cfg { uint64 startTimestamp; uint8 mode; }
    contract Toy {
        mapping(bytes32 => Cfg) cfgs;
        mapping(bytes32 => mapping(uint64 => bytes32)) kv;
        function ts(bytes32 k) external view returns (uint64) { return cfgs[k].startTimestamp; }
        function val(bytes32 k, uint64 i) external view returns (bytes32) { return kv[k][i]; }
        function whole(bytes32 k) external view returns (Cfg memory) { return cfgs[k]; }
    }
    """

    def _rust(self):
        from transpiler.codegen_rs.generator import RustCodeGenerator
        from transpiler.codegen_rs.symbols import RustSymbols

        ast = Parser(Lexer(self.SRC).tokenize()).parse()
        symbols = RustSymbols.build({'Toy': ast})
        symbols.configure_world(['Toy'], {}, [], included_containers={'Toy'})
        symbols.compute_needs_world()
        return RustCodeGenerator(symbols, 'Toy').generate(ast)

    def test_field_read_borrows_the_entry(self):
        self.assertIn('world.Toy.cfgs.read(&(k), |__v| __v.startTimestamp.clone())', self._rust())

    def test_nested_mapping_read_borrows_the_inner_mapping(self):
        self.assertIn('world.Toy.kv.read(&(k), |__v| __v.get(&(i)))', self._rust())

    def test_whole_value_read_still_clones(self):
        self.assertIn('return world.Toy.cfgs.get(&(k));', self._rust())


class TestRustDeferredStorageSelector(unittest.TestCase):
    """A storage local bound in branches selects through stack closures, not boxed ones."""

    SRC = """
    pragma solidity ^0.8.0;
    struct Eff { address effect; bytes32 data; }
    contract Toy {
        mapping(uint256 => Eff) a;
        mapping(uint256 => Eff) b;
        function pick(bool c, uint256 k) external returns (bytes32) {
            Eff storage e;
            if (c) { e = a[k]; } else { e = b[k]; }
            e.data = bytes32(uint256(1));
            return e.data;
        }
    }
    """

    def _rust(self):
        from transpiler.codegen_rs.generator import RustCodeGenerator
        from transpiler.codegen_rs.symbols import RustSymbols

        ast = Parser(Lexer(self.SRC).tokenize()).parse()
        symbols = RustSymbols.build({'Toy': ast})
        symbols.configure_world(['Toy'], {}, [], included_containers={'Toy'})
        symbols.compute_needs_world()
        return RustCodeGenerator(symbols, 'Toy').generate(ast)

    def test_one_slot_per_assignment_declared_with_the_local(self):
        out = self._rust()
        self.assertIn("let e_sel0; let e_sel1; let mut e_sel: &dyn for<'w> Fn(&'w mut World) -> &'w mut Eff;", out)
        self.assertIn('e_sel0 = crate::world::sel(move |world: &mut World| &mut (*world.Toy.a.get_mut(&(__k', out)
        self.assertIn('e_sel = &e_sel1;', out)
        self.assertNotIn('Box::new', out)
        self.assertNotIn('selslots', out)


class TestRustStructClone(unittest.TestCase):
    """Non-Copy structs clone_from field by field so forks reuse destination storage."""

    SRC = """
    pragma solidity ^0.8.0;
    struct Small { uint64 a; bytes32 b; }
    struct Big { uint64 a; Small[2] lanes; mapping(uint256 => Small) m; }
    contract Toy {
        mapping(bytes32 => Big) bigs;
        function a(bytes32 k) external view returns (uint64) { return bigs[k].a; }
    }
    """

    def test_clone_from_is_field_wise_and_copy_structs_derive(self):
        from transpiler.codegen_rs.generator import RustCodeGenerator
        from transpiler.codegen_rs.symbols import RustSymbols

        ast = Parser(Lexer(self.SRC).tokenize()).parse()
        symbols = RustSymbols.build({'Toy': ast})
        symbols.configure_world(['Toy'], {}, [], included_containers={'Toy'})
        symbols.compute_needs_world()
        out = RustCodeGenerator(symbols, 'Toy').generate(ast)
        self.assertIn('#[derive(Clone, Copy, Debug, PartialEq)]\npub struct Small', out)
        self.assertIn('#[derive(Debug)]\npub struct Big', out)
        self.assertIn('impl Clone for Big {', out)
        self.assertIn('        self.lanes.clone_from(&src.lanes);\n        self.m.clone_from(&src.m);', out)


class TestRustKeccakOfEncode(unittest.TestCase):
    """`keccak256(abi.encode(...))` hashes the tokens directly instead of a heap-built encoding."""

    SRC = """
    pragma solidity ^0.8.0;
    contract Toy {
        function h(uint256 a, uint8 b) external pure returns (bytes32) { return keccak256(abi.encode(a, b)); }
        function p(uint256 a) external pure returns (bytes32) { return keccak256(abi.encodePacked(a)); }
    }
    """

    def test_encode_is_fused_and_packed_is_not(self):
        from transpiler.codegen_rs.generator import RustCodeGenerator
        from transpiler.codegen_rs.symbols import RustSymbols

        ast = Parser(Lexer(self.SRC).tokenize()).parse()
        symbols = RustSymbols.build({'Toy': ast})
        symbols.configure_world(['Toy'], {}, [], included_containers={'Toy'})
        symbols.compute_needs_world()
        out = RustCodeGenerator(symbols, 'Toy').generate(ast)
        self.assertIn('rt::keccak256_abi(&[rt::Token::Uint(a, 256), rt::Token::Uint(U256::from(b), 8)])', out)
        self.assertIn('rt::keccak256(&rt::abi_encode_packed(', out)


class TestYulTokenizer(unittest.TestCase):
    """Test the Yul tokenizer."""

    def test_tokenize_basic(self):
        from transpiler.codegen.yul import YulTokenizer
        tokenizer = YulTokenizer('let x := 42')
        tokens = tokenizer.tokenize()
        self.assertEqual(len(tokens), 4)
        self.assertEqual(tokens[0].value, 'let')
        self.assertEqual(tokens[0].type, 'keyword')
        self.assertEqual(tokens[1].value, 'x')
        self.assertEqual(tokens[1].type, 'identifier')
        self.assertEqual(tokens[2].value, ':=')
        self.assertEqual(tokens[2].type, 'symbol')
        self.assertEqual(tokens[3].value, '42')
        self.assertEqual(tokens[3].type, 'number')

    def test_tokenize_hex(self):
        from transpiler.codegen.yul import YulTokenizer
        tokenizer = YulTokenizer('0xFF')
        tokens = tokenizer.tokenize()
        self.assertEqual(tokens[0].type, 'hex')
        self.assertEqual(tokens[0].value, '0xFF')

    def test_tokenize_function_call(self):
        from transpiler.codegen.yul import YulTokenizer
        tokenizer = YulTokenizer('add(1, 2)')
        tokens = tokenizer.tokenize()
        self.assertEqual(len(tokens), 6)  # add ( 1 , 2 )
        self.assertEqual(tokens[0].value, 'add')
        self.assertEqual(tokens[0].type, 'identifier')

    def test_tokenize_dot_access(self):
        from transpiler.codegen.yul import YulTokenizer
        tokenizer = YulTokenizer('x.slot')
        tokens = tokenizer.tokenize()
        self.assertEqual(len(tokens), 3)  # x . slot
        self.assertEqual(tokens[1].value, '.')

    def test_tokenize_comments(self):
        from transpiler.codegen.yul import YulTokenizer
        tokenizer = YulTokenizer('let x := 1 // comment\nlet y := 2')
        tokens = tokenizer.tokenize()
        # Comments should be skipped: let x := 1 let y := 2
        self.assertEqual(tokens[0].value, 'let')
        self.assertEqual(tokens[4].value, 'let')  # tokens: let(0) x(1) :=(2) 1(3) let(4)

    def test_tokenize_hex_string(self):
        from transpiler.codegen.yul import YulTokenizer
        tokenizer = YulTokenizer('hex"3d_60_2d"')
        tokens = tokenizer.tokenize()
        self.assertEqual(len(tokens), 1)
        self.assertEqual(tokens[0].type, 'hex')
        self.assertIn('3d602d', tokens[0].value)


class TestYulParser(unittest.TestCase):
    """Test the Yul parser."""

    def test_parse_let_with_slot(self):
        from transpiler.codegen.yul import YulTokenizer, YulParser, YulLet, YulSlotAccess
        tokens = YulTokenizer('let slot := myVar.slot').tokenize()
        ast = YulParser(tokens).parse()
        self.assertEqual(len(ast.statements), 1)
        self.assertIsInstance(ast.statements[0], YulLet)
        self.assertEqual(ast.statements[0].name, 'slot')
        self.assertIsInstance(ast.statements[0].value, YulSlotAccess)

    def test_parse_nested_calls(self):
        from transpiler.codegen.yul import YulTokenizer, YulParser, YulLet, YulFunctionCall
        tokens = YulTokenizer('let x := add(mul(1, 2), 3)').tokenize()
        ast = YulParser(tokens).parse()
        self.assertEqual(len(ast.statements), 1)
        let_stmt = ast.statements[0]
        self.assertIsInstance(let_stmt, YulLet)
        call = let_stmt.value
        self.assertIsInstance(call, YulFunctionCall)
        self.assertEqual(call.name, 'add')
        self.assertEqual(len(call.arguments), 2)
        self.assertIsInstance(call.arguments[0], YulFunctionCall)
        self.assertEqual(call.arguments[0].name, 'mul')

    def test_parse_if(self):
        from transpiler.codegen.yul import YulTokenizer, YulParser, YulIf
        tokens = YulTokenizer('if iszero(x) { sstore(0, 1) }').tokenize()
        ast = YulParser(tokens).parse()
        self.assertEqual(len(ast.statements), 1)
        self.assertIsInstance(ast.statements[0], YulIf)

    def test_parse_for(self):
        from transpiler.codegen.yul import YulTokenizer, YulParser, YulFor
        tokens = YulTokenizer('for { let i := 0 } lt(i, 10) { i := add(i, 1) } { }').tokenize()
        ast = YulParser(tokens).parse()
        self.assertEqual(len(ast.statements), 1)
        self.assertIsInstance(ast.statements[0], YulFor)

    def test_parse_switch(self):
        from transpiler.codegen.yul import YulTokenizer, YulParser, YulSwitch
        tokens = YulTokenizer('switch x case 0 { } case 1 { } default { }').tokenize()
        ast = YulParser(tokens).parse()
        self.assertEqual(len(ast.statements), 1)
        switch = ast.statements[0]
        self.assertIsInstance(switch, YulSwitch)
        self.assertEqual(len(switch.cases), 3)


class TestInterfaceTypeGeneration(unittest.TestCase):
    """Test that Solidity interfaces generate TypeScript interfaces with method signatures."""

    def test_interface_type_not_any(self):
        """Test that interface types don't collapse to 'any'."""
        source = '''
        interface IToken {
            function transfer(address to, uint256 amount) external returns (bool);
        }

        contract Wallet {
            IToken token;

            function doTransfer(address to, uint256 amount) public {
                token.transfer(to, amount);
            }
        }
        '''

        registry = TypeRegistry()
        registry.discover_from_source(source)

        lexer = Lexer(source)
        tokens = lexer.tokenize()
        parser = Parser(tokens)
        ast = parser.parse()

        ast.contracts = [c for c in ast.contracts if c.name == 'Wallet']

        generator = TypeScriptCodeGenerator(registry)
        output = generator.generate(ast)

        # Interface type should NOT be 'any'
        self.assertNotIn(': any', output,
            "Interface types should not collapse to 'any'")
        # Should reference the actual interface name
        self.assertIn('IToken', output)


class TestMappingDetection(unittest.TestCase):
    """Test that mapping detection uses type information instead of name heuristics."""

    def test_mapping_type_detected_from_registry(self):
        """Test mapping detection from type registry."""
        source = '''
        contract TestContract {
            mapping(address => uint256) public balances;

            function getBalance(address user) public view returns (uint256) {
                return balances[user];
            }
        }
        '''

        registry = TypeRegistry()
        registry.discover_from_source(source)

        lexer = Lexer(source)
        tokens = lexer.tokenize()
        parser = Parser(tokens)
        ast = parser.parse()

        generator = TypeScriptCodeGenerator(registry)
        output = generator.generate(ast)

        # Should compile without errors and handle mapping access
        self.assertIn('balances[', output)


class TestDiagnostics(unittest.TestCase):
    """Test the diagnostics/warning system."""


    def test_ast_diagnostics_visitor_collects_modifier_warnings(self):
        from transpiler.codegen.diagnostics import TranspilerDiagnostics, emit_ast_diagnostics

        source = '''
        contract TestContract {
            modifier onlyOwner() { _; }

            function guarded() public onlyOwner {
            }
        }
        '''

        lexer = Lexer(source)
        tokens = lexer.tokenize()
        parser = Parser(tokens)
        ast = parser.parse()

        diag = TranspilerDiagnostics()
        emit_ast_diagnostics(ast, diag, 'TestContract.sol')

        self.assertEqual(len(diag.warnings), 2)
        self.assertTrue(all(w.code == 'W001' for w in diag.warnings))


class TestAstVisitor(unittest.TestCase):
    """Test generic AST visitor traversal."""

    def test_visitor_reaches_nested_statements_and_expressions(self):
        from transpiler.parser.visitor import ASTVisitor
        from transpiler.parser.ast_nodes import BinaryOperation, FunctionCall, Identifier

        source = '''
        contract TestContract {
            function run(uint256 x) public {
                if (x > 0) {
                    ping(x + 1);
                }
            }
        }
        '''

        lexer = Lexer(source)
        tokens = lexer.tokenize()
        parser = Parser(tokens)
        ast = parser.parse()

        class RecordingVisitor(ASTVisitor):
            def __init__(self):
                self.binary_ops = []
                self.calls = []

            def visit_BinaryOperation(self, node: BinaryOperation):
                self.binary_ops.append(node.operator)
                return self.generic_visit(node)

            def visit_FunctionCall(self, node: FunctionCall):
                if isinstance(node.function, Identifier):
                    self.calls.append(node.function.name)
                return self.generic_visit(node)

        visitor = RecordingVisitor()
        visitor.visit(ast)

        self.assertIn('>', visitor.binary_ops)
        self.assertIn('+', visitor.binary_ops)
        self.assertIn('ping', visitor.calls)


class TestTranspilerConfig(unittest.TestCase):
    """Test the shared transpiler-config loader."""

    def test_config_loader_normalizes_runtime_and_dependency_fields(self):
        from transpiler.config import TranspilerConfig

        cfg = TranspilerConfig.from_dict({
            'runtimeReplacements': [{
                'source': 'lib\\Ownable.sol',
                'exports': ['Ownable'],
                'interface': {
                    'class': 'Ownable',
                    'methods': [{'name': 'owner'}],
                    'mixin': 'mixin code',
                },
            }],
            'skipFiles': ['test\\Fixture.sol'],
            'skipDirs': ['script\\deploy'],
            'dependencyOverrides': {'UsesFoo': {'_foo': 'Foo'}},
            'interfaceAliases': {'IFoo': 'Foo'},
        })

        self.assertTrue(cfg.runtime_replacement_for('src/lib/Ownable.sol'))
        self.assertTrue(cfg.should_skip_file('test/Fixture.sol'))
        self.assertTrue(cfg.should_skip_dir('script/deploy/Deploy.sol'))
        self.assertEqual(cfg.dependency_overrides['UsesFoo']['_foo'], 'Foo')
        self.assertEqual(cfg.interface_aliases['IFoo'], 'Foo')
        self.assertIn('Ownable', cfg.runtime_replacement_classes)
        self.assertEqual(cfg.runtime_replacement_methods['Ownable'], {'owner'})
        self.assertEqual(cfg.runtime_replacement_mixins['Ownable'], 'mixin code')

    def test_merge_config_preserves_existing_conflicts_and_adds_new_entries(self):
        from transpiler.config import merge_config_updates

        merged = merge_config_updates(
            {
                'skipFiles': ['legacy\\A.sol'],
                'interfaceAliases': {'IFoo': 'Foo'},
                'dependencyOverrides': {'UsesFoo': {'_foo': 'OldFoo'}},
                'runtimeReplacements': [{
                    'source': 'legacy\\Replacement.sol',
                    'exports': ['OldReplacement'],
                }],
            },
            skip_files=['new\\B.sol', 'legacy/A.sol'],
            interface_aliases={'IFoo': 'NewFoo', 'IBar': 'Bar'},
            dependency_overrides={
                'UsesFoo': {'_foo': 'NewFoo', '_bar': 'Bar'},
                'UsesBaz': {'_baz': ['Baz']},
            },
            runtime_replacements=[
                {'source': 'legacy/Replacement.sol', 'exports': ['Duplicate']},
                {'source': 'new/Replacement.sol', 'exports': ['NewReplacement']},
            ],
        )

        self.assertEqual(merged['skipFiles'], ['legacy/A.sol', 'new/B.sol'])
        self.assertEqual(merged['interfaceAliases']['IFoo'], 'Foo')
        self.assertEqual(merged['interfaceAliases']['IBar'], 'Bar')
        self.assertEqual(merged['dependencyOverrides']['UsesFoo']['_foo'], 'OldFoo')
        self.assertEqual(merged['dependencyOverrides']['UsesFoo']['_bar'], 'Bar')
        self.assertEqual(merged['dependencyOverrides']['UsesBaz']['_baz'], ['Baz'])
        self.assertEqual(len(merged['runtimeReplacements']), 2)
        self.assertEqual(
            merged['runtimeReplacements'][1]['source'],
            'new/Replacement.sol',
        )

    def test_dependency_resolver_uses_shared_config_loader(self):
        import tempfile
        from pathlib import Path
        from transpiler.dependency_resolver import DependencyResolver

        with tempfile.TemporaryDirectory() as td:
            path = Path(td) / 'transpiler-config.json'
            path.write_text('''{
              "dependencyOverrides": {"UsesFoo": {"_foo": "Foo"}},
              "interfaceAliases": {"IBar": "Bar"}
            }''')

            resolver = DependencyResolver(
                overrides_path=str(path),
                known_classes={'Foo', 'Bar'},
            )

        self.assertEqual(resolver.overrides['UsesFoo']['_foo'], 'Foo')
        self.assertEqual(resolver.interface_aliases['IBar'], 'Bar')

    def test_transpiler_uses_override_config_for_skip_files(self):
        import tempfile
        from pathlib import Path
        from transpiler.sol2ts import SolidityToTypeScriptTranspiler

        with tempfile.TemporaryDirectory() as td:
            tree = Path(td)
            (tree / 'A.sol').write_text('contract A { function a() public {} }')
            (tree / 'B.sol').write_text('contract B { function b() public {} }')
            config_path = tree / 'transpiler-config.json'
            config_path.write_text('{"skipFiles": ["B.sol"]}')

            transpiler = SolidityToTypeScriptTranspiler(
                source_dir=str(tree),
                output_dir=str(tree / 'out'),
                discovery_dirs=[str(tree)],
                overrides_path=str(config_path),
            )
            results = transpiler.transpile_directory()

        self.assertEqual(len(results), 1)
        self.assertTrue(any(path.endswith('A.ts') for path in results))
        self.assertFalse(any(path.endswith('B.ts') for path in results))

    def test_runtime_replacement_wins_over_skip_file_and_avoids_parse(self):
        import tempfile
        from pathlib import Path
        from transpiler.sol2ts import SolidityToTypeScriptTranspiler

        with tempfile.TemporaryDirectory() as td:
            tree = Path(td)
            (tree / 'Replaced.sol').write_text('contract Replaced {')
            config_path = tree / 'transpiler-config.json'
            config_path.write_text('''{
              "runtimeReplacements": [{
                "source": "Replaced.sol",
                "runtimeModule": "../runtime-replacements",
                "exports": ["Replaced"],
                "reason": "test replacement"
              }],
              "skipFiles": ["Replaced.sol"]
            }''')

            transpiler = SolidityToTypeScriptTranspiler(
                source_dir=str(tree),
                output_dir=str(tree / 'out'),
                overrides_path=str(config_path),
            )
            results = transpiler.transpile_directory()

        self.assertEqual(len(results), 1)
        output = next(iter(results.values()))
        self.assertIn("export { Replaced } from '../runtime-replacements';", output)


class TestPackaging(unittest.TestCase):
    """The setuptools package list is explicit, so a new subpackage must be added by hand."""

    def test_every_python_package_is_listed(self):
        import tomllib
        root = Path(__file__).parent
        with open(root / 'pyproject.toml', 'rb') as f:
            listed = set(tomllib.load(f)['tool']['setuptools']['packages'])
        on_disk = {
            '.'.join(('transpiler',) + init.parent.relative_to(root).parts)
            for init in root.rglob('__init__.py')
            if not {'rs-output', 'ts-output', 'node_modules', '__pycache__'} & set(init.parts)
        }
        self.assertEqual(on_disk - listed, set(), 'subpackages missing from pyproject packages')


class TestStructDefaultValues(unittest.TestCase):
    """Test struct default value generation."""

    def test_struct_generates_factory(self):
        """Test that structs generate createDefault factory functions."""
        source = '''
        struct MyStruct {
            uint256 value;
            address owner;
            bool active;
        }
        '''

        lexer = Lexer(source)
        tokens = lexer.tokenize()
        parser = Parser(tokens)
        ast = parser.parse()

        generator = TypeScriptCodeGenerator()
        output = generator.generate(ast)

        self.assertIn('export interface MyStruct', output)
        self.assertIn('createDefaultMyStruct', output)
        self.assertIn('value:', output)
        self.assertIn('owner:', output)
        self.assertIn('active:', output)


class TestTypeRegistryInterfaceMethods(unittest.TestCase):
    """Test that the type registry correctly tracks interface method signatures."""

    def test_interface_methods_tracked(self):
        """Test that interface method signatures are recorded in the registry."""
        source = '''
        interface IFoo {
            function bar(uint256 x) external returns (uint256);
            function baz(address a, bool b) external returns (bool);
        }
        '''

        registry = TypeRegistry()
        registry.discover_from_source(source)

        self.assertIn('IFoo', registry.interfaces)
        self.assertIn('IFoo', registry.interface_methods)

        methods = registry.interface_methods['IFoo']
        self.assertEqual(len(methods), 2)

        bar = next(m for m in methods if m['name'] == 'bar')
        self.assertEqual(bar['params'], [('x', 'uint256')])
        self.assertEqual(bar['returns'], ['uint256'])

        baz = next(m for m in methods if m['name'] == 'baz')
        self.assertEqual(baz['params'], [('a', 'address'), ('b', 'bool')])
        self.assertEqual(baz['returns'], ['bool'])


class TestOperatorPrecedence(unittest.TestCase):
    """Test that operator precedence is correctly maintained in transpiled output."""


    def test_ternary_operation(self):
        """Test ternary operator transpilation."""
        source = '''
        contract TestContract {
            function maxVal(uint256 a, uint256 b) public pure returns (uint256) {
                return a > b ? a : b;
            }
        }
        '''

        lexer = Lexer(source)
        tokens = lexer.tokenize()
        parser = Parser(tokens)
        ast = parser.parse()

        generator = TypeScriptCodeGenerator()
        output = generator.generate(ast)

        self.assertIn('?', output)
        self.assertIn(':', output)


class TestTypeCastGeneration(unittest.TestCase):
    """Test that type casts generate correct TypeScript."""

    def test_uint256_cast(self):
        """Test uint256 type cast."""
        source = '''
        contract TestContract {
            function cast(int256 x) public pure returns (uint256) {
                return uint256(x);
            }
        }
        '''

        lexer = Lexer(source)
        tokens = lexer.tokenize()
        parser = Parser(tokens)
        ast = parser.parse()

        generator = TypeScriptCodeGenerator()
        output = generator.generate(ast)

        # Solidity reinterprets the 256-bit word: a negative int256 becomes a value >= 2^255.
        # The operand is already a bigint, so the wrap is the only code emitted.
        self.assertIn('return BigInt.asUintN(256, x);', output)
        self.assertNotIn('BigInt(x)', output)

    def _generate(self, source):
        return TypeScriptCodeGenerator().generate(Parser(Lexer(source).tokenize()).parse())

    def test_unsized_uint_of_signed_wraps(self):
        """`uint` is uint256, so uint(int256) wraps exactly like uint256(int256)."""
        output = self._generate('''
        contract TestContract {
            function cast(int256 x) public pure returns (uint) {
                return uint(x);
            }
        }
        ''')
        self.assertIn('return BigInt.asUintN(256, x);', output)

    def test_int256_of_unsigned_wraps(self):
        """int256(uint256) reinterprets the word: values >= 2^255 come out negative."""
        output = self._generate('''
        contract TestContract {
            function cast(uint256 x) public pure returns (int256) {
                return int256(x);
            }
        }
        ''')
        self.assertIn('return BigInt.asIntN(256, x);', output)

    def test_same_signedness_256_cast_elides(self):
        """Widening within one signedness is value-preserving: no wrap is emitted."""
        output = self._generate('''
        contract TestContract {
            function u(uint128 x) public pure returns (uint256) {
                return uint256(x);
            }
            function i(int128 x) public pure returns (int256) {
                return int256(x);
            }
        }
        ''')
        self.assertNotIn('asUintN(256', output)
        self.assertNotIn('asIntN(256', output)

    def test_bytes32_bitwise_inside_uint_cast(self):
        """bytesN values are hex strings in TS, so a bitwise op over them must run on bigints."""
        output = self._generate('''
        contract TestContract {
            function diff(bytes32 a, bytes32 b) public pure returns (uint256) {
                return uint256(a ^ b);
            }
            function both(bytes32 a, bytes32 b) public pure returns (uint256) {
                return uint256(a & b);
            }
            function either(bytes32 a, bytes32 b) public pure returns (uint256) {
                return uint256(a | b);
            }
        }
        ''')
        self.assertIn('(BigInt(a) ^ BigInt(b))', output)
        self.assertIn('(BigInt(a) & BigInt(b))', output)
        self.assertIn('(BigInt(a) | BigInt(b))', output)
        self.assertNotIn('a ^ b', output)

    def test_bytes32_bitwise_over_locals(self):
        """Local declarations carry the bytesN type too, not only parameters."""
        output = self._generate('''
        contract TestContract {
            mapping(uint256 => bytes32) words;
            function changed(uint256 i, bytes32 next) public view returns (uint256) {
                bytes32 w = words[i];
                bytes32 merged = next;
                return uint256(w ^ merged);
            }
        }
        ''')
        self.assertIn('(BigInt(w) ^ BigInt(merged))', output)

    def test_uint_bitwise_inside_uint_cast_is_untouched(self):
        """Integer operands are already bigints and must not be re-wrapped."""
        output = self._generate('''
        contract TestContract {
            function diff(uint256 a, uint256 b) public pure returns (uint256) {
                return uint256(a ^ b);
            }
        }
        ''')
        self.assertIn('a ^ b', output)
        self.assertNotIn('BigInt(a)', output)

    def test_address_cast(self):
        """Test address type cast."""
        source = '''
        contract TestContract {
            function getAddr(uint256 x) public pure returns (address) {
                return address(uint160(x));
            }
        }
        '''

        lexer = Lexer(source)
        tokens = lexer.tokenize()
        parser = Parser(tokens)
        ast = parser.parse()

        generator = TypeScriptCodeGenerator()
        output = generator.generate(ast)

        # Should produce something for the address cast
        self.assertIn('getAddr', output)


class TestLowLevelCallDetection(unittest.TestCase):
    """ETH transfers on an address are no-ops in the simulation; a same-named method on a
    contract or interface is an ordinary call and must be emitted."""

    def _generate(self, source):
        return TypeScriptCodeGenerator().generate(Parser(Lexer(source).tokenize()).parse())

    def test_interface_method_named_transfer_is_called(self):
        output = self._generate('''
        interface IToken {
            function transfer(address to, uint256 amount) external returns (bool);
        }
        contract TestContract {
            IToken token;
            function pay(address to) public returns (bool) {
                return token.transfer(to, 5);
            }
        }
        ''')
        self.assertNotIn('[true, "0x"]', output)
        self.assertIn('.transfer(to, 5n)', output)

    def test_eth_transfer_on_address_is_stubbed(self):
        output = self._generate('''
        contract TestContract {
            function pay(address to) public {
                payable(to).transfer(1);
            }
            function refund() public {
                payable(msg.sender).transfer(1);
            }
        }
        ''')
        self.assertEqual(output.count('[true, "0x"]'), 2)
        self.assertNotIn('.transfer(', output)


class TestDeleteGeneration(unittest.TestCase):
    """Test Solidity delete semantics in generated TypeScript."""

    def test_delete_array_element_zero_writes(self):
        source = '''
        contract TestContract {
            uint256[] values;

            function clear(uint256 index) public {
                delete values[index];
            }
        }
        '''

        lexer = Lexer(source)
        tokens = lexer.tokenize()
        parser = Parser(tokens)
        ast = parser.parse()

        generator = TypeScriptCodeGenerator()
        output = generator.generate(ast)

        self.assertIn('this.values[Number(index)] = 0n;', output)
        self.assertNotIn('delete this.values', output)

    def test_delete_state_variable_zero_writes(self):
        source = '''
        contract TestContract {
            bool enabled;

            function clear() public {
                delete enabled;
            }
        }
        '''

        lexer = Lexer(source)
        tokens = lexer.tokenize()
        parser = Parser(tokens)
        ast = parser.parse()

        generator = TypeScriptCodeGenerator()
        output = generator.generate(ast)

        self.assertIn('this.enabled = false;', output)
        self.assertNotIn('delete this.enabled', output)


class TestTranspileDirectoryCaching(unittest.TestCase):
    """Test that directory transpilation reuses parsed ASTs after discovery."""

    def test_directory_transpile_parses_each_file_once(self):
        import tempfile
        from pathlib import Path
        from unittest.mock import patch
        from transpiler.sol2ts import SolidityToTypeScriptTranspiler, Parser as Sol2TsParser

        with tempfile.TemporaryDirectory() as td:
            tree = Path(td)
            (tree / 'A.sol').write_text('contract A { function a() public {} }')
            (tree / 'B.sol').write_text('contract B { function b() public {} }')

            parse_count = [0]
            original_parse = Sol2TsParser.parse

            def counted_parse(parser_self):
                parse_count[0] += 1
                return original_parse(parser_self)

            with patch.object(Sol2TsParser, 'parse', counted_parse):
                transpiler = SolidityToTypeScriptTranspiler(
                    source_dir=str(tree),
                    output_dir=str(tree / 'out'),
                    discovery_dirs=[str(tree)],
                )
                results = transpiler.transpile_directory()

        self.assertEqual(parse_count[0], 2)
        self.assertEqual(len(results), 2)

    def test_a_failing_file_fails_the_run(self):
        # Emission errors are reported per file, the rest is still written, and the
        # run exits nonzero.
        with tempfile.TemporaryDirectory() as td:
            tree = Path(td, 'src')
            tree.mkdir()
            (tree / 'A.sol').write_text('contract A { function a() public {} }')
            (tree / 'B.sol').write_text('contract B { function b( public {} }')
            proc = subprocess.run(
                [sys.executable, '-m', 'transpiler', str(tree), '-o', str(Path(td, 'out'))],
                cwd=Path(__file__).resolve().parents[1], capture_output=True, text=True)
            self.assertNotEqual(proc.returncode, 0)
            self.assertIn('Error transpiling', proc.stdout)
            self.assertIn('B.sol', proc.stderr)
            self.assertTrue(Path(td, 'out', 'A.ts').exists())


# =============================================================================
# extruder init — scan phase
# =============================================================================

class TestInitScan(unittest.TestCase):
    """Unit tests for `extruder init`'s file classification heuristics.

    These are the tests that let us change heuristics without regressing.
    Each case boils down to: "given this Solidity source, does the scan
    produce the expected verdict?"
    """

    def _classify(self, source: str, rel_path: str = 'Test.sol'):
        """Write a temp file with `source`, classify it, return the verdict."""
        import tempfile
        from pathlib import Path
        from transpiler.init import _classify_file
        with tempfile.NamedTemporaryFile(
            mode='w', suffix='.sol', delete=False
        ) as f:
            f.write(source)
            path = Path(f.name)
        try:
            verdict, _ast = _classify_file(path, rel_path)
            return verdict
        finally:
            path.unlink()

    def test_plain_contract_is_ok(self):
        source = '''
        contract Plain {
            uint256 x;
            function set(uint256 v) external { x = v; }
            function get() external view returns (uint256) { return x; }
        }
        '''
        v = self._classify(source)
        self.assertEqual(v.verdict, 'OK')

    def test_path_under_test_dir_is_skip(self):
        from transpiler.init import _classify_file
        from pathlib import Path
        import tempfile
        with tempfile.NamedTemporaryFile(
            mode='w', suffix='.sol', delete=False
        ) as f:
            f.write('contract X {}')
            path = Path(f.name)
        try:
            v, _ = _classify_file(path, 'test/Foo.sol')
            self.assertEqual(v.verdict, 'SKIP')
        finally:
            path.unlink()

    def test_foundry_t_sol_is_skip(self):
        from transpiler.init import _classify_file
        from pathlib import Path
        import tempfile
        with tempfile.NamedTemporaryFile(
            mode='w', suffix='.sol', delete=False
        ) as f:
            f.write('contract X {}')
            path = Path(f.name)
        try:
            v, _ = _classify_file(path, 'Foo.t.sol')
            self.assertEqual(v.verdict, 'SKIP')
        finally:
            path.unlink()

    def test_array_allocation_is_not_flagged(self):
        """`new bytes(n)` and `new uint[](n)` are memory allocation, not
        contract deployment — should NOT trip the REPLACE flag."""
        source = '''
        contract AllocsArrays {
            function alloc(uint256 n) external pure returns (bytes memory, uint256[] memory) {
                bytes memory b = new bytes(n);
                uint256[] memory arr = new uint256[](n);
                return (b, arr);
            }
        }
        '''
        v = self._classify(source)
        self.assertEqual(v.verdict, 'OK', f'reasons={v.reasons}')

    def test_contract_deployment_is_replace(self):
        """`new Foo()` actually deploys; we don't have a bytecode model."""
        source = '''
        contract Foo { constructor(uint256) {} }
        contract Factory {
            function make() external returns (Foo) { return new Foo(42); }
        }
        '''
        # Note: _classify walks both contracts; Factory has the new expression.
        v = self._classify(source)
        self.assertEqual(v.verdict, 'REPLACE')
        self.assertTrue(any('new Foo' in r for r in v.reasons))

    def test_ecrecover_call_is_replace(self):
        source = '''
        contract Verifies {
            function check(bytes32 h, uint8 v, bytes32 r, bytes32 s)
                external pure returns (address) {
                return ecrecover(h, v, r, s);
            }
        }
        '''
        v = self._classify(source)
        self.assertEqual(v.verdict, 'REPLACE')
        self.assertTrue(any('ecrecover' in r for r in v.reasons))

    def test_low_level_call_is_replace(self):
        source = '''
        contract Forwarder {
            function fwd(address target, bytes calldata data) external
                returns (bool, bytes memory) {
                return target.call(data);
            }
        }
        '''
        v = self._classify(source)
        self.assertEqual(v.verdict, 'REPLACE')
        self.assertTrue(any('.call()' in r for r in v.reasons))

    def test_yul_sload_sstore_alone_is_ok(self):
        """Magic-number slot constants + sload/sstore are now handled by the
        transpiler (bigint `_yulStorageKey` fix). No red flag expected."""
        source = '''
        contract UsesMagicSlot {
            uint256 private constant _OWNER_SLOT = 0xffffffffffffffffffffffffffffffffffffffffffffffffffffffff74873927;
            function setOwner(address newOwner) external {
                assembly {
                    sstore(_OWNER_SLOT, newOwner)
                }
            }
        }
        '''
        v = self._classify(source)
        self.assertEqual(v.verdict, 'OK', f'reasons={v.reasons}')

    def test_yul_keccak_for_slot_is_replace(self):
        """`sstore(keccak256(...), v)` collapses to slot 0 under the current
        no-memory-model scheme."""
        source = '''
        contract PerUserSlot {
            function set(uint256 v) external {
                assembly {
                    mstore(0x00, caller())
                    sstore(keccak256(0x00, 0x20), v)
                }
            }
        }
        '''
        v = self._classify(source)
        self.assertEqual(v.verdict, 'REPLACE')
        self.assertTrue(any('keccak256' in r for r in v.reasons))

    def test_precompile_staticcall_is_replace(self):
        """`staticcall(gas(), 1, ...)` is ecrecover via the precompile."""
        source = '''
        contract UsesPrecompile {
            function recover(bytes32 h) external view returns (address r) {
                assembly {
                    mstore(0x00, h)
                    let ok := staticcall(gas(), 1, 0x00, 0x20, 0x00, 0x20)
                    r := mload(0x00)
                }
            }
        }
        '''
        v = self._classify(source)
        self.assertEqual(v.verdict, 'REPLACE')
        self.assertTrue(any('precompile' in r for r in v.reasons))

    def test_interface_inference_single_impl(self):
        """Single implementer → IFACE_AUTO classification."""
        from transpiler.type_system import TypeRegistry
        from transpiler.init import _infer_interfaces, IFACE_AUTO
        src = '''
        interface IFoo { function bar() external; }
        contract FooImpl is IFoo { function bar() external {} }
        '''
        reg = TypeRegistry()
        reg.discover_from_source(src)
        mappings = _infer_interfaces(reg)
        m = next(m for m in mappings if m.interface_name == 'IFoo')
        self.assertEqual(m.classification, IFACE_AUTO)
        self.assertEqual(m.implementers, ['FooImpl'])

    def test_interface_inference_multi_impl_prompts(self):
        from transpiler.type_system import TypeRegistry
        from transpiler.init import _infer_interfaces, IFACE_PROMPT
        src = '''
        interface IFoo { function bar() external; }
        contract A is IFoo { function bar() external {} }
        contract B is IFoo { function bar() external {} }
        '''
        reg = TypeRegistry()
        reg.discover_from_source(src)
        mappings = _infer_interfaces(reg)
        m = next(m for m in mappings if m.interface_name == 'IFoo')
        self.assertEqual(m.classification, IFACE_PROMPT)
        self.assertEqual(sorted(m.implementers), ['A', 'B'])

    def test_interface_inference_many_impls_is_tag(self):
        from transpiler.type_system import TypeRegistry
        from transpiler.init import (
            _infer_interfaces, IFACE_TAG, TAG_INTERFACE_THRESHOLD,
        )
        # Build a source with TAG_INTERFACE_THRESHOLD implementers.
        n = TAG_INTERFACE_THRESHOLD
        src = 'interface IFoo { function bar() external; }\n'
        for i in range(n):
            src += f'contract C{i} is IFoo {{ function bar() external {{}} }}\n'
        reg = TypeRegistry()
        reg.discover_from_source(src)
        mappings = _infer_interfaces(reg)
        m = next(m for m in mappings if m.interface_name == 'IFoo')
        self.assertEqual(m.classification, IFACE_TAG)

    def test_dependency_resolver_dry_run_reports_ambiguous(self):
        """Constructor param whose interface has two implementers and no
        override should surface in unresolved_deps with both implementers as
        candidates."""
        import tempfile
        from pathlib import Path
        from transpiler.init import scan
        from transpiler.type_system import TypeRegistry

        src = '''
        interface IFoo { function bar() external; }
        contract FooA is IFoo { function bar() external {} }
        contract FooB is IFoo { function bar() external {} }
        contract UsesFoo {
            IFoo _foo;
            constructor(IFoo foo) { _foo = foo; }
        }
        '''
        with tempfile.TemporaryDirectory() as td:
            tree = Path(td)
            (tree / 'Sample.sol').write_text(src)
            reg = TypeRegistry()
            reg.discover_from_directory(str(tree))
            report = scan(tree, reg)

        deps = [d for d in report.unresolved_deps if d.contract_name == 'UsesFoo']
        self.assertEqual(len(deps), 1)
        d = deps[0]
        self.assertEqual(d.param_name, 'foo')
        self.assertEqual(d.type_name, 'IFoo')
        self.assertEqual(sorted(d.implementers), ['FooA', 'FooB'])

    def test_modifier_use_is_maybe_not_ok(self):
        """A contract whose functions apply modifiers transpiles fine but
        silently drops the access-control check — should surface as MAYBE."""
        source = '''
        contract HasModifier {
            address owner;
            modifier onlyOwner() { require(msg.sender == owner); _; }
            function setOwner(address newOwner) external onlyOwner {
                owner = newOwner;
            }
        }
        '''
        v = self._classify(source)
        self.assertEqual(v.verdict, 'MAYBE')
        self.assertTrue(any('W001' in r for r in v.reasons))

    def test_receive_function_is_maybe(self):
        source = '''
        contract AcceptsEth {
            receive() external payable {}
            function foo() external {}
        }
        '''
        v = self._classify(source)
        self.assertEqual(v.verdict, 'MAYBE')
        self.assertTrue(any('W003' in r for r in v.reasons))

    def test_build_plan_skips_matching_existing_alias(self):
        """If existing config already has the alias set to the same value
        the scan suggests, the plan should not re-add it."""
        import tempfile
        from pathlib import Path
        from transpiler.init import scan, build_plan
        from transpiler.type_system import TypeRegistry

        src = '''
        interface IFoo { function bar() external; }
        contract Foo is IFoo { function bar() external {} }
        '''
        with tempfile.TemporaryDirectory() as td:
            tree = Path(td)
            (tree / 'Sample.sol').write_text(src)
            reg = TypeRegistry()
            reg.discover_from_directory(str(tree))
            report = scan(tree, reg)
        existing = {'interfaceAliases': {'IFoo': 'Foo'}}
        plan = build_plan(report, yes_all=True, existing_config=existing)
        self.assertNotIn('IFoo', plan.interface_aliases,
            'matching existing alias should be a silent no-op')

    def test_build_plan_preserves_existing_alias_on_conflict_under_yes(self):
        """Under --yes, a conflicting existing alias wins silently — the
        plan should not schedule an overwrite."""
        import tempfile
        from pathlib import Path
        from transpiler.init import scan, build_plan
        from transpiler.type_system import TypeRegistry

        src = '''
        interface IFoo { function bar() external; }
        contract Foo is IFoo { function bar() external {} }
        '''
        with tempfile.TemporaryDirectory() as td:
            tree = Path(td)
            (tree / 'Sample.sol').write_text(src)
            reg = TypeRegistry()
            reg.discover_from_directory(str(tree))
            report = scan(tree, reg)
        existing = {'interfaceAliases': {'IFoo': 'SomethingElse'}}
        plan = build_plan(report, yes_all=True, existing_config=existing)
        # Plan should NOT contain IFoo — existing value wins. Apply then
        # merges and preserves the existing entry.
        self.assertNotIn('IFoo', plan.interface_aliases)

    def test_dependency_resolver_dry_run_skips_resolved(self):
        """Single-implementer interfaces are resolved via the `I`-prefix-strip
        fallback path and should NOT appear in unresolved_deps."""
        import tempfile
        from pathlib import Path
        from transpiler.init import scan
        from transpiler.type_system import TypeRegistry

        src = '''
        interface IFoo { function bar() external; }
        contract Foo is IFoo { function bar() external {} }
        contract UsesFoo {
            IFoo _foo;
            constructor(IFoo foo) { _foo = foo; }
        }
        '''
        with tempfile.TemporaryDirectory() as td:
            tree = Path(td)
            (tree / 'Sample.sol').write_text(src)
            reg = TypeRegistry()
            reg.discover_from_directory(str(tree))
            report = scan(tree, reg)

        deps = [d for d in report.unresolved_deps if d.contract_name == 'UsesFoo']
        self.assertEqual(len(deps), 0, f'expected auto-resolution, got {deps}')


class TestGasOptRegressions(unittest.TestCase):
    """Regressions for transpiler fixes shipped with the June 2026 engine gas-optimization pass."""

    def _generate(self, source: str) -> str:
        lexer = Lexer(source)
        tokens = lexer.tokenize()
        parser = Parser(tokens)
        ast = parser.parse()
        generator = TypeScriptCodeGenerator()
        return generator.generate(ast)

    def test_assembly_assign_token_rejoined(self):
        """':=' must survive assembly re-serialization as one token.

        The Solidity lexer emits ':' '=' separately; the parser must re-join them or the
        YulTokenizer (which only recognizes contiguous ':=') silently drops let-binding values
        and assignment RHSes — e.g. `let v := sload(slot)` degraded to a valueless `let v` plus
        a bare untranslated `sload(slot)` call in the generated TS.
        """
        source = """
        contract T {
            function f() public pure returns (uint256 r) {
                assembly {
                    let v := 5
                    if iszero(v) { v := 6 }
                    r := v
                }
            }
        }
        """
        lexer = Lexer(source)
        tokens = lexer.tokenize()
        parser = Parser(tokens)
        ast = parser.parse()
        asm = ast.contracts[0].functions[0].body.statements[0]
        self.assertIn(':=', asm.block.code)
        self.assertNotIn(': =', asm.block.code)

    def test_constant_sized_fixed_array_default_zero_fills(self):
        """uint256[CONST] struct fields must zero-fill like Solidity, not default to []."""
        source = """
        uint256 constant LANES = 3;

        struct Row {
            uint256[LANES] vals;
        }

        contract T {
            mapping(uint256 => Row) internal rows;
        }
        """
        # Mirror sol2ts's real wiring: the constant's literal value is recorded during the
        # registry discovery pass and resolved by the generator from there.
        ast = Parser(Lexer(source).tokenize()).parse()
        registry = TypeRegistry()
        registry.discover_from_ast(ast, 'Test.sol')
        output = TypeScriptCodeGenerator(registry).generate(ast)
        self.assertIn('new Array(3).fill(0n)', output)

    def test_fixed_array_of_structs_default_builds_distinct_elements(self):
        """S[N] struct fields need one object per element; fill() would alias a single one."""
        source = """
        struct Inner {
            uint256 v;
        }

        struct Row {
            Inner[4] items;
        }

        contract T {
            mapping(uint256 => Row) internal rows;
        }
        """
        ast = Parser(Lexer(source).tokenize()).parse()
        registry = TypeRegistry()
        registry.discover_from_ast(ast, 'Test.sol')
        output = TypeScriptCodeGenerator(registry).generate(ast)
        self.assertIn('Array.from({ length: 4 }, () => ', output)
        self.assertNotIn('new Array(4).fill(', output)

    def test_overload_merge_handles_self_delegating_shorter_overload(self):
        """A shorter overload whose body just delegates to the longer one must contribute the
        delegated expression as the merged optional parameter's default (not undefined)."""
        source = """
        contract T {
            function f(uint256 a) internal {
                f(a, a + 1);
            }

            function f(uint256 a, uint256 b) internal {
                a = b;
            }
        }
        """
        output = self._generate(source)
        self.assertIn('if (b === undefined)', output)
        self.assertIn('b = ', output)


class TestCalldataSlices(unittest.TestCase):
    """Calldata array slices (`arr[start:end]`), a Solidity >=0.6.0 feature.

    Regression: the postfix parser only modeled `arr[i]` and raised
    'Expected RBRACKET but got COLON' on the slice colon, which aborted type
    discovery for any file using slices (e.g. cpu/CPUMoveManager.sol).
    """

    def _gen(self, body: str) -> str:
        source = f'''
        contract T {{
            function f(bytes calldata data) external pure returns (bytes memory) {{
                {body}
            }}
        }}
        '''
        lexer = Lexer(source)
        tokens = lexer.tokenize()
        parser = Parser(tokens)
        ast = parser.parse()
        generator = TypeScriptCodeGenerator()
        return generator.generate(ast)

    def test_slice_parses_without_error(self):
        """The exact construct that crashed discovery must now parse and transpile."""
        out = self._gen('return data[off:off + 19];')
        self.assertIn('.slice(', out)

    def test_bounded_slice(self):
        out = self._gen('return data[2:5];')
        self.assertIn('data.slice(2n, 5n)', out)

    def test_open_ended_start(self):
        """`arr[start:]` -> slice(start)."""
        out = self._gen('return data[3:];')
        self.assertIn('data.slice(3n)', out)
        self.assertNotIn('slice(3n,', out)

    def test_open_ended_end(self):
        """`arr[:end]` -> slice(0, end)."""
        out = self._gen('return data[:4];')
        self.assertIn('data.slice(0, 4n)', out)

    def test_full_slice(self):
        """`arr[:]` -> slice(0)."""
        out = self._gen('return data[:];')
        self.assertIn('data.slice(0)', out)

    def test_plain_index_unaffected(self):
        """A regular subscript must still be IndexAccess, not a slice."""
        out = self._gen('return data[0:1];')  # sanity: slice path
        self.assertIn('.slice(', out)
        plain = self._gen('uint8 x = uint8(data[0]); return data;')
        self.assertIn('data[0]', plain)
        self.assertNotIn('data[0].slice', plain)


class TestNumberTyping(unittest.TestCase):
    """numeric.py: provably small integers run on JS numbers; everything else stays bigint."""

    STRUCTS = '''
        struct S { uint16 packed; int32 delta; uint256 wide; }
    '''

    def _gen(self, body: str, level: int = 3, bigint_methods=(), copy_methods=()) -> str:
        source = self.STRUCTS + 'contract C {\n' + body + '\n}'
        registry = TypeRegistry()
        registry.discover_from_source(source)
        ast = Parser(Lexer(source).tokenize()).parse()
        gen = TypeScriptCodeGenerator(registry, number_typing_level=level,
                                      bigint_methods=set(bigint_methods),
                                      copy_methods=set(copy_methods))
        return gen.generate(ast)

    def test_bounded_loop_counter_is_number(self):
        out = self._gen('''
            function f(uint256 m) public pure returns (uint256 acc) {
                for (uint256 s; s < 4;) { acc += m >> (s << 6); unchecked { ++s; } }
            }''', level=1)
        self.assertIn('for (let s: number = 0; s < 4; )', out)
        # The counter crosses into bigint arithmetic through the small-int table.
        self.assertIn('__BI[(s << 6)]', out)

    def test_unbounded_loop_counter_stays_bigint(self):
        out = self._gen('''
            function f(uint256 n) public pure returns (uint256 acc) {
                for (uint256 i; i < n; ++i) { acc += i; }
            }''', level=1)
        self.assertIn('let i: bigint = 0n', out)

    def test_level_one_leaves_other_locals_bigint(self):
        out = self._gen('''
            function f(uint256 x) public pure returns (uint256) {
                uint256 lane = x & 0xff;
                return lane + 1;
            }''', level=1)
        self.assertIn('let lane: bigint', out)

    def test_masked_local_is_number_and_returns_bigint(self):
        out = self._gen('''
            function f(uint256 x) public pure returns (uint256) {
                uint256 lane = (x >> 8) & 0xff;
                return lane + 1;
            }''', level=2)
        self.assertIn('let lane: number = Number((x >> 8n) & 0xffn);', out)
        # A public return stays bigint: the sum converts back at the boundary.
        self.assertIn('return __BI[(lane + 1)];', out)

    def test_checked_overflow_possible_stays_bigint(self):
        # uint8 + uint8 can exceed 255: Solidity reverts, so no number path may claim it.
        out = self._gen('''
            function f(uint256 x, uint256 y) public pure returns (uint8) {
                uint8 a = uint8(x);
                uint8 b = uint8(y);
                uint8 c = a + b;
                return c;
            }''', level=2)
        self.assertIn('let a: number', out)
        self.assertIn('let c: bigint', out)
        self.assertNotIn('(a + b)', out)

    def test_unchecked_wrap_possible_stays_bigint(self):
        out = self._gen('''
            function f(uint256 x) public pure returns (uint256 r) {
                uint256 lane = x & 0xff;
                unchecked { r = lane - 1; }
            }''', level=2)
        # lane - 1 can be -1, which wraps under `unchecked`: the subtraction stays bigint.
        self.assertIn('let r: bigint', out)
        self.assertIn('r = (__BI[lane] - 1n);', out)

    def test_division_by_possible_zero_stays_bigint(self):
        out = self._gen('''
            function f(uint256 x) public pure returns (uint256) {
                uint256 a = x & 0xff;
                uint256 b = (x >> 8) & 0xff;
                uint256 q = a / b;
                return q;
            }''', level=2)
        self.assertNotIn('Math.trunc(a / b)', out)
        nonzero = self._gen('''
            function f(uint256 x) public pure returns (uint256) {
                uint256 a = x & 0xff;
                uint256 q = a / 3;
                return q;
            }''', level=2)
        self.assertIn('Math.trunc(a / 3)', nonzero)

    def test_trusted_field_range_is_checked_on_conversion(self):
        out = self._gen('''
            S s;
            function f() public view returns (uint256) {
                uint256 p = s.packed;
                int256 d = s.delta;
                return p + uint256(d >= 0 ? d : -d);
            }''', level=2)
        self.assertIn('let p: number = __nchk(this.s.packed, 0, 65535);', out)
        self.assertIn('let d: number = __nchk(this.s.delta, -2147483648, 2147483647);', out)

    def test_wide_field_stays_bigint(self):
        out = self._gen('''
            S s;
            function f() public view returns (uint256) {
                uint256 w = s.wide;
                return w;
            }''', level=2)
        self.assertIn('let w: bigint', out)

    def test_storage_write_converts_back_to_bigint(self):
        out = self._gen('''
            S s;
            function f(uint256 x) public {
                uint256 lane = x & 0xffff;
                s.packed = uint16(lane);
            }''', level=2)
        self.assertIn('this.s.packed = (BigInt(lane));', out)

    def test_private_signature_specialized_from_call_sites(self):
        out = self._gen('''
            function _lane(uint256 w, uint256 slot) private pure returns (uint256) {
                return (w >> (slot << 3)) & 0xff;
            }
            function f(uint256 w) public pure returns (uint256 acc) {
                for (uint256 s; s < 4; ++s) { acc += _lane(w, s); }
            }''', level=3)
        self.assertIn('_lane(w: bigint, slot: number): number {', out)
        self.assertIn('this._lane(w, s)', out)

    def test_bigint_methods_keep_their_signature(self):
        out = self._gen('''
            function _lane(uint256 w, uint256 slot) private pure returns (uint256) {
                return (w >> (slot << 3)) & 0xff;
            }
            function f(uint256 w) public pure returns (uint256 acc) {
                for (uint256 s; s < 4; ++s) { acc += _lane(w, s); }
            }''', level=3, bigint_methods={'_lane'})
        self.assertIn('_lane(w: bigint, slot: bigint): bigint {', out)
        self.assertIn('this._lane(w, __BI[s])', out)

    COPY_SRC = '''
        function _lane(uint256 w, uint256 slot) internal pure returns (uint256) {
            return (w >> (slot << 3)) & 0xff;
        }
        function _side(uint256 w, uint256 slot) internal pure returns (uint256) {
            return _lane(w, slot >> 1);
        }
        function f(uint256 w) public pure returns (uint256 acc) {
            for (uint256 s; s < 4; ++s) { acc += _side(w, s); }
        }
        function g(uint256 w, uint256 slot) public pure returns (uint256) {
            return _side(w, slot);
        }'''

    def test_copy_serves_small_call_sites(self):
        out = self._gen(self.COPY_SRC, level=2, copy_methods={'_lane', '_side'})
        # Originals keep their bigint signatures for unproven callers.
        self.assertIn('_side(w: bigint, slot: bigint): bigint {', out)
        self.assertIn('_lane(w: bigint, slot: bigint): bigint {', out)
        self.assertIn('return this._side(w, slot);', out)
        # Proven-small call sites, including those inside copies, reach the copies.
        self.assertIn('_side__n(w: bigint, slot: number): number {', out)
        self.assertIn('_lane__n(w: bigint, slot: number): number {', out)
        self.assertIn('this._side__n(w, s)', out)
        self.assertIn('this._lane__n(w, (slot >> 1))', out)
        # Copies stay out of the public method list.
        methods = next(l for l in out.splitlines() if l.startswith('export const C_METHODS'))
        self.assertNotIn('__n', methods)

    def test_copy_omitted_without_small_call_sites(self):
        out = self._gen('''
            function _lane(uint256 w, uint256 slot) internal pure returns (uint256) {
                return (w >> (slot << 3)) & 0xff;
            }
            function g(uint256 w, uint256 slot) public pure returns (uint256) {
                return _lane(w, slot);
            }''', level=2, copy_methods={'_lane'})
        self.assertNotIn('__n', out)

    def test_virtual_methods_get_no_copy(self):
        out = self._gen('''
            function _lane(uint256 w, uint256 slot) internal pure virtual returns (uint256) {
                return (w >> (slot << 3)) & 0xff;
            }
            function f(uint256 w) public pure returns (uint256 acc) {
                for (uint256 s; s < 4; ++s) { acc += _lane(w, s); }
            }''', level=2, copy_methods={'_lane'})
        self.assertNotIn('__n', out)

    def test_public_signature_never_specialized(self):
        out = self._gen('''
            function g(uint256 slot) public pure returns (uint256) { return slot & 3; }
            function f() public pure returns (uint256) { return g(1); }
        ''', level=3)
        self.assertIn('g(slot: bigint): bigint {', out)

    def test_bit_test_with_unbounded_shift(self):
        out = self._gen('''
            function f(uint256 w, uint256 b) public pure returns (bool) {
                uint256 mask = w & 0xffff;
                uint256 bit = b & 0x3ff;
                return mask & (1 << bit) != 0;
            }''', level=2)
        self.assertIn('__bit(mask, bit) != 0', out)

    def test_constants_fold_to_literals(self):
        out = self._gen('''
            uint256 constant LANE_BITS = 8;
            uint256 constant MASK = (1 << LANE_BITS) - 1;
            function f(uint256 x) public pure returns (uint256) { return x & MASK; }
        ''', level=1)
        self.assertIn('return x & 255n;', out)

    def test_tuple_destructure_converts_mismatched_components(self):
        out = self._gen('''
            function _pair(uint256 w) private pure returns (uint256, uint256) {
                return (w & 0xff, w);
            }
            function f(uint256 w) public pure returns (uint256) {
                (uint256 lo, uint256 all) = _pair(w);
                all = all + w;
                return lo + all;
            }''', level=3)
        self.assertIn('_pair(w: bigint): [number, bigint]', out)
        self.assertIn('let [lo, all] = this._pair(w);', out)

    def test_assembly_locals_stay_bigint(self):
        out = self._gen('''
            function f(uint256 x) public pure returns (uint256) {
                uint256 lane = x & 0xff;
                assembly { lane := add(lane, 1) }
                return lane;
            }''', level=2)
        self.assertIn('let lane: bigint', out)

    def test_bytes32_word_conversions_are_memoized_helpers(self):
        out = self._gen('''
            function f(bytes32 data) public pure returns (bytes32) {
                uint256 w = uint256(data);
                return bytes32(w + 1);
            }''', level=0)
        self.assertIn('let w: bigint = __b2i(data);', out)
        self.assertIn('return __i2b(w + 1n);', out)

    def test_bytes32_of_widened_number_local(self):
        # bytes32(uint256(n)) with a number-typed n: the outer cast target is not an
        # integer type, which used to crash the range check and drop the whole file
        # (ZapStatus, InvokeTaboo, RiseFromTheGrave).
        out = self._gen('''
            function f(uint256 x) public pure returns (bytes32) {
                uint8 state = uint8(x & 0x3);
                return bytes32(uint256(state));
            }''', level=2)
        self.assertIn('let state: number', out)
        self.assertIn('return __i2b(__BI[state]);', out)

    def test_storage_struct_ref_evaluates_key_once(self):
        out = self._gen('''
            mapping(bytes32 => S) m;
            function k(bytes32 x) internal view returns (bytes32) { return x; }
            function f(bytes32 x) public { S storage s = m[k(x)]; s.wide = 1; }''', level=0)
        self.assertIn('let s: Structs.S = (this.m[this.k(x)] ??= Structs.createDefaultS());', out)
        self.assertEqual(out.count('this.k(x)'), 1)


if __name__ == '__main__':
    # Run tests with verbosity
    unittest.main(verbosity=2)
