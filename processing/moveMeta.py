"""Deployed-move metadata rules, shared by every generator that packs a deployed move word.

The deploy generator (`generateSolidity.py`) ORs `move_meta_mask(source)` into each deployed
move's word; both transpiler backends emit the same mask per contract (via
`transpiler/move_meta.py`): `world::DEPLOYED_MOVE_META` for the Rust arena's roster loader and
`deployedMoveMeta.ts` `DEPLOYED_MOVE_META` for the TS sim harness. One implementation, so
neither mirror can drift from what actually ships.

Mask layout: [MOVE_META_TAG bit 160 | capability bits 161-162 | stamina 236-239 |
priority 244-247]. A 0xF nibble = dynamic: the engine staticcalls the move live.
"""

import re
from typing import Optional

MOVE_META_TAG = 1 << 160
MOVE_CONTEXT_STATUS_LANES = 1 << 161
MOVE_RESOLVER_TAG = 1 << 162
MOVE_META_DYNAMIC = 0xF
DEFAULT_PRIORITY = 3


def _extract_static_int(content: str, fn_name: str, param_name: str) -> Optional[int]:
    """Value of `function <fn_name>` if it provably returns a compile-time constant
    (plain int or DEFAULT_PRIORITY +/- k), else the ATTACK_PARAMS `<param_name>` field.
    Returns None when the value is battle/state-dependent (anything non-constant)."""
    fn = re.search(rf'function\s+{fn_name}\s*\([^)]*\)\s*[^{{]*\{{\s*return\s+([^;]+);\s*\}}', content, re.DOTALL)
    if fn:
        expr = fn.group(1).strip()
    else:
        # A declared-but-complex override (multi-statement body) is dynamic.
        if re.search(rf'function\s+{fn_name}\s*\(', content):
            return None
        param = re.search(rf'\b{param_name}\b:\s*([^,\n]+)', content)
        if not param:
            return None
        expr = param.group(1).strip()
    expr = expr.replace('DEFAULT_PRIORITY', str(DEFAULT_PRIORITY)).replace(' ', '')
    if not re.match(r'^[\d+\-]+$', expr):
        return None
    try:
        return int(eval(expr))
    except (ValueError, SyntaxError):
        return None


def capability_bits(content: str) -> int:
    """Move-context capabilities a move's source opts into via metadata comments."""
    bits = 0
    if re.search(r"@move-context:\s*status-lanes\b", content):
        bits |= MOVE_CONTEXT_STATUS_LANES
    if re.search(r"@move-resolver\b", content):
        bits |= MOVE_RESOLVER_TAG
    return bits


def move_meta_mask(content: Optional[str]) -> int:
    """Metadata OR-mask for a deployed move word, from the move's OWN Solidity source
    (constant returns / ATTACK_PARAMS), so a state-dependent override (Rock Pull,
    HeatBeacon-boosted casts) is never frozen. `None` (no source) = fully dynamic."""
    stamina_val = priority_val = None
    context_bits = 0
    if content is not None:
        context_bits = capability_bits(content)
        stamina_val = _extract_static_int(content, "stamina", "STAMINA_COST")
        priority_val = _extract_static_int(content, "priority", "PRIORITY")
    if stamina_val is None or not 0 <= stamina_val < MOVE_META_DYNAMIC:
        stamina_val = MOVE_META_DYNAMIC
    if priority_val is None or not 0 <= priority_val < MOVE_META_DYNAMIC:
        priority_val = MOVE_META_DYNAMIC
    return MOVE_META_TAG | context_bits | (stamina_val << 236) | (priority_val << 244)
