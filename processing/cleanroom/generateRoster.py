"""Generate src/cleanroom/RosterData.sol: clean-room move and ability records for every species, from
drool/moves.csv and drool/abilities.csv (the sources of truth), in the CSV order the legacy deploy
scripts use.

Mechanic id = kit id (mon id + 1) << 6 | local id. Moves take local ids 1..n in CSV order; the
ability takes n + 1. Kit 0 is the kernel's built-in set (statuses: id = status class).

Move record kinds: 0 in-lane attack (a move with a .json file: packed, no code); 1 kit mechanic.
Priority 7 and stamina 7 mean dynamic (MoveOrder / MoveStamina hooks).

Ability record kinds: 0 a legacy inline singleton-local ability (the kernel registers the instance
itself, with the legacy steps); 1 a kit call at switch-in; 2 none.

Species table (compact team descriptors, TeamDescLib), as branch trees (one comparison per key bit):
per species id the base STATIC_S word (base stats from drool/mons.csv, base stamina, types, mon id,
ability record) and the pool as two words of four records; per (species, facet) the STATIC_S word
with the facet folded in, precomputed with the Facets.sol formula (test/cleanroom/TeamDescLib.t.sol
checks it against the registry); and every species' base stamina as one packed nibble constant."""
import csv
import os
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
SPECIES_SLOTS = 16  # table size: a power of two, one branch level per bit
FACET_SLOTS = 16  # facet ids 0-12, padded to a power of two
TOTAL_FACETS = 12
# Facets.sol: facet f in 1..12 boosts group (f-1)//3 and nerfs group (f-1)%3, skipping the boost group;
# boost / cost percent 5 / 5, but a speed boost costs 10. Deltas truncate per stat, from the base.
FACET_GROUPS = [["HP"], ["Attack", "SpecialAttack"], ["Defense", "SpecialDefense"], ["Speed"]]
STATS = ["HP", "Attack", "Defense", "SpecialAttack", "SpecialDefense", "Speed"]


def faceted(row, facet):
    """A species' stats with facet `facet` folded in (Facets._computeFacetDelta +
    GachaTeamRegistry._applyFacetToStats)."""
    st = {k: int(row[k]) for k in STATS}
    if facet == 0:
        return st
    idx = facet - 1
    boost, off = idx // 3, idx % 3
    nerf = off if off < boost else off + 1
    cost = 10 if boost == 3 else 5
    base = dict(st)
    for k in FACET_GROUPS[boost]:
        st[k] += base[k] * 5 // 100
    for k in FACET_GROUPS[nerf]:
        st[k] -= base[k] * cost // 100
    return st


def static_s(row, ability, facet=0):
    """FrameLib.packStaticS of a species with a facet folded into its stats."""
    t2 = row["Type2"]
    type1 = TYPE_INDEX[row["Type1"]]
    type2 = TYPE_INDEX["None"] if t2 == "NA" else TYPE_INDEX[t2]
    st = faceted(row, facet)
    return (st["HP"] | (st["Attack"] << 14) | (st["Defense"] << 26) | (st["SpecialAttack"] << 38)
            | (st["SpecialDefense"] << 50) | (st["Speed"] << 64) | (BASE_STAMINA << 76) | (type1 << 80)
            | (type2 << 84) | (int(row["Id"]) << 88) | (ability << 128))


def tree(key, leaves, lo, hi, indent):
    """Nested ifs over key in [lo, hi): `leaves[k]` is the body for key k (missing keys emit nothing, so
    their outputs stay zero). A lookup costs log2(hi - lo) comparisons."""
    pad = " " * indent
    if not any(k in leaves for k in range(lo, hi)):
        return ""
    if hi - lo == 1:
        return "".join(f"{pad}{line}\n" for line in leaves[lo])
    mid = (lo + hi) // 2
    left = tree(key, leaves, lo, mid, indent + 4)
    right = tree(key, leaves, mid, hi, indent + 4)
    if not right:
        return f"{pad}if ({key} < {mid}) {{\n{left}{pad}}}\n"
    if not left:
        return f"{pad}if ({key} >= {mid}) {{\n{right}{pad}}}\n"
    return f"{pad}if ({key} < {mid}) {{\n{left}{pad}}} else {{\n{right}{pad}}}\n"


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
    species = {}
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
        assert len(recs) <= 8, f"{mon}: more than eight pool moves"
        words = [0, 0]
        for i, x in enumerate(recs):
            words[i >> 2] |= x << ((i & 3) << 6)
        species[mon_id] = (mon_rows[mon_id], rec, words[0], words[1], mon)
    stamina = sum(BASE_STAMINA << (4 * i) for i in species)
    base_leaves = {i: [f"// {m}", f"s = {hex(static_s(row, a))};", f"p0 = {hex(p0)};"] + ([f"p1 = {hex(p1)};"] if p1 else [])
                   for i, (row, a, p0, p1, m) in species.items()}
    pool_leaves = {i: [f"// {m}", f"p0 = {hex(p0)};"] + ([f"p1 = {hex(p1)};"] if p1 else [])
                   for i, (row, a, p0, p1, m) in species.items()}
    static_leaves = {(i * FACET_SLOTS) | f: [f"s = {hex(static_s(row, a, f))}; // {m}, facet {f}"]
                     for i, (row, a, p0, p1, m) in species.items() for f in range(TOTAL_FACETS + 1)}
    sol = f"""// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

// Auto-generated by processing/cleanroom/generateRoster.py from drool/moves.csv and drool/abilities.csv;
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

    /// @notice Species ids the table covers (ids at or past it, or without a row, decode as zero words).
    uint256 internal constant SPECIES = {SPECIES_SLOTS};

    /// @notice Every species' base stamina, one nibble per id.
    uint256 internal constant BASE_STAMINA = {hex(stamina)};

    /// @notice A species' base STATIC_S word (base stats, base stamina, types, mon id, ability record)
    ///         and its pool records, four per word in pool-position order.
    function species(uint256 id) internal pure returns (uint256 s, uint256 p0, uint256 p1) {{
{tree("id", base_leaves, 0, SPECIES_SLOTS, 8).rstrip()}
    }}

    /// @notice A species' pool records, four per word in pool-position order.
    function poolWords(uint256 id) internal pure returns (uint256 p0, uint256 p1) {{
{tree("id", pool_leaves, 0, SPECIES_SLOTS, 8).rstrip()}
    }}

    /// @notice The STATIC_S word of species `id` with facet `facet` (0-12) folded into its stats: the
    ///         registry's facet fold, precomputed (TeamDescLib). Zero past the table.
    function staticS(uint256 id, uint256 facet) internal pure returns (uint256 s) {{
        uint256 k = (id << 4) | facet;
{tree("k", static_leaves, 0, SPECIES_SLOTS * FACET_SLOTS, 8).rstrip()}
    }}
}}
"""
    open(os.path.join(ROOT, "src/cleanroom/RosterData.sol"), "w").write(sol)


if __name__ == "__main__":
    main()
