"""Control-flow queries over the Solidity AST shared by both code generators."""

from typing import List

from .ast_nodes import Block, IfStatement, ReturnStatement, Statement


def all_paths_return(statements: List[Statement]) -> bool:
    """Whether every path through `statements` ends in a `return`.

    Only the last statement is inspected: a `return`, or an `if` whose both branches (a block,
    a bare `return`, or an `else if` chain) themselves all return. Anything else, including an
    `if` with no `else`, counts as falling through."""
    if not statements:
        return False
    last = statements[-1]
    if isinstance(last, ReturnStatement):
        return True
    if isinstance(last, IfStatement):
        if last.false_body is None:
            return False
        return _branch_returns(last.true_body) and _branch_returns(last.false_body)
    return False


def _branch_returns(body) -> bool:
    if isinstance(body, Block):
        return all_paths_return(body.statements)
    if isinstance(body, IfStatement):
        return all_paths_return([body])
    return isinstance(body, ReturnStatement)
