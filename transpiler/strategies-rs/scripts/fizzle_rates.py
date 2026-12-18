#!/usr/bin/env python3
"""Fizzle rates per pilot from `bench --fizzle` audits (standard library only).

    python3 scripts/fizzle_rates.py audit.tsv [more.tsv ...] [--top N] [--pilot NAME]

Each audit line is one side's free decision: `game turn side pilot slot:mon:action:verdict ...`
(`fizzle::Audit`). A decision is dead when any of its slots played a dead move. Verdicts: `-` live,
`P` a rest at full stamina (reported, never dead), and for a dead move its cause: `D` it acted and
changed nothing, `K` it fell before acting, `Z` it was asleep / zapped or put to sleep first, `T`
its target fell before it landed (in doubles mostly to the ally's hit), then
`:1` when the decider could have seen it (the personas' own check with the seat's information) or
`:0` when only the opponent's actual action made it dead. `seen/1k` counts decisions with a
seen-dead move: what the personas' check removes. Rates are per 1,000 decisions; the top list
names the dead moves by mon and move (`*` = seen).
"""

import csv
import os
import sys
from collections import Counter, defaultdict


def mon_names():
    root = os.environ.get("CHOMP_ROOT", os.path.join(os.path.dirname(__file__), "..", "..", ".."))
    with open(os.path.join(root, "drool", "mons.csv"), newline="") as f:
        return {int(r["Id"]): r["Name"] for r in csv.DictReader(f)}


def main(argv):
    top, only, paths = 8, None, []
    it = iter(argv)
    for a in it:
        if a == "--top":
            top = int(next(it))
        elif a == "--pilot":
            only = next(it)
        else:
            paths.append(a)
    names = mon_names()
    dec = Counter()
    dead = Counter()
    cause = defaultdict(Counter)
    passes = Counter()
    seen = Counter()
    which = defaultdict(Counter)
    for p in paths:
        with open(p) as f:
            for line in f:
                cols = line.rstrip("\n").split("\t")
                pilot = cols[3]
                if only and pilot != only:
                    continue
                dec[pilot] += 1
                any_dead = any_seen = False
                for slot in cols[4:]:
                    parts = slot.split(":")
                    mon, action, v = parts[1], parts[2], parts[3]
                    s = len(parts) > 4 and parts[4] == "1"
                    if v == "P":
                        passes[pilot] += 1
                    elif v in "DKZT":
                        any_dead = True
                        any_seen |= s
                        cause[pilot][v] += 1
                        which[pilot][(names.get(int(mon), mon), action, v + ("*" if s else ""))] += 1
                dead[pilot] += any_dead
                seen[pilot] += any_seen
    print(f"{'pilot':>24} {'decisions':>9} {'dead/1k':>8} {'seen/1k':>8} {'D':>6} {'K':>6} {'Z':>6} {'T':>6} {'idle rest/1k':>12}")
    for pilot in sorted(dec, key=lambda k: -dead[k] / dec[k]):
        n = dec[pilot]
        k = 1000.0 / n
        c = cause[pilot]
        print(f"{pilot:>24} {n:>9} {dead[pilot] * k:>8.2f} {seen[pilot] * k:>8.2f} {c['D'] * k:>6.2f} {c['K'] * k:>6.2f} {c['Z'] * k:>6.2f} {c['T'] * k:>6.2f} {passes[pilot] * k:>12.2f}")
    if top:
        for pilot in sorted(dec):
            if not which[pilot]:
                continue
            items = ", ".join(f"{m} {a} ({v}) {c}" for (m, a, v), c in which[pilot].most_common(top))
            print(f"  {pilot}: {items}")


if __name__ == "__main__":
    main(sys.argv[1:])
