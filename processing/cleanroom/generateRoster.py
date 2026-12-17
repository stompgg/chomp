"""Generate src/cleanroom/RosterData.sol: clean-room move and ability records for every species, from
drool/moves.csv and drool/abilities.csv (the sources of truth), in the CSV order the legacy deploy
scripts use.

Mechanic id = kit id (mon id + 1) << 6 | local id. Moves take local ids 1..n in CSV order; the
ability takes n + 1. Kit 0 is the kernel's built-in set (statuses: id = status class).

Move record kinds: 0 in-lane attack (a move with a .json file: packed, no code); 1 kit mechanic.
Priority 7 and stamina 7 mean dynamic (MoveOrder / MoveStamina hooks).

Ability record kinds: 0 a legacy inline singleton-local ability (the kernel registers the instance
itself, with the legacy steps); 1 a kit call at switch-in; 2 none.

Current roster (compact team descriptors, TeamDescLib): per species its base STATIC_S word (base stats
from drool/mons.csv, base stamina, types, mon id, ability record), and RosterData.roster(), the
roster rows with row id = mon id that RosterLib builds (facet variants included) for publishing as
a roster version.

Also generates src/cleanroom/kits/KitBundle.sol: the current kit bundle, one contract composing every
kit named in kits/KitIds.sol (kit 0 = StatusKit, kit id k = <Name>Kit) behind a binary dispatch on the
CALL word's kit id. A roster version is that bundle's runtime code followed by the rows, so a battle
reaches every kit of its pinned version through one account."""
import csv
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
sys.path.insert(0, os.path.join(ROOT, "processing"))

from generateSolidity import deployed_move_meta, is_json_move, json_move_effect  # noqa: E402
from moveMeta import MOVE_META_DYNAMIC  # noqa: E402
from packMoves import ABILITY_TYPE_MAP, CLASS_MAP, contract_name_from_move, detect_inline_ability  # noqa: E402
from packMoves import parse_constants  # noqa: E402
from types_enum import TYPE_INDEX  # noqa: E402
from validateEffectBitmaps import RETURN_RE, STEPS_FN_RE, _collect_constants, _eval_expr  # noqa: E402

# Kit mechanics that read party members' STATIC_S words beyond the two actives: the PvP shell loads
# every STATIC_S word before calling them (record params bit 11). Gilded Recovery clears a benched
# mon's status, and a Blessed removal reads that mon's max HP; Guest Feature reads the party's types;
# Alchemize reads its benched teammates' base stamina. (Sneak Attack's lane-target ATTACK has the
# kernel load its benched target.)
CAP_ALL_STATICS = {"Guest Feature", "Gilded Recovery", "Alchemize"}
CAP_ALL_STATICS_BIT = 1 << 11
STATUS_IDS = {"BurnStatus": 1, "FrostbiteStatus": 2, "SleepStatus": 3, "PanicStatus": 4, "ZapStatus": 5,
              "BlessedStatus": 6}
DYNAMIC = 7  # a record's priority / stamina value that defers to the kit's hook
KIND_INLANE, KIND_MECHANIC, KIND_EMPTY = 0, 1, 2
LEGACY_STEPS_MASK = 0x3FF  # the low lifecycle-step bits a kind-0 ability record keeps


def record(kind, mid, power=0, stamina=0, mtype=0, mclass=0, priority=0, accuracy=0, chance=0, params=0):
    return (kind | (mid << 2) | (power << 18) | (stamina << 26) | (mtype << 29) | (mclass << 33) | (priority << 35)
            | (accuracy << 38) | (chance << 45) | (params << 52))


def move_record(mon, mid, r):
    power = 0 if r["Power"] == "?" else int(r["Power"])
    stamina = DYNAMIC if r["Stamina"] == "?" else int(r["Stamina"])
    priority = DYNAMIC if r["Priority"] == "?" else 3 + int(r["Priority"])
    accuracy = 100 if r["Accuracy"] == "?" else int(r["Accuracy"])
    chance = parse_constants(r["Constants"]).get("EFFECT_ACCURACY", 0)
    mtype = TYPE_INDEX[r["Type"]]
    mclass = CLASS_MAP[r["Class"]]
    if is_json_move(mon, r["Name"], ROOT):
        eff = json_move_effect(mon, r["Name"], ROOT)
        return record(KIND_INLANE, STATUS_IDS[eff] if eff else 0, power, stamina, mtype, mclass, priority, accuracy,
                      chance)
    # Dynamic priority / stamina come from the deployed word's metadata (0xF nibbles): the CSV
    # records only the base value.
    meta = deployed_move_meta(mon, r["Name"], ROOT)
    if (meta >> 244) & 0xF == MOVE_META_DYNAMIC:
        priority = DYNAMIC
    if (meta >> 236) & 0xF == MOVE_META_DYNAMIC:
        stamina = DYNAMIC
    params = CAP_ALL_STATICS_BIT if r["Name"] in CAP_ALL_STATICS else 0
    return record(KIND_MECHANIC, mid, power, stamina, mtype, mclass, priority, accuracy, chance, params)


def ability_record(mon, name, mid):
    if name is None:
        return record(KIND_EMPTY, 0)
    params = CAP_ALL_STATICS_BIT if name in CAP_ALL_STATICS else 0
    path = os.path.join(ROOT, "src/mons", mon.lower(), contract_name_from_move(name) + ".sol")
    if detect_inline_ability(path) != ABILITY_TYPE_MAP["singleton-local"]:
        return record(KIND_MECHANIC, mid, params=params)
    text = open(path).read()
    steps = _eval_expr(RETURN_RE.search(STEPS_FN_RE.search(text).group(1)).group(1), _collect_constants(text))
    assert steps is not None, f"{path}: unresolvable getStepsBitmap()"
    return record(KIND_INLANE, mid, params=params | (steps & LEGACY_STEPS_MASK))


BASE_STAMINA = 5  # every species (processing/generateSolidity.py read_mons_csv)
SPECIES_SLOTS = 16  # ids the current roster covers


def static_s(row, ability):
    """FrameLib.packStaticS of a species' base row (facet 0)."""
    t2 = row["Type2"]
    type1 = TYPE_INDEX[row["Type1"]]
    type2 = TYPE_INDEX["None"] if t2 == "NA" else TYPE_INDEX[t2]
    return (int(row["HP"]) | (int(row["Attack"]) << 14) | (int(row["Defense"]) << 26)
            | (int(row["SpecialAttack"]) << 38) | (int(row["SpecialDefense"]) << 50) | (int(row["Speed"]) << 64)
            | (BASE_STAMINA << 76) | (type1 << 80) | (type2 << 84) | (int(row["Id"]) << 88) | (ability << 128))


def main():
    mon_rows = {int(r["Id"]): r for r in csv.DictReader(open(os.path.join(ROOT, "drool/mons.csv")))}
    mons = {r["Name"]: i for i, r in mon_rows.items()}
    assert max(mons.values()) < SPECIES_SLOTS
    abilities = {r["Mon"]: r["Name"] for r in csv.DictReader(open(os.path.join(ROOT, "drool/abilities.csv")))}
    by_mon = {}
    for r in csv.DictReader(open(os.path.join(ROOT, "drool/moves.csv"))):
        if r["Mon"] in mons:
            by_mon.setdefault(r["Mon"], []).append(r)
    pools = []
    ability_lines = []
    base_lines = []
    for mon, rows in sorted(by_mon.items(), key=lambda kv: mons[kv[0]]):
        mon_id = mons[mon]
        kit = mon_id + 1
        recs = [move_record(mon, (kit << 6) | (pos + 1), r) for pos, r in enumerate(rows)]
        pools.append(f"        if (monId == {mon_id}) {{\n            r = new uint256[]({len(recs)});\n"
                     + "".join(f"            r[{i}] = {hex(x)}; // {rows[i]['Name']}\n" for i, x in enumerate(recs))
                     + "        }")
        name = abilities.get(mon)
        rec = ability_record(mon, name, (kit << 6) | (len(rows) + 1))
        ability_lines.append(f"        if (monId == {mon_id}) {{\n            return {hex(rec)}; // {name or 'none'}\n"
                             + "        }")
        base_lines.append(f"        if (monId == {mon_id}) {{\n            return {hex(static_s(mon_rows[mon_id], rec))}; // {mon}\n"
                          + "        }")
    sol = f"""// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {{RosterLib}} from "./RosterLib.sol";

// Auto-generated by processing/cleanroom/generateRoster.py from drool/mons.csv, moves.csv and abilities.csv;
// do not edit by hand.

/// @notice Clean-room move and ability records for every species. Kit id = mon id + 1; local ids
///         follow CSV order, the ability takes the next one. Kits name their mechanic ids in
///         `kits/KitIds.sol`.
library RosterData {{
    function kitOf(uint256 monId) internal pure returns (uint256) {{
        return monId + 1;
    }}

    /// @notice All pool records of a species, in pool-position order.
    function pool(uint256 monId) internal pure returns (uint256[] memory r) {{
{chr(10).join(pools)}
    }}

    /// @notice A species' ability record: kind 0 an inline singleton the kernel registers itself
    ///         (params = the legacy lifecycle steps), kind 1 a kit call at switch-in, kind 2 none.
    function ability(uint256 monId) internal pure returns (uint256) {{
{chr(10).join(ability_lines)}
        return {hex(record(KIND_EMPTY, 0))};
    }}

    /// @notice Species ids (rows of the current roster, row id = mon id).
    uint256 internal constant SPECIES = {SPECIES_SLOTS};

    /// @notice A species' base STATIC_S word (facet 0): base stats from drool/mons.csv, base stamina,
    ///         types, mon id and ability record.
    function baseStatic(uint256 monId) internal pure returns (uint256) {{
{chr(10).join(base_lines)}
        return 0;
    }}

    /// @notice The current roster's rows section (RosterLib.encode): row id = mon id, every species'
    ///         base row and full pool. Publish it with the KitBundle runtime as a roster version
    ///         (CleanroomCatalog.publishRoster); the registry maps mon ids onto it.
    function roster() internal pure returns (bytes memory) {{
        uint256[] memory baseS = new uint256[](SPECIES);
        uint256[][] memory pools = new uint256[][](SPECIES);
        for (uint256 id; id < SPECIES; ++id) {{
            baseS[id] = baseStatic(id);
            pools[id] = pool(id);
        }}
        return RosterLib.encode(baseS, pools);
    }}
}}
"""
    open(os.path.join(ROOT, "src/cleanroom/RosterData.sol"), "w").write(sol)


KIT_ID_RE = re.compile(r"^\s*uint256 internal constant ([A-Z][A-Z0-9_]*) = (\d+);", re.M)


def kit_ids():
    """(kit id, contract name, resolver) for every kit: kit 0 is StatusKit; the plain-integer
    constants of kits/KitIds.sol name the rest (GHOULIATH = 1 -> GhouliathKit, _resolveGhouliath)."""
    src = open(os.path.join(ROOT, "src/cleanroom/kits/KitIds.sol")).read()
    kits = [(0, "StatusKit", "_resolveStatus")]
    for name, kid in KIT_ID_RE.findall(src):
        title = name.title().replace("_", "")
        kits.append((int(kid), title + "Kit", "_resolve" + title))
    ids = [k for k, _, _ in kits]
    if len(set(ids)) != len(ids):
        raise SystemExit("duplicate kit id in KitIds.sol")
    for _, contract, resolver in kits:
        path = os.path.join(ROOT, "src/cleanroom/kits", contract + ".sol")
        text = open(path).read()
        if f"abstract contract {contract} is KitBase" not in text or f"function {resolver}(uint256 c, Out memory o)" not in text:
            raise SystemExit(f"{path}: expected `abstract contract {contract} is KitBase` with {resolver}(uint256 c, Out memory o)")
    return sorted(kits)


def dispatch(by_id, lo, hi, indent, open_top):
    """A binary decision tree over kit ids [lo, hi]: `k < mid` splits, so a call pays
    ceil(log2(hi - lo + 1)) comparisons. Ids without a kit revert. Only the rightmost path is open
    above (open_top: k may exceed hi), so only its leaf pays an equality check."""
    pad = "    " * indent
    if lo == hi:
        if lo not in by_id:
            return [f"{pad}revert UnknownKit(k);"]
        if not open_top:
            return [f"{pad}{by_id[lo]}(c, o);"]
        return [f"{pad}if (k == {lo}) {{", f"{pad}    {by_id[lo]}(c, o);", f"{pad}}} else {{",
                f"{pad}    revert UnknownKit(k);", f"{pad}}}"]
    mid = (lo + hi + 1) // 2
    return ([f"{pad}if (k < {mid}) {{"] + dispatch(by_id, lo, mid - 1, indent + 1, False) + [f"{pad}}} else {{"]
            + dispatch(by_id, mid, hi, indent + 1, open_top) + [f"{pad}}}"])


def write_bundle():
    kits = kit_ids()
    by_id = {k: r for k, _, r in kits}
    top = max(by_id)
    imports = "\n".join(f'import {{{c}}} from "./{c}.sol";' for _, c, _ in sorted(kits, key=lambda x: x[1]))
    bases = "".join(f"\n    {c}," for _, c, _ in kits)[:-1] + "\n"
    body = "\n".join(dispatch(by_id, 0, top, 3, True))
    sol = f"""// SPDX-License-Identifier: AGPL-3.0
// Generated by processing/cleanroom/generateRoster.py from kits/KitIds.sol. Do not edit.
pragma solidity ^0.8.0;

import {{Cmd}} from "../Cmd.sol";
{imports}

/// @title KitBundle
/// @notice The current kit bundle: every kit in one contract, dispatched on the CALL word's kit id
///         (Cmd.callKit, which the kernel sets from the mechanic id). A roster version is this
///         contract's runtime code followed by its rows (CleanroomCatalog.publishRoster), so a battle
///         reaches the kits and rows of its pinned version through one account. A kit upgrade adds the
///         new kit code under a new kit id to a new bundle; versions already published keep theirs.
contract KitBundle is{bases}{{
    error UnknownKit(uint256 kitId);

    function _resolve(uint256 c, Out memory o) internal view virtual override {{
        unchecked {{
            uint256 k = Cmd.callKit(c);
{body}
        }}
    }}
}}
"""
    open(os.path.join(ROOT, "src/cleanroom/kits/KitBundle.sol"), "w").write(sol)


if __name__ == "__main__":
    main()
    write_bundle()
