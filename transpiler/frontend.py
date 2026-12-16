"""Shared front end for both targets: find, read, lex and parse Solidity sources.

`SourceLoader` parses each file at most once (keyed by resolved path) and keeps the source text
alongside the AST. `load_tree` walks a directory and returns what parsed plus what failed, so the
caller decides whether a failure is a warning (best-effort discovery) or fatal (emission).
"""

from dataclasses import dataclass
from pathlib import Path
from typing import Callable, Dict, List, Optional, Tuple

from .lexer import Lexer
from .parser import Parser, SourceUnit


@dataclass
class ParsedSource:
    path: Path        # the file as globbed or passed in
    rel: str          # path relative to the tree root, without the .sol suffix
    source: str
    ast: SourceUnit


class SourceLoader:
    def __init__(self) -> None:
        self._cache: Dict[str, Tuple[str, SourceUnit]] = {}

    @staticmethod
    def _key(path: Path) -> str:
        try:
            return str(path.resolve())
        except (OSError, RuntimeError):
            return str(path)

    def _load(self, path: Path) -> Tuple[str, SourceUnit]:
        key = self._key(path)
        hit = self._cache.get(key)
        if hit is None:
            source = path.read_text()
            hit = (source, Parser(Lexer(source).tokenize()).parse())
            self._cache[key] = hit
        return hit

    def parse_file(self, path) -> SourceUnit:
        """The AST of one file; raises on read or parse errors (failures are not cached)."""
        return self._load(Path(path))[1]

    def load_tree(
        self,
        root,
        pattern: str = '**/*.sol',
        keep: Optional[Callable[[str], bool]] = None,
    ) -> Tuple[List[ParsedSource], List[Tuple[Path, Exception]]]:
        """Parse every file under `root` matching `pattern`, in sorted path order.

        `keep` filters on the path relative to `root` (with suffix); a dropped file is not read.
        Returns (parsed, failures); a failure is the file and the exception it raised."""
        root = Path(root)
        parsed: List[ParsedSource] = []
        failures: List[Tuple[Path, Exception]] = []
        for path in sorted(root.glob(pattern)):
            rel = path.relative_to(root)
            if keep is not None and not keep(str(rel)):
                continue
            try:
                source, ast = self._load(path)
            except Exception as e:
                failures.append((path, e))
                continue
            parsed.append(ParsedSource(path, str(rel.with_suffix('')), source, ast))
        return parsed, failures
