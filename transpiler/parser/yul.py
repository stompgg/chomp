"""Yul (inline assembly) front end: tokenizer, recursive-descent parser and AST.

The Solidity parser hands every `assembly { ... }` body to `parse_yul`, so both code generators
read the same `YulBlock` (`AssemblyBlock.yul`). Statements and calls carry the 1-based source
line they start on (`line`, 0 when unknown) so a backend can report an unsupported construct
precisely.
"""

import bisect
from dataclasses import dataclass, field
from typing import List, Optional, Tuple


# =============================================================================
# YUL AST NODES
# =============================================================================

@dataclass
class YulNode:
    """Base class for Yul AST statement nodes."""
    line: int = field(default=0, kw_only=True, compare=False)


@dataclass
class YulBlock(YulNode):
    """A block of Yul statements: { stmt1 stmt2 ... }"""
    statements: List[YulNode] = field(default_factory=list)


@dataclass
class YulLet(YulNode):
    """Variable declaration: let x := expr"""
    name: str = ''
    value: Optional['YulExpression'] = None


@dataclass
class YulAssignment(YulNode):
    """Variable assignment: x := expr"""
    name: str = ''
    value: Optional['YulExpression'] = None


@dataclass
class YulIf(YulNode):
    """If statement: if cond { body }"""
    condition: Optional['YulExpression'] = None
    body: Optional[YulBlock] = None


@dataclass
class YulFor(YulNode):
    """For loop: for { init } cond { post } { body }"""
    init: Optional[YulBlock] = None
    condition: Optional['YulExpression'] = None
    post: Optional[YulBlock] = None
    body: Optional[YulBlock] = None


@dataclass
class YulSwitch(YulNode):
    """Switch statement: switch expr case val { body } default { body }"""
    expression: Optional['YulExpression'] = None
    cases: List[Tuple[Optional['YulExpression'], YulBlock]] = field(default_factory=list)


@dataclass
class YulBreak(YulNode):
    """Break statement."""
    pass


@dataclass
class YulContinue(YulNode):
    """Continue statement."""
    pass


@dataclass
class YulLeave(YulNode):
    """Leave statement (return from Yul function)."""
    pass


@dataclass
class YulExpressionStatement(YulNode):
    """Expression used as statement (function call)."""
    expression: Optional['YulExpression'] = None


@dataclass
class YulFunctionDefinition(YulNode):
    """Function definition: function name(a, b) -> r { body }"""
    name: str = ''
    parameters: List[str] = field(default_factory=list)
    returns: List[str] = field(default_factory=list)
    body: Optional[YulBlock] = None


@dataclass
class YulExpression:
    """Base class for Yul expressions."""
    line: int = field(default=0, kw_only=True, compare=False)


@dataclass
class YulLiteral(YulExpression):
    """Literal value: 0x1234, 42, true, "string"."""
    value: str = ''
    kind: str = 'number'  # 'number', 'hex', 'string', 'bool'


@dataclass
class YulIdentifier(YulExpression):
    """Variable or function name reference."""
    name: str = ''


@dataclass
class YulFunctionCall(YulExpression):
    """Function call: func(arg1, arg2, ...)."""
    name: str = ''
    arguments: List[YulExpression] = field(default_factory=list)


@dataclass
class YulSlotAccess(YulExpression):
    """Storage slot access: var.slot."""
    variable: str = ''


@dataclass
class YulOffsetAccess(YulExpression):
    """Storage offset access: var.offset."""
    variable: str = ''


# =============================================================================
# YUL TOKENIZER
# =============================================================================

@dataclass
class YulToken:
    """A token produced by the Yul tokenizer."""
    type: str  # 'keyword', 'identifier', 'number', 'hex', 'string', 'symbol'
    value: str
    pos: int = 0
    line: int = 0


YUL_KEYWORDS = {
    'let', 'if', 'for', 'switch', 'case', 'default',
    'break', 'continue', 'leave', 'function',
    'true', 'false',
}


class YulTokenizer:
    """Tokenizes Yul source code into a stream of tokens."""

    def __init__(self, source: str, first_line: int = 1):
        self._source = source
        self._pos = 0
        self._tokens: List[YulToken] = []
        self._first_line = first_line
        self._newlines = [i for i, ch in enumerate(source) if ch == '\n']

    def tokenize(self) -> List[YulToken]:
        """Tokenize the entire source into a list of tokens."""
        self._scan()
        for tok in self._tokens:
            tok.line = self._first_line + bisect.bisect_left(self._newlines, tok.pos)
        return self._tokens

    def _scan(self) -> None:
        while self._pos < len(self._source):
            self._skip_whitespace()
            if self._pos >= len(self._source):
                break

            ch = self._source[self._pos]

            # Single-line comment
            if ch == '/' and self._pos + 1 < len(self._source) and self._source[self._pos + 1] == '/':
                self._skip_line_comment()
                continue

            # Multi-line comment
            if ch == '/' and self._pos + 1 < len(self._source) and self._source[self._pos + 1] == '*':
                self._skip_block_comment()
                continue

            # Assignment operator := (must check before single-char ':')
            if ch == ':' and self._pos + 1 < len(self._source) and self._source[self._pos + 1] == '=':
                self._tokens.append(YulToken('symbol', ':=', self._pos))
                self._pos += 2
                continue

            # Return-list arrow of a function definition
            if ch == '-' and self._pos + 1 < len(self._source) and self._source[self._pos + 1] == '>':
                self._tokens.append(YulToken('symbol', '->', self._pos))
                self._pos += 2
                continue

            # Symbols
            if ch in '{}(),:':
                self._tokens.append(YulToken('symbol', ch, self._pos))
                self._pos += 1
                continue

            # Dot (for .slot, .offset)
            if ch == '.':
                self._tokens.append(YulToken('symbol', '.', self._pos))
                self._pos += 1
                continue

            # Hex literal
            if ch == '0' and self._pos + 1 < len(self._source) and self._source[self._pos + 1] in 'xX':
                self._read_hex()
                continue

            # Number literal
            if ch.isdigit():
                self._read_number()
                continue

            # String literal
            if ch in '"\'':
                self._read_string(ch)
                continue

            # Hex string literal (hex"...")
            if ch == 'h' and self._source[self._pos:self._pos + 4] in ('hex"', "hex'"):
                self._read_hex_string()
                continue

            # Identifier or keyword
            if ch.isalpha() or ch == '_' or ch == '$':
                self._read_identifier()
                continue

            # Skip unknown characters
            self._pos += 1

    def _skip_whitespace(self):
        while self._pos < len(self._source) and self._source[self._pos] in ' \t\n\r':
            self._pos += 1

    def _skip_line_comment(self):
        while self._pos < len(self._source) and self._source[self._pos] != '\n':
            self._pos += 1

    def _skip_block_comment(self):
        self._pos += 2  # skip /*
        while self._pos + 1 < len(self._source):
            if self._source[self._pos] == '*' and self._source[self._pos + 1] == '/':
                self._pos += 2
                return
            self._pos += 1
        self._pos = len(self._source)

    def _read_hex(self):
        start = self._pos
        self._pos += 2  # skip 0x
        while self._pos < len(self._source) and (self._source[self._pos].isalnum() or self._source[self._pos] == '_'):
            self._pos += 1
        value = self._source[start:self._pos].replace('_', '')
        self._tokens.append(YulToken('hex', value, start))

    def _read_number(self):
        start = self._pos
        while self._pos < len(self._source) and (self._source[self._pos].isdigit() or self._source[self._pos] == '_'):
            self._pos += 1
        value = self._source[start:self._pos].replace('_', '')
        self._tokens.append(YulToken('number', value, start))

    def _read_string(self, quote: str):
        start = self._pos
        self._pos += 1  # skip opening quote
        while self._pos < len(self._source) and self._source[self._pos] != quote:
            if self._source[self._pos] == '\\':
                self._pos += 1  # skip escape
            self._pos += 1
        if self._pos < len(self._source):
            self._pos += 1  # skip closing quote
        value = self._source[start:self._pos]
        self._tokens.append(YulToken('string', value, start))

    def _read_hex_string(self):
        start = self._pos
        self._pos += 3  # skip hex"
        quote = self._source[self._pos - 1]
        while self._pos < len(self._source) and self._source[self._pos] != quote:
            self._pos += 1
        if self._pos < len(self._source):
            self._pos += 1  # skip closing quote
        # Extract just the hex content (strip "hex" prefix, quotes, underscores and whitespace)
        raw = self._source[start + 4:self._pos - 1]
        hex_content = raw.replace('_', '').replace(' ', '')
        self._tokens.append(YulToken('hex', f'0x{hex_content}', start))

    def _read_identifier(self):
        start = self._pos
        while self._pos < len(self._source) and (
            self._source[self._pos].isalnum() or self._source[self._pos] in '_$'
        ):
            self._pos += 1
        value = self._source[start:self._pos]
        if value in YUL_KEYWORDS:
            self._tokens.append(YulToken('keyword', value, start))
        else:
            self._tokens.append(YulToken('identifier', value, start))


# =============================================================================
# YUL PARSER (RECURSIVE DESCENT)
# =============================================================================

class YulParser:
    """
    Recursive descent parser for Yul assembly code.

    Produces a YulBlock AST from a token stream.
    """

    def __init__(self, tokens: List[YulToken]):
        self._tokens = tokens
        self._pos = 0

    def parse(self) -> YulBlock:
        """Parse the token stream into a YulBlock AST."""
        statements = []
        while self._pos < len(self._tokens):
            stmt = self._parse_statement()
            if stmt is not None:
                statements.append(stmt)
        return YulBlock(statements=statements)

    def _peek(self) -> Optional[YulToken]:
        if self._pos < len(self._tokens):
            return self._tokens[self._pos]
        return None

    def _advance(self) -> Optional[YulToken]:
        tok = self._peek()
        if tok:
            self._pos += 1
        return tok

    def _expect(self, type: str, value: Optional[str] = None) -> YulToken:
        tok = self._advance()
        if tok is None:
            raise SyntaxError(f"Expected {type} {value!r}, got EOF")
        if tok.type != type or (value is not None and tok.value != value):
            raise SyntaxError(f"Expected {type} {value!r}, got {tok.type} {tok.value!r}")
        return tok

    def _match(self, type: str, value: Optional[str] = None) -> bool:
        tok = self._peek()
        if tok and tok.type == type and (value is None or tok.value == value):
            return True
        return False

    def _parse_statement(self) -> Optional[YulNode]:
        """Parse a single Yul statement, stamped with the line it starts on."""
        tok = self._peek()
        node = self._parse_statement_inner()
        if node is not None and tok is not None:
            node.line = tok.line
        return node

    def _parse_statement_inner(self) -> Optional[YulNode]:
        tok = self._peek()
        if tok is None:
            return None

        # Block
        if tok.type == 'symbol' and tok.value == '{':
            return self._parse_block()

        # Keywords
        if tok.type == 'keyword':
            if tok.value == 'let':
                return self._parse_let()
            elif tok.value == 'if':
                return self._parse_if()
            elif tok.value == 'for':
                return self._parse_for()
            elif tok.value == 'switch':
                return self._parse_switch()
            elif tok.value == 'break':
                self._advance()
                return YulBreak()
            elif tok.value == 'continue':
                self._advance()
                return YulContinue()
            elif tok.value == 'leave':
                self._advance()
                return YulLeave()
            elif tok.value == 'function':
                return self._parse_yul_function()

        # Assignment or expression statement
        if tok.type == 'identifier':
            return self._parse_assignment_or_expression()

        # Skip unexpected tokens
        self._advance()
        return None

    def _parse_block(self) -> YulBlock:
        """Parse a { ... } block."""
        self._expect('symbol', '{')
        statements = []
        while not self._match('symbol', '}'):
            if self._peek() is None:
                break
            stmt = self._parse_statement()
            if stmt is not None:
                statements.append(stmt)
        if self._match('symbol', '}'):
            self._advance()
        return YulBlock(statements=statements)

    def _parse_let(self) -> YulLet:
        """Parse: let name := expr"""
        self._expect('keyword', 'let')
        name_tok = self._expect('identifier')
        value = None
        if self._match('symbol', ':='):
            self._advance()
            value = self._parse_expression()
        return YulLet(name=name_tok.value, value=value)

    def _parse_assignment_or_expression(self) -> YulNode:
        """Parse: name := expr  OR  funcCall(args)"""
        # Look ahead for :=
        if self._pos + 1 < len(self._tokens) and self._tokens[self._pos + 1].value == ':=':
            name_tok = self._advance()
            self._advance()  # skip :=
            value = self._parse_expression()
            return YulAssignment(name=name_tok.value, value=value)

        # Otherwise it's an expression statement (function call)
        expr = self._parse_expression()
        return YulExpressionStatement(expression=expr)

    def _parse_if(self) -> YulIf:
        """Parse: if cond { body }"""
        self._expect('keyword', 'if')
        condition = self._parse_expression()
        body = self._parse_block()
        return YulIf(condition=condition, body=body)

    def _parse_for(self) -> YulFor:
        """Parse: for { init } cond { post } { body }"""
        self._expect('keyword', 'for')
        init = self._parse_block()
        condition = self._parse_expression()
        post = self._parse_block()
        body = self._parse_block()
        return YulFor(init=init, condition=condition, post=post, body=body)

    def _parse_switch(self) -> YulSwitch:
        """Parse: switch expr case val { body } ... default { body }"""
        self._expect('keyword', 'switch')
        expression = self._parse_expression()
        cases: List[Tuple[Optional[YulExpression], YulBlock]] = []

        while self._match('keyword', 'case') or self._match('keyword', 'default'):
            tok = self._advance()
            if tok.value == 'case':
                case_value = self._parse_expression()
                case_body = self._parse_block()
                cases.append((case_value, case_body))
            else:  # default
                case_body = self._parse_block()
                cases.append((None, case_body))

        return YulSwitch(expression=expression, cases=cases)

    def _parse_yul_function(self) -> YulFunctionDefinition:
        """Parse: function name(a, b) -> r1, r2 { body }"""
        self._expect('keyword', 'function')
        name = self._expect('identifier').value
        parameters: List[str] = []
        returns: List[str] = []
        self._expect('symbol', '(')
        while not self._match('symbol', ')'):
            tok = self._advance()
            if tok is None:
                raise SyntaxError(f"Unterminated parameter list of Yul function {name!r}")
            if tok.type == 'identifier':
                parameters.append(tok.value)
        self._advance()  # ')'
        if self._match('symbol', '->'):
            self._advance()
            while self._peek() is not None and not self._match('symbol', '{'):
                tok = self._advance()
                if tok.type == 'identifier':
                    returns.append(tok.value)
        body = self._parse_block()
        return YulFunctionDefinition(name=name, parameters=parameters, returns=returns, body=body)

    def _parse_expression(self) -> YulExpression:
        """Parse a Yul expression, stamped with the line it starts on."""
        tok = self._peek()
        expr = self._parse_expression_inner()
        if tok is not None:
            expr.line = tok.line
        return expr

    def _parse_expression_inner(self) -> YulExpression:
        tok = self._peek()
        if tok is None:
            return YulLiteral(value='0', kind='number')

        # Literal: number
        if tok.type == 'number':
            self._advance()
            return YulLiteral(value=tok.value, kind='number')

        # Literal: hex
        if tok.type == 'hex':
            self._advance()
            return YulLiteral(value=tok.value, kind='hex')

        # Literal: string
        if tok.type == 'string':
            self._advance()
            return YulLiteral(value=tok.value, kind='string')

        # Literal: true/false
        if tok.type == 'keyword' and tok.value in ('true', 'false'):
            self._advance()
            return YulLiteral(value=tok.value, kind='bool')

        # Identifier, potentially followed by ( for function call or . for slot/offset
        if tok.type == 'identifier':
            self._advance()
            name = tok.value

            # Check for .slot or .offset
            if self._match('symbol', '.'):
                self._advance()
                member_tok = self._peek()
                if member_tok and member_tok.type == 'identifier':
                    self._advance()
                    if member_tok.value == 'slot':
                        return YulSlotAccess(variable=name)
                    elif member_tok.value == 'offset':
                        return YulOffsetAccess(variable=name)
                    # Other member access: treat as identifier
                    return YulIdentifier(name=f'{name}.{member_tok.value}')

            # Check for function call
            if self._match('symbol', '('):
                self._advance()
                args = []
                if not self._match('symbol', ')'):
                    args.append(self._parse_expression())
                    while self._match('symbol', ','):
                        self._advance()
                        args.append(self._parse_expression())
                if self._match('symbol', ')'):
                    self._advance()
                return YulFunctionCall(name=name, arguments=args)

            return YulIdentifier(name=name)

        # Unknown - skip and return placeholder
        self._advance()
        return YulLiteral(value='0', kind='number')


def parse_yul(code: str, first_line: int = 1) -> YulBlock:
    """Parse the body of an assembly block (without its braces). Raises SyntaxError."""
    return YulParser(YulTokenizer(code, first_line).tokenize()).parse()


def walk_yul(node):
    """Yield every Yul statement and expression under `node` (inclusive) in pre-order."""
    if node is None:
        return
    yield node
    if isinstance(node, YulBlock):
        children = node.statements
    elif isinstance(node, (YulLet, YulAssignment)):
        children = [node.value]
    elif isinstance(node, YulIf):
        children = [node.condition, node.body]
    elif isinstance(node, YulFor):
        children = [node.init, node.condition, node.post, node.body]
    elif isinstance(node, YulSwitch):
        children = [node.expression]
        for value, body in node.cases:
            children += [value, body]
    elif isinstance(node, YulFunctionDefinition):
        children = [node.body]
    elif isinstance(node, YulExpressionStatement):
        children = [node.expression]
    elif isinstance(node, YulFunctionCall):
        children = node.arguments
    else:
        children = []
    for child in children:
        yield from walk_yul(child)
