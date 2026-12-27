#!/usr/bin/env python3
"""Print the current move economy (what a stamina buys) from drool/*.csv.

Regenerates the tables docs/move-economy.md summarizes, so the baseline tracks the live meta.

    python3 processing/moveEconomy.py            # curve + per-cost listing + type coverage
    python3 processing/moveEconomy.py --curve    # damage curve only
"""

import argparse
import csv
import statistics
import sys
from collections import Counter, defaultdict
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
TYPES = ["Yin", "Yang", "Earth", "Liquid", "Fire", "Metal", "Ice", "Nature", "Lightning",
         "Faith", "Air", "Math", "Cyber", "Cosmic"]


def load(name):
    with open(ROOT / "drool" / name, newline="") as f:
        return list(csv.DictReader(f))


def is_num(v):
    return v.lstrip("-").isdigit()


def tags(r):
    """Short flags for things that make a row deviate from the plain curve."""
    out = []
    if r["Accuracy"] != "100":
        out.append(f"acc {r['Accuracy']}")
    if r["Priority"] not in ("0", ""):
        out.append(f"prio {int(r['Priority']):+d}" if is_num(r["Priority"]) else f"prio {r['Priority']}")
    if r["UnlockLevel"] not in ("0", ""):
        out.append(f"unlock L{r['UnlockLevel']}")
    if r["Constants"]:
        out.append(r["Constants"])
    return ", ".join(out)


def curve(moves):
    print("## Damage curve (power > 0, fixed cost)\n")
    print("| Cost | n | min | median | max | median power/stamina |")
    print("|---|---|---|---|---|---|")
    by_cost = defaultdict(list)
    for r in moves:
        if is_num(r["Stamina"]) and is_num(r["Power"]) and int(r["Power"]) > 0:
            by_cost[int(r["Stamina"])].append(int(r["Power"]))
    for cost in sorted(by_cost):
        p = by_cost[cost]
        med = statistics.median(p)
        pps = f"{med / cost:.0f}" if cost else "free"
        print(f"| {cost} | {len(p)} | {min(p)} | {med:g} | {max(p)} | {pps} |")
    print()


def listing(moves):
    print("## Moves by cost\n")
    key = lambda r: (int(r["Stamina"]) if is_num(r["Stamina"]) else 99, r["Class"], r["Name"])
    cost = None
    for r in sorted(moves, key=key):
        if r["Stamina"] != cost:
            cost = r["Stamina"]
            print(f"\n### Cost {cost}\n")
            print("| Move | Mon | Power | Type | Class | Flags | Effect |")
            print("|---|---|---|---|---|---|---|")
        desc = r["DevDescription"].replace("|", "/").replace("\n", " ")
        print(f"| {r['Name']} | {r['Mon']} | {r['Power']} | {r['Type']} | {r['Class']} | {tags(r)} | {desc} |")
    print()


def coverage(moves, mons):
    print("## Type coverage\n")
    mon_types = Counter(t for m in mons for t in (m["Type1"], m["Type2"]) if t not in ("NA", ""))
    atk_types = Counter(r["Type"] for r in moves
                        if r["Class"] in ("Physical", "Special") and r["Power"] != "0")
    print("| Type | mons | attacking moves |")
    print("|---|---|---|")
    for t in sorted(TYPES, key=lambda t: (mon_types[t], atk_types[t])):
        print(f"| {t} | {mon_types[t]} | {atk_types[t]} |")
    print()


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--curve", action="store_true", help="damage curve only")
    args = ap.parse_args()
    moves, mons = load("moves.csv"), load("mons.csv")
    print(f"# Move economy snapshot: {len(moves)} moves, {len(mons)} mons\n")
    curve(moves)
    if not args.curve:
        listing(moves)
        coverage(moves, mons)


if __name__ == "__main__":
    sys.exit(main())
