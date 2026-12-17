"""Deployed-move metadata masks for both backends, computed by processing/moveMeta.py (the rules
processing/generateSolidity.py packs into each deployed move word), so neither mirror can drift
from what ships. A deployed move word is `address | mask`."""

import importlib.util
from pathlib import Path
from typing import Callable, Iterable, List, Optional, Tuple

_META_PATH = Path(__file__).resolve().parent.parent / 'processing' / 'moveMeta.py'


def _load_move_meta():
    spec = importlib.util.spec_from_file_location('chomp_move_meta', _META_PATH)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def deployed_move_masks(
    move_contracts: Iterable[str], source_of: Callable[[str], Optional[str]]
) -> List[Tuple[str, int]]:
    """(contract, mask) for each move contract, in the given order, from its .sol source."""
    move_meta = _load_move_meta()
    return [(c, move_meta.move_meta_mask(source_of(c))) for c in move_contracts]
