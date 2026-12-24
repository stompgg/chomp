#!/usr/bin/env python3
"""
Unit tests for the sol2ts transpiler.

Run from the repo root with: python3 -m pytest transpiler/test_transpiler.py
                         or: python3 -m transpiler.test_transpiler
"""

import re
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
from transpiler.codegen_rs.generator import RustCodeGenerator
from transpiler.codegen_rs.symbols import RustSymbols
from transpiler.lexer import Lexer
from transpiler.parser import Parser
from transpiler.codegen import TypeScriptCodeGenerator
from transpiler.type_system import TypeRegistry


def _parse(source: str):
    """Parse Solidity source into a SourceUnit AST."""
    return Parser(Lexer(source).tokenize()).parse()


def _ts(source: str, registry=None, keep=None, **generator_kwargs) -> str:
    """Transpile `source` to TypeScript; `keep` restricts generation to the named contract."""
    ast = _parse(source)
    if keep is not None:
        ast.contracts = [c for c in ast.contracts if c.name == keep]
    return TypeScriptCodeGenerator(registry, **generator_kwargs).generate(ast)


def _rust(source: str, contract: str = 'Toy', **world) -> str:
    """Transpile the single-contract `source` to Rust; `world` goes to configure_world."""
    ast = _parse(source)
    symbols = RustSymbols.build({contract: ast})
    symbols.configure_world([contract], {}, [], included_containers={contract}, **world)
    symbols.compute_needs_world()
    return RustCodeGenerator(symbols, contract).generate(ast)

def _shape(literal):
    """Regex for generated code with its counter-numbered temporaries (`__co3`, `__sl1`) and Yul
    loop labels (`'yul2l`) left free, so a harmless renumbering doesn't fail a test."""
    rx = re.escape(literal)
    rx = re.sub(r"__([a-z]+)\d+", lambda m: "__" + m.group(1) + r"\d+", rx)
    rx = re.sub(r"'yul\d+([a-z])", lambda m: r"'yul\d+" + m.group(1), rx)
    return rx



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

        output = _ts(source)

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

        output = _ts(source)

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

        output = _ts(source)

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

        output = _ts(source)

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
        output = _ts(source)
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

        output = _ts(source, registry, keep='TestContract')

        # The output should import OtherContract
        self.assertIn("import { OtherContract }", output,
            "Contract types used in state variables should generate imports")


class TestYulTranspiler(unittest.TestCase):
    """Test the Yul/inline assembly transpiler."""

    def setUp(self):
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

    def test_unmodelable_code_reads_flagged(self):
        self.transpiler.transpile('extcodecopy(page, 0, offset, 32) value := mload(0)')
        self.assertTrue(self.transpiler.unmodelable)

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

    # Statement-level lowering: each snippet must produce every listed fragment.
    STATEMENTS = {
        'for { let i := 0 } lt(i, 10) { i := add(i, 1) } { sstore(i, i) }': ['while (', 'let i ='],
        'switch x case 0 { sstore(0, 1) } case 1 { sstore(0, 2) } default { sstore(0, 3) }': ['if (', 'else'],
        'mstore(0x00, 42)': ['no-op'],
        'let x := 0xff': ['0xffn'],
        'let x': ['let x = 0n'],
        'let sender := caller()': ['_msgSender()'],
        'revert(0, 0)': ['throw new Error'],
        'for { let i := 0 } lt(i, 10) { i := add(i, 1) } { if eq(i, 5) { break } if eq(i, 3) { continue } }':
            ['break;', 'continue;'],
    }

    def test_statement_lowering(self):
        for yul, needles in self.STATEMENTS.items():
            with self.subTest(yul=yul):
                out = YulTranspiler().transpile(yul)
                for needle in needles:
                    self.assertIn(needle, out)
        self.assertIn('Constants.MY_CONST', YulTranspiler(known_constants={'MY_CONST'}).transpile('let x := MY_CONST'))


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
            # Both backends carry the same deployed-move metadata table.
            rs_meta = {
                n: sum(int(x.strip()[:-3], 16) << (64 * i) for i, x in enumerate(limbs.split(',')))
                for n, limbs in re.findall(r'\("(\w+)", U256::from_limbs\(\[([^\]]+)\]\)\)',
                                           Path(d, 'rs/engine/src/world.rs').read_text())
            }
            ts_meta = {n: int(v, 16) for n, v in re.findall(
                r'(?m)^  (\w+): 0x([0-9a-f]+)n,$', Path(d, 'ts/deployedMoveMeta.ts').read_text())}
            self.assertTrue(rs_meta)
            self.assertEqual(ts_meta, rs_meta)
            # Every source the config does not skip must come out as a .ts file.
            src, ts_root = self.ROOT / 'src', Path(d, 'ts')
            cfg = TranspilerConfig.load()
            expected = {str(p.relative_to(src).with_suffix('.ts')) for p in src.glob('**/*.sol')
                        if cfg.should_emit(str(p.relative_to(src)))}
            emitted = {str(p.relative_to(ts_root)) for p in ts_root.glob('**/*.ts')}
        self.assertEqual(expected - emitted, set())
        self.assertNotIn('BigInt((battle as any))', ts)


class TestRustYulLowering(unittest.TestCase):
    """codegen_rs/yul.py lowers inline assembly from the Yul AST, with names from the source."""

    # The engine's two assembly idioms, with every name changed from Engine.sol's spelling.
    SRC = """
    struct Cell { uint32 a; int32 b; bool c; }
    contract Toy {
        Cell[] cells;
        uint256 constant SENTINEL = 7;
        function clear(uint256 k) public {
            Cell storage cell = cells[k];
            assembly ("memory-safe") {
                let at := cell.slot
                let w := sload(at)
                if iszero(or(iszero(w), eq(w, SENTINEL))) {
                    sstore(at, SENTINEL)
                }
            }
        }
        function pack(uint256[] calldata items, uint256 count, address who)
            public pure returns (bytes memory out)
        {
            uint256 size = 20 + count * 19;
            out = new bytes(size + 13);
            assembly ("memory-safe") {
                let cursor := add(out, 32)
                mstore(cursor, shl(96, who))
                cursor := add(cursor, 20)
                let base := items.offset
                for { let j := 0 } lt(j, count) { j := add(j, 1) } {
                    if eq(j, 5) { continue }
                    if gt(j, 9) { break }
                    mstore(cursor, shl(104, calldataload(add(base, mul(j, 0x20)))))
                    cursor := add(cursor, 19)
                }
                mstore(out, size)
            }
        }
        function shrink(uint256[] memory xs, uint8 n) public pure returns (uint8 r, uint256 q) {
            assembly {
                mstore(xs, n)
                r := add(n, 1)
                q := div(mload(xs), sub(n, n))
            }
        }
    }
    """

    @classmethod
    def setUpClass(cls):
        cls.out = _rust(cls.SRC)

    def _fn(self, name):
        body = self.out.split(f'pub fn {name}(', 1)[1]
        return body.split('\npub fn ', 1)[0]

    def test_slot_read_compare_and_write_use_the_source_names(self):
        fn = self._fn('clear')
        self.assertRegex(fn, _shape('let w: U256 = { let __sl1 = &world.Toy.cells[rt::usize(k)]; '
                                    'U256::from(__sl1.a) | (U256::from(__sl1.b as u32) << 32usize)'))
        self.assertIn('if (!(w.is_zero() | (w == SENTINEL))) {', fn)
        self.assertRegex(fn, _shape('let __sv2 = SENTINEL; let __sp3 = &mut world.Toy.cells[rt::usize(k)]; '
                                    '__sp3.a = rt::mask_bits(__sv2, 32)'))
        self.assertNotIn('let at', fn)  # a slot alias is resolved statically

    def test_buffer_packer_follows_renamed_variables(self):
        fn = self._fn('pack')
        for needle in (
            'let mut cursor: usize = 32;',
            'out[__mo1..__mo1 + 32].copy_from_slice(&(rt::address_to_u256(who) << 96usize)'
            '.to_be_bytes::<32>());',
            'cursor = cursor + 20;',
            'let base: usize = 0;',
            "'yul2l: while (j < count) {",
            "break 'yul2b;",
            "break 'yul2l;",
            'let __co3 = base + (rt::usize(j) * 32);',
            '(*items)[__co3 / 32] } << 104usize)',
            'j = j.wrapping_add(U256::from_limbs([1u64, 0u64, 0u64, 0u64]));',
            'out.truncate(rt::usize(size));',
        ):
            with self.subTest(needle=needle):
                self.assertRegex(fn, _shape(needle))
        for engine_name in ('numTurns', 'winner', 'entries', 'payload', '__p'):
            self.assertNotIn(engine_name, fn)

    def test_memory_length_and_solidity_variable_narrowing(self):
        fn = self._fn('shrink')
        self.assertIn('(*xs).truncate((n as usize));', fn)
        self.assertIn('r = rt::mask_bits(U256::from(n).wrapping_add(', fn)
        self.assertIn('.wrapping_to::<u8>();', fn)
        self.assertIn('q = U256::from((*xs).len()).checked_div(', fn)
        self.assertIn('.unwrap_or_default();', fn)

    def _lowering_error(self, body: str, decls: str = 'uint256 x;'):
        from transpiler.codegen_rs.yul import YulLoweringError

        src = f"contract Toy {{\n    function f() public {{\n        {decls}\n        assembly {{\n{body}\n        }}\n    }}\n}}"
        with self.assertRaises(YulLoweringError) as cm:
            _rust(src)
        return cm.exception

    def test_unsupported_constructs_fail_with_the_source_line(self):
        cases = {
            '            x := 1\n            tstore(0, x)': ('tstore', 6),
            '            x := tload(0)': ('tload', 5),
            '            x := 1\n            switch x case 0 { x := 2 }': ('switch', 6),
            '            function g() -> r { r := 1 }': ('function definition', 5),
            '            x := keccak256(0, 32)': ('keccak256', 5),
            '            x := sload(7)': ('storage access', 5),
            '            x := y': ('unknown identifier y', 5),
        }
        for body, (needle, line) in cases.items():
            with self.subTest(body=body):
                err = self._lowering_error(body)
                self.assertIn(needle, str(err))
                self.assertEqual(err.line, line)

    def test_signed_solidity_values_are_rejected(self):
        err = self._lowering_error('            let w := add(s, 1)', decls='int32 s;')
        self.assertIn('int32', str(err))

    def test_rust_target_run_fails_on_unsupported_assembly(self):
        import json

        with tempfile.TemporaryDirectory() as td:
            tree = Path(td, 'src')
            tree.mkdir()
            (tree / 'Toy.sol').write_text(
                'contract Toy {\n    function f() public {\n        assembly {\n'
                '            tstore(0, 1)\n        }\n    }\n}\n')
            cfg = Path(td, 'cfg.json')
            cfg.write_text(json.dumps({'includeFiles': ['Toy.sol']}))
            proc = subprocess.run(
                [sys.executable, '-m', 'transpiler', str(tree), '--target', 'rust',
                 '-o', str(Path(td, 'out')), '--overrides', str(cfg)],
                cwd=Path(__file__).resolve().parents[1], capture_output=True, text=True)
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn('Toy.sol:4: unsupported Yul statement tstore(...)', proc.stdout)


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

    def test_field_read_borrows_the_entry(self):
        self.assertIn('world.Toy.cfgs.read(&(k), |__v| __v.startTimestamp.clone())', _rust(self.SRC))

    def test_nested_mapping_read_borrows_the_inner_mapping(self):
        self.assertIn('world.Toy.kv.read(&(k), |__v| __v.get(&(i)))', _rust(self.SRC))

    def test_whole_value_read_still_clones(self):
        self.assertIn('return world.Toy.cfgs.get(&(k));', _rust(self.SRC))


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

    def test_one_slot_per_assignment_declared_with_the_local(self):
        out = _rust(self.SRC)
        self.assertIn("let e_sel0; let e_sel1; let mut e_sel: &dyn for<'w> Fn(&'w mut World) -> &'w mut Eff;", out)
        self.assertIn('e_sel0 = crate::world::sel(move |world: &mut World| &mut (*world.Toy.a.at_mut(__s', out)
        self.assertIn('e_sel = &e_sel1;', out)
        self.assertNotIn('Box::new', out)
        self.assertNotIn('selslots', out)


class TestRustDenseMappings(unittest.TestCase):
    """`denseMappings` types are backed by rt::DenseMapping everywhere the type appears."""

    SRC = """
    pragma solidity ^0.8.0;
    struct Eff { address effect; bytes32 data; }
    struct Cfg { mapping(uint256 => Eff) effects; mapping(bytes32 => Eff) byKey; }
    contract Toy {
        mapping(bytes32 => Cfg) cfgs;
        mapping(uint256 => Eff) loose;
        function d(bytes32 k, uint256 i) external view returns (bytes32) {
            return _data(cfgs[k].effects, i);
        }
        function _data(mapping(uint256 => Eff) storage m, uint256 i) internal view returns (bytes32) {
            return m[i].data;
        }
    }
    """

    def _rust(self):
        return _rust(self.SRC, dense_mappings=['uint256  =>  Eff'])

    def test_configured_type_is_dense_in_fields_and_params(self):
        out = self._rust()
        self.assertIn('pub effects: rt::DenseMapping<U256, Eff>,', out)
        self.assertIn('pub loose: rt::DenseMapping<U256, Eff>,', out)
        self.assertIn('m: &mut rt::DenseMapping<U256, Eff>', out)
        self.assertIn('rt::DenseMapping::new()', out)

    def test_other_key_types_stay_hashed(self):
        out = self._rust()
        self.assertIn('pub byKey: rt::Mapping<B256, Eff>,', out)
        self.assertIn('pub cfgs: rt::Mapping<B256, Cfg>,', out)


class TestRustSlotHandles(unittest.TestCase):
    """A storage local over a state mapping resolves its entry once, unless entries get deleted."""

    SRC = """
    pragma solidity ^0.8.0;
    struct Cfg { uint64 a; uint64 b; }
    contract Toy {
        mapping(bytes32 => Cfg) cfgs;
        mapping(bytes32 => Cfg) gone;
        function bump(bytes32 k) external {
            Cfg storage c = cfgs[k];
            c.a = c.b + 1;
            Cfg storage g = gone[k];
            g.a = 2;
        }
        function drop(bytes32 k) external { delete gone[k]; }
    }
    """

    def _rust(self):
        return _rust(self.SRC)

    def test_entry_resolved_once_then_indexed(self):
        out = self._rust()
        self.assertRegex(out, r'let __k(\d+) = k;\n\s*let __s\1 = world\.Toy\.cfgs\.slot\(&__k\1\);')
        self.assertIn('(*world.Toy.cfgs.at_mut(__s', out)
        self.assertNotIn('world.Toy.cfgs.get_mut', out)

    def test_deleted_mapping_keeps_keyed_access(self):
        out = self._rust()
        self.assertIn('(*world.Toy.gone.get_mut(&(__k', out)
        self.assertIn('world.Toy.gone.remove(&k);', out)
        self.assertNotIn('world.Toy.gone.slot(', out)


class TestTsStubFunctions(unittest.TestCase):
    """`stubFunctions` names bodies the simulation never runs: they throw instead of mis-simulating."""

    def test_stubbed_body_throws_and_others_survive(self):
        src = """
        pragma solidity ^0.8.0;
        contract Toy {
            function tail(bytes calldata b) external pure returns (uint256) { return b.length; }
            function one() external pure returns (uint256) { return 1; }
        }
        """
        out = _ts(src, stub_functions={'tail'})
        self.assertIn('tail(b: string): bigint {\n    throw new Error("tail:', out)
        self.assertNotIn('b.length', out)
        self.assertIn('return 1n;', out)


class TestTsReturnDefaults(unittest.TestCase):
    """An unassigned return value is the Solidity zero of its type, so comparing it with zero holds."""

    def test_returns_start_at_the_solidity_zero(self):
        out = _ts("""
        pragma solidity ^0.8.0;
        contract Toy {
            function f() external pure returns (address w, bytes32 k, bytes memory b, string memory s) {}
            function g(bool c) external pure returns (address) { if (c) { return address(1); } }
        }
        """)
        self.assertIn('let w: string = "0x' + '0' * 40 + '";', out)
        self.assertIn('let k: string = "0x' + '0' * 64 + '";', out)
        self.assertIn('let b: string = "0x";', out)
        self.assertIn('let s: string = "";', out)
        self.assertIn('return "0x' + '0' * 40 + '";', out)


class TestTsEmptyFunctions(unittest.TestCase):
    """`emptyFunctions` names bodies whose result is never read: they return defaults, even over assembly."""

    SRC = """
    pragma solidity ^0.8.0;
    contract Toy {
        function pack(uint256[] calldata e) private pure returns (bytes memory p) {
            assembly { p := calldataload(e.offset) }
        }
        function pair() private pure returns (uint256, bytes32) { return (7, bytes32(uint256(9))); }
        function log() private { pair(); }
    }
    """

    def test_empty_bodies_return_defaults(self):
        out = _ts(self.SRC, empty_functions={'pack', 'pair', 'log'})
        self.assertIn('pack(e: bigint[]): string {\n    return "0x";\n  }', out)
        self.assertIn('pair(): [bigint, string] {\n    return [0n, "0x' + '0' * 64 + '"];\n  }', out)
        self.assertIn('log(): void {\n  }', out)

    def test_unlisted_assembly_still_throws(self):
        out = _ts(self.SRC)
        self.assertIn('throw new Error("pack: inline assembly', out)
        self.assertIn('return [7n,', out)


class TestTsCallIndexes(unittest.TestCase):
    """Mapping keys and containers that come from a call still get the interned string key."""

    def test_call_as_key_and_as_container(self):
        src = """
        pragma solidity ^0.8.0;
        contract Toy {
            mapping(uint256 => bytes32) m;
            function key(uint256 i) internal pure returns (uint256) { return i * 16; }
            function words() internal view returns (mapping(uint256 => bytes32) storage) { return m; }
            function a(uint256 i) external view returns (bytes32) { return m[key(i)]; }
            function b(uint256 i, bytes32 w) external { words()[i * 16 + 1] = w; }
        }
        """
        registry = TypeRegistry()
        registry.discover_from_source(src)
        out = _ts(src, registry)
        self.assertIn('this.m[__ik(this.key(i))]', out)
        self.assertIn('this.words()[__ik((i * 16n) + 1n)] = w;', out)


class TestTsRepeatedSlotWrites(unittest.TestCase):
    """Each struct-slot write scopes its temporary, so a function may hold any number of them."""

    def test_temporaries_are_block_scoped(self):
        src = """
        pragma solidity ^0.8.0;
        struct Eff { uint128 a; uint128 b; }
        contract Toy {
            mapping(uint256 => Eff) effs;
            function flip(uint256 i, uint256 j) external {
                Eff storage x = effs[i];
                Eff storage y = effs[j];
                assembly { let p := sload(x.slot) let q := sload(y.slot) sstore(x.slot, q) sstore(y.slot, p) }
                assembly { sstore(x.slot, 0) }
            }
        }
        """
        registry = TypeRegistry()
        registry.discover_from_source(src)
        out = _ts(src, registry)
        self.assertEqual(len(re.findall(r'\{\s*const __slotWord = [^}]*\}', out)), 3)
        self.assertEqual(out.count('const __slotWord ='), 3)


class TestRustValueArgsBeforeBorrow(unittest.TestCase):
    """A value argument that reads storage is bound before a sibling argument borrows that storage."""

    def test_computed_argument_is_hoisted(self):
        out = _rust("""
        pragma solidity ^0.8.0;
        struct Cfg { uint256[4] lanes; uint256 sizes; }
        contract Toy {
            mapping(bytes32 => Cfg) cfgs;
            function a(bytes32 k) external { Cfg storage c = cfgs[k]; _wipe(c.lanes, c.sizes >> 4); }
            function _wipe(uint256[4] storage lanes, uint256 n) private { lanes[0] = n; }
        }
        """)
        self.assertRegex(out, r'let __v\d+ = [^;]*sizes[^;]*; _wipe\(&mut [^;]*lanes, __v\d+\)')


class TestTupleAssignmentTypes(unittest.TestCase):
    """A literal tuple's elements take the types of the places they are assigned to."""

    def test_rust_elements_are_typed_by_their_targets(self):
        out = _rust("""
        contract Toy {
            struct Run { uint16 won; bool live; uint256 total; }
            mapping(address => Run) runs;
            function f(uint256 n) external {
                Run storage run = runs[msg.sender];
                (run.won, run.live, run.total) = (0, true, n);
            }
        }
        """)
        self.assertIn('= (0u16, true, n);', out)


class TestLibraryErrors(unittest.TestCase):
    """`revert Lib.Err()` carries the error's name, like `revert Err()`."""

    SRC = """
    library Lib { error Bad(); }
    contract Toy { function f(uint256 a) external pure { if (a == 1) { revert Lib.Bad(); } } }
    """

    def test_both_targets(self):
        self.assertIn('throw new Error("Bad");', _ts(self.SRC))
        self.assertIn('panic!("Bad");', _rust(self.SRC))


class TestRustAliasedEntries(unittest.TestCase):
    """Two entries of one mapping in a single statement never hold overlapping borrows."""

    SRC = """
    pragma solidity ^0.8.0;
    struct Eff { uint256 a; bytes32 data; }
    struct Cfg { mapping(uint256 => Eff) effects; mapping(uint256 => bytes32) words; }
    contract Toy {
        mapping(bytes32 => Cfg) cfgs;
        function flip(bytes32 k, uint256 x, uint256 y) external {
            Cfg storage c = cfgs[k];
            _swap(c.effects[x], c.effects[y]);
            (c.words[x], c.words[y]) = (c.words[y], c.words[x]);
        }
        function _swap(Eff storage p, Eff storage q) private { (p.data, q.data) = (q.data, p.data); }
    }
    """

    def test_two_storage_structs_are_copied_in_and_out(self):
        out = _rust(self.SRC)
        self.assertRegex(out, _shape('_swap(&mut __io1, &mut __io2); '))
        self.assertEqual(len(re.findall(r'let mut __io\d+ = [^;]*\.clone\(\);', out)), 2)
        self.assertEqual(len(re.findall(r'effects\.get_mut\([^;]*\)\) = __io\d+;', out)), 2)

    def test_entry_keys_are_evaluated_once(self):
        out = _rust(self.SRC.replace('c.effects[x], c.effects[y]', 'c.effects[x * 3], c.effects[y * 5]'))
        self.assertEqual(len(re.findall(r'from_limbs\(\[3u64', out)), 1)
        self.assertEqual(len(re.findall(r'from_limbs\(\[5u64', out)), 1)

    def test_tuple_targets_are_places(self):
        out = _rust(self.SRC)
        self.assertRegex(out, r'words\.get_mut\(&\(x\)\)\) = __t0;')
        self.assertRegex(out, r'words\.get_mut\(&\(y\)\)\) = __t1;')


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
        out = _rust(self.SRC)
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
        out = _rust(self.SRC)
        self.assertIn('rt::keccak256_abi(&[rt::Token::Uint(a, 256), rt::Token::Uint(U256::from(b), 8)])', out)
        self.assertIn('rt::keccak256(&rt::abi_encode_packed(', out)


class TestRustReadOnlyBytes(unittest.TestCase):
    """Read-only `bytes memory` params of internal functions are lent as `&[u8]`, not cloned."""

    SRC = """
    pragma solidity ^0.8.0;
    contract Toy {
        uint256 s;
        function e(uint256 a) external { s = outer(abi.encode(a)); }
        function outer(bytes memory d) internal returns (uint256) { return inner(d) + writes(d); }
        function inner(bytes memory d) internal pure returns (uint256) { return abi.decode(d, (uint256)); }
        function writes(bytes memory d) internal returns (uint256) { d = abi.encode(s); return d.length; }
    }
    """

    def test_read_only_bytes_borrow(self):
        out = _rust(self.SRC)
        self.assertIn('fn inner(d: &[u8])', out)
        self.assertRegex(out, r'fn writes\(world: &mut World, mut d: Vec<u8>\)')
        # `outer` hands `d` to a writer, so it keeps its owned Vec and clones for `writes`.
        self.assertRegex(out, r'fn outer\(world: &mut World, mut d: Vec<u8>\)')


class TestRustValuePositionIncDec(unittest.TestCase):
    """Value-position `++`/`--` on a plain local yields the old (postfix) or new (prefix) value."""

    SRC = """
    pragma solidity ^0.8.0;
    contract Toy {
        function f() external pure returns (uint256, uint256) {
            uint256[4] memory a; uint256 n; uint256 m = 1;
            a[n++] = 7;
            uint256 b = ++m;
            return (n, a[0] + b);
        }
    }
    """

    def test_postfix_yields_old_and_prefix_yields_new(self):
        out = _rust(self.SRC)
        self.assertIn('a[rt::usize({ let __old = n; n = n.sol_add(', out)
        self.assertIn('let mut b: U256 = { m = m.sol_add(', out)
        self.assertNotIn('inc/dec in value position', out)


class TestRustConstantWidth(unittest.TestCase):
    """A constant wider than the other operand widens the operation, as Solidity types it."""

    def test_wide_constant_is_not_truncated(self):
        out = _rust('''
    pragma solidity ^0.8.0;
    contract Toy {
        function wide(uint256 x) external pure returns (uint256) { return 0x00010000 | 0x0D | uint16(x); }
        function narrow(uint256 x) external pure returns (uint16) { return 0x0D | uint16(x); }
    }
    ''')
        self.assertIn('((x.wrapping_to::<u16>()) as u32)', out)
        self.assertIn('return 13u16 | (x.wrapping_to::<u16>());', out)


class TestImports(unittest.TestCase):
    """A generated file imports only what it uses, so constants load without the simulator."""

    def _ts(self, source: str) -> str:
        registry = TypeRegistry()
        registry.discover_from_source(source)
        return _ts(source, registry)

    def test_constants_and_enums_import_nothing(self):
        out = self._ts('bytes32 constant MISS = sha256(abi.encode("MoveMiss"));\nuint256 constant ONE = 1;')
        self.assertNotIn('import', out)
        self.assertIn('"0x6f6345c78aae6673b83f2eb9bd47536b05ac4786f8c998e4a6259d5a0ef9f21e"', out)
        self.assertNotIn('import', self._ts('enum E { A, B }'))

    def test_contract_imports_its_base_class(self):
        out = self._ts('contract C { function f() public pure returns (uint256) { return 1; } }')
        self.assertIn("import { Contract } from './runtime';", out)


class TestYulTokenizerAndParser(unittest.TestCase):
    """The Yul tokenizer and parser on their own."""

    TOKENS = {
        'let x := 42': [('keyword', 'let'), ('identifier', 'x'), ('symbol', ':='), ('number', '42')],
        '0xFF': [('hex', '0xFF')],
        'add(1, 2)': [('identifier', 'add'), ('symbol', '('), ('number', '1'), ('symbol', ','),
                      ('number', '2'), ('symbol', ')')],
        'x.slot': [('identifier', 'x'), ('symbol', '.'), ('identifier', 'slot')],
        'let x := 1 // comment\nlet y := 2': [('keyword', 'let'), ('identifier', 'x'), ('symbol', ':='),
                                              ('number', '1'), ('keyword', 'let'), ('identifier', 'y'),
                                              ('symbol', ':='), ('number', '2')],
    }

    def test_tokenize(self):
        from transpiler.parser.yul import YulTokenizer
        for code, want in self.TOKENS.items():
            with self.subTest(code=code):
                self.assertEqual([(t.type, t.value) for t in YulTokenizer(code).tokenize()], want)
        (tok,) = YulTokenizer('hex"3d_60_2d"').tokenize()
        self.assertEqual(tok.type, 'hex')
        self.assertIn('3d602d', tok.value)

    def test_parse(self):
        from transpiler.parser.yul import (YulFor, YulFunctionCall, YulIf, YulLet, YulParser,
                                           YulSlotAccess, YulSwitch, YulTokenizer)
        parse = lambda code: YulParser(YulTokenizer(code).tokenize()).parse().statements
        (let,) = parse('let slot := myVar.slot')
        self.assertIsInstance(let, YulLet)
        self.assertEqual(let.name, 'slot')
        self.assertIsInstance(let.value, YulSlotAccess)
        (let,) = parse('let x := add(mul(1, 2), 3)')
        self.assertIsInstance(let.value, YulFunctionCall)
        self.assertEqual((let.value.name, len(let.value.arguments)), ('add', 2))
        self.assertEqual(let.value.arguments[0].name, 'mul')
        self.assertIsInstance(parse('if iszero(x) { sstore(0, 1) }')[0], YulIf)
        self.assertIsInstance(parse('for { let i := 0 } lt(i, 10) { i := add(i, 1) } { }')[0], YulFor)
        (sw,) = parse('switch x case 0 { } case 1 { } default { }')
        self.assertIsInstance(sw, YulSwitch)
        self.assertEqual(len(sw.cases), 3)


class TestYulFrontEnd(unittest.TestCase):
    """The Solidity parser parses assembly once into AssemblyBlock.yul, with source lines."""

    def test_assembly_block_carries_parsed_yul_and_lines(self):
        from transpiler.parser.yul import YulAssignment, YulFunctionCall, YulFunctionDefinition, YulLet

        ast = _parse('''contract C {
    function f() public {
        uint256 x;
        assembly ("memory-safe") {
            let a := sload(0)
            function g(p) -> r { r := p }
            x := g(a)
        }
    }
}''')
        block = ast.contracts[0].functions[0].body.statements[1].block
        self.assertEqual(block.line, 4)
        self.assertIsNone(block.yul_error)
        let, fn, assign = block.yul.statements
        self.assertIsInstance(let, YulLet)
        self.assertEqual((let.line, let.value.line), (5, 5))
        self.assertIsInstance(let.value, YulFunctionCall)
        self.assertIsInstance(fn, YulFunctionDefinition)
        self.assertEqual((fn.name, fn.parameters, fn.returns, fn.line), ('g', ['p'], ['r'], 6))
        self.assertIsInstance(fn.body.statements[0], YulAssignment)
        self.assertIsInstance(assign, YulAssignment)
        self.assertEqual(assign.line, 7)

    def test_unparseable_yul_is_recorded_not_raised(self):
        ast = _parse('contract C { function f() public { assembly { function g( } } }')
        block = ast.contracts[0].functions[0].body.statements[0].block
        self.assertIsNone(block.yul)
        self.assertIn('Unterminated', block.yul_error)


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

        output = _ts(source, registry, keep='Wallet')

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

        output = _ts(source, registry)

        # A public mapping becomes a private record behind a generated getter.
        self.assertIn('balances(key: string): bigint {', output)
        self.assertIn('return this._balances[user];', output)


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

        ast = _parse(source)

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

        ast = _parse(source)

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


    def test_walk_nodes_is_preorder_and_accepts_lists(self):
        from transpiler.parser.visitor import walk_nodes
        from transpiler.parser.ast_nodes import FunctionDefinition, Identifier

        ast = _parse('''
        contract C { function f(uint256 a) public { g(a); } function h() public {} }
        ''')
        names = [n.name for n in walk_nodes(ast) if isinstance(n, FunctionDefinition)]
        self.assertEqual(names, ['f', 'h'])
        fn = ast.contracts[0].functions[0]
        idents = [n.name for n in walk_nodes(fn.body.statements) if isinstance(n, Identifier)]
        self.assertEqual(idents, ['g', 'a'])
        self.assertEqual(list(walk_nodes(None)), [])


class TestAllPathsReturn(unittest.TestCase):
    """parser.control_flow.all_paths_return, shared by both backends."""

    def _body(self, body: str):
        ast = _parse(f'contract C {{ function f(uint256 x) public returns (uint256) {{ {body} }} }}')
        return ast.contracts[0].functions[0].body.statements

    def test_cases(self):
        from transpiler.parser.control_flow import all_paths_return

        cases = {
            'return 1;': True,
            'x = 1;': False,
            'if (x > 0) { return 1; }': False,
            'if (x > 0) { return 1; } else { return 2; }': True,
            'if (x > 0) return 1; else return 2;': True,
            'if (x > 0) { return 1; } else if (x > 1) { return 2; } else { return 3; }': True,
            'if (x > 0) { return 1; } else if (x > 1) { return 2; }': False,
            'if (x > 0) { x = 1; } else { return 2; }': False,
        }
        for body, expected in cases.items():
            with self.subTest(body=body):
                self.assertEqual(all_paths_return(self._body(body)), expected)
        self.assertFalse(all_paths_return([]))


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

    def test_dependency_resolver_uses_shared_config_loader(self):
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

        output = _ts(source)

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

        output = _ts(source)

        self.assertIn('return (a > b ? a : b);', output)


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

        output = _ts(source)

        # Solidity reinterprets the 256-bit word: a negative int256 becomes a value >= 2^255.
        # The operand is already a bigint, so the wrap is the only code emitted.
        self.assertIn('return BigInt.asUintN(256, x);', output)
        self.assertNotIn('BigInt(x)', output)

    def test_unsized_uint_of_signed_wraps(self):
        """`uint` is uint256, so uint(int256) wraps exactly like uint256(int256)."""
        output = _ts('''
        contract TestContract {
            function cast(int256 x) public pure returns (uint) {
                return uint(x);
            }
        }
        ''')
        self.assertIn('return BigInt.asUintN(256, x);', output)

    def test_int256_of_unsigned_wraps(self):
        """int256(uint256) reinterprets the word: values >= 2^255 come out negative."""
        output = _ts('''
        contract TestContract {
            function cast(uint256 x) public pure returns (int256) {
                return int256(x);
            }
        }
        ''')
        self.assertIn('return BigInt.asIntN(256, x);', output)

    def test_same_signedness_256_cast_elides(self):
        """Widening within one signedness is value-preserving: no wrap is emitted."""
        output = _ts('''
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
        output = _ts('''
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
        output = _ts('''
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
        output = _ts('''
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

        output = _ts(source)

        self.assertIn('return `0x${((x & 0xffffffffffffffffffffffffffffffffffffffffn)).toString(16).padStart(40, "0")}`;',
                      output)


class TestLowLevelCallDetection(unittest.TestCase):
    """ETH transfers on an address are no-ops in the simulation; a same-named method on a
    contract or interface is an ordinary call and must be emitted."""

    def test_interface_method_named_transfer_is_called(self):
        output = _ts('''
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
        output = _ts('''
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

        output = _ts(source)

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

        output = _ts(source)

        self.assertIn('this.enabled = false;', output)
        self.assertNotIn('delete this.enabled', output)


class TestTranspileDirectoryCaching(unittest.TestCase):
    """Test that directory transpilation reuses parsed ASTs after discovery."""

    def test_directory_transpile_parses_each_file_once(self):
        from unittest.mock import patch
        from transpiler.sol2ts import SolidityToTypeScriptTranspiler
        from transpiler.parser import Parser as Sol2TsParser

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


class TestDeployedMoveMeta(unittest.TestCase):
    """deployedMoveMeta.ts: the deploy generator's per-move metadata mask, for the TS mirror."""

    def test_emits_deploy_masks_for_concrete_moves_only(self):
        with tempfile.TemporaryDirectory() as td:
            tree = Path(td, 'src')
            tree.mkdir()
            (tree / 'IMoveSet.sol').write_text('interface IMoveSet { function stamina() external view returns (uint32); }')
            (tree / 'BaseMove.sol').write_text('''
                import {IMoveSet} from "./IMoveSet.sol";
                contract BaseMove is IMoveSet { function stamina() external view returns (uint32) { return 1; } }
            ''')
            (tree / 'Lanes.sol').write_text('''
                import {BaseMove} from "./BaseMove.sol";
                // @move-context: status-lanes
                contract Lanes is BaseMove {
                    function priority() external pure returns (uint32) { return DEFAULT_PRIORITY + 1; }
                }
            ''')
            (tree / 'Resolver.sol').write_text('''
                import {IMoveSet} from "./IMoveSet.sol";
                // @move-resolver
                contract Resolver is IMoveSet {
                    uint32 s;
                    function stamina() external view returns (uint32) { if (s > 0) { return s; } return 2; }
                }
            ''')
            (tree / 'NotAMove.sol').write_text('contract NotAMove { function a() public {} }')
            proc = subprocess.run(
                [sys.executable, '-m', 'transpiler', str(tree), '-o', str(Path(td, 'out')),
                 '-d', str(tree), '--emit-metadata'],
                cwd=Path(__file__).resolve().parents[1], capture_output=True, text=True)
            self.assertEqual(proc.returncode, 0, proc.stderr)
            meta = {n: int(v, 16) for n, v in re.findall(
                r'(?m)^  (\w+): 0x([0-9a-f]+)n,$', Path(td, 'out', 'deployedMoveMeta.ts').read_text())}

        tag, lanes, resolver, dyn = 1 << 160, 1 << 161, 1 << 162, 0xF
        self.assertEqual(meta, {
            # No stamina of its own (dynamic), priority DEFAULT_PRIORITY + 1, status lanes.
            'Lanes': tag | lanes | (dyn << 236) | (4 << 244),
            # Multi-statement stamina and no priority are dynamic; resolver tag.
            'Resolver': tag | resolver | (dyn << 236) | (dyn << 244),
        })


class TestSourceLoader(unittest.TestCase):
    """transpiler.frontend.SourceLoader, the front end shared by both targets."""

    def test_load_tree_sorts_filters_caches_and_reports_failures(self):
        from transpiler.frontend import SourceLoader

        with tempfile.TemporaryDirectory() as td:
            tree = Path(td)
            (tree / 'sub').mkdir()
            (tree / 'sub' / 'B.sol').write_text('contract B {}')
            (tree / 'A.sol').write_text('contract A {}')
            (tree / 'Bad.sol').write_text('contract Bad { function f( }')
            (tree / 'Skip.sol').write_text('contract Skip {}')
            loader = SourceLoader()
            parsed, failures = loader.load_tree(tree, keep=lambda rel: rel != 'Skip.sol')
            self.assertEqual([p.rel for p in parsed], ['A', 'sub/B'])
            self.assertEqual(parsed[0].source, 'contract A {}')
            self.assertEqual([p.name for p, _ in failures], ['Bad.sol'])
            self.assertIs(loader.parse_file(tree / 'A.sol'), parsed[0].ast)
            with self.assertRaises(Exception):
                loader.parse_file(tree / 'Bad.sol')


class TestGasOptRegressions(unittest.TestCase):
    """Regressions for transpiler fixes shipped with the June 2026 engine gas-optimization pass."""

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
        ast = _parse(source)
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
        ast = _parse(source)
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
        ast = _parse(source)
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
        output = _ts(source)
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
        return _ts(source)

    # body -> (fragments that must appear, fragments that must not)
    CASES = {
        'return data[off:off + 19];': (['.slice('], []),  # the construct that crashed discovery
        'return data[2:5];': (['data.slice(2n, 5n)'], []),
        'return data[3:];': (['data.slice(3n)'], ['slice(3n,']),
        'return data[:4];': (['data.slice(0, 4n)'], []),
        'return data[:];': (['data.slice(0)'], []),
        'uint8 x = uint8(data[0]); return data;': (['data[0]'], ['data[0].slice']),  # plain index
    }

    def test_slices(self):
        for body, (present, absent) in self.CASES.items():
            with self.subTest(body=body):
                out = self._gen(body)
                for s in present:
                    self.assertIn(s, out)
                for s in absent:
                    self.assertNotIn(s, out)


class TestNumberTyping(unittest.TestCase):
    """numeric.py: provably small integers run on JS numbers; everything else stays bigint."""

    STRUCTS = '''
        struct S { uint16 packed; int32 delta; uint256 wide; }
    '''

    def _gen(self, body: str, level: int = 3, bigint_methods=(), copy_methods=()) -> str:
        source = self.STRUCTS + 'contract C {\n' + body + '\n}'
        registry = TypeRegistry()
        registry.discover_from_source(source)
        return _ts(source, registry, number_typing_level=level,
                   bigint_methods=set(bigint_methods), copy_methods=set(copy_methods))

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
        self.assertIn('r = (BigInt.asUintN(256, __BI[lane] - 1n));', out)

    def test_unchecked_wraps_to_the_solidity_width(self):
        out = self._gen('''
            function f(S memory s, int32 damage, uint256 n, uint256 b) public pure returns (uint256 r) {
                unchecked {
                    int32 next = s.delta - damage;
                    s.delta = next;
                    s.wide *= b;
                    --n;
                    r = n ** b;
                    r = (n & 0xff) + 1;
                }
                r = n - 1;
            }''')
        self.assertIn('BigInt.asIntN(32, s.delta - damage)', out)
        self.assertIn('s.wide = BigInt.asUintN(256, s.wide * b);', out)
        self.assertIn('n = BigInt.asUintN(256, n - 1n);', out)
        self.assertIn('r = (BigInt.asUintN(256, n ** b));', out)
        # Proven to fit, and outside the block: no wrap.
        self.assertIn('r = ((n & 0xffn) + 1n);', out)
        self.assertIn('r = (n - 1n);', out)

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


class TestThisEscapesThroughProxy(unittest.TestCase):
    """Unobserved calls run on the raw instance (runtime/base.ts), so `this` must never escape as a
    value: every escape is the msg.sender-propagating proxy, or the callee would run (and record
    msg.sender) as if called from inside the contract."""

    SOURCE = '''
    interface IReg { function register(address a) external; function take(IReg r) external; }
    contract Toy {
        IReg reg;
        function g() external view returns (uint256) { return 1; }
        function f() external {
            reg.register(address(this));
            reg.take(IReg(address(this)));
            reg.take(IReg(this));
            Toy self = this;
            uint256 x = this.g();
        }
    }
    '''

    def setUp(self):
        out = _ts(self.SOURCE, keep='Toy')
        self.body = out[out.index('  f(): void {'):]

    def test_interface_cast_of_address_this_is_the_proxy(self):
        self.assertIn('this.reg.take((this._proxy as any));', self.body)

    def test_interface_cast_of_this_is_the_proxy(self):
        self.assertIn('this.reg.take(Contract.at(this._proxy));', self.body)

    def test_this_assigned_to_a_local_is_the_proxy(self):
        self.assertIn('let self: Toy = this._proxy;', self.body)

    def test_address_this_is_the_address_word(self):
        self.assertIn('this.reg.register(this._contractAddress);', self.body)

    def test_no_bare_this_value(self):
        # `this` only ever appears as a member-access receiver (this.x / this._proxy).
        self.assertIsNone(re.search(r'\bthis\b(?!\.)', self.body), self.body)


if __name__ == '__main__':
    # Run tests with verbosity
    unittest.main(verbosity=2)
