#!/usr/bin/env python3
"""Persona trajectory metrics over `bench --events` logs (notes/PERSONAS.md, "Measuring").

A run is a persona and its base search playing the same drafts, plus the base again on another
`--seed-base` (the floor: how far two runs of the same pilot drift apart by chance):

    bench --bot hexer --vs search-shipped,greedy,heuristic --info cand --games 300 --events cand.jsonl
    bench --bot search-shipped --vs search-shipped,greedy,heuristic --info cand --games 300 --events base.jsonl
    bench --bot search-shipped --vs ... --seed-base 20000 --events floor.jsonl

    persona_metrics.py cand.jsonl base.jsonl floor.jsonl              # a persona vs its base
    persona_metrics.py --pair a.jsonl b.jsonl [b_floor.jsonl]        # two personas: redundant?

Doubles logs (`--mode doubles`, base `doubles-sparse-shipped`) are recognised from the log and add
the doubles families. Games pair across runs by (opponent, draft): the draft is the game's seed
minus the run's first seed, and the candidate sits on p1 for even drafts and p0 for odd ones, as
`bench` seats it. Standard library only.

Families, each candidate vs base. A free decision is a turn line with turn > 0 and flag 2.

* boards: total-variation distance (TVD) from the floor's abstract boards to the candidate's, at
  free decisions (fields up, each active's status and boost per side, how many opposing mons are
  statused), minus the same from the floor to the base's. The candidate and the base share game
  seeds, so their games start alike; the floor is the reference both are measured from (measured
  against the base directly, a persona that leaves the opening alone reads as LESS distinct than
  the floor). board breadth: distinct signature boards (visited >= 5x the floor's rate and >= 20
  times) reached per game, the candidate's minus the base's.
* combos / combo breadth: the same over consecutive own free actions (move name, switch or rest;
  in doubles each action is the joint of both slots).
* payoff swing: team-HP swing (opposing share lost minus own) over the 5 turns after an own
  non-damaging move. payoff swing (mons): the same in trajlab's units (summed per-mon HP fractions,
  each clipped to [0, 1], so about 4x the team share), the investment turn included. payoff hits: such moves followed within 5 turns by a big hit (40% of an
  opposing mon in one turn, or a KO), per game.
* arc: HP advantage minus the base's, turns 3-7 and 11-15 (a ramping CPU trails early, leads late).
* win: per draft, the candidate's score minus the base's (draws count 1/2).
* doubles: focus fire (both slots hitting the same opposing slot), double switches, pivots (free
  switches per slot decision), ally support (a move aimed at or naming the ally), support
  (non-damaging) moves, double-KO turns, and
  lead pairs that differ from the base's on the same draft (minus the floor's).
* singles: switch and rest rates (per free decision), support / Self / Other moves (shares of own
  moves), repeated actions (the previous free action again), opposing active statused and own
  active boosted (per free decision), and leads that differ from the base's on the same draft
  (minus the floor's). Both modes: game length (turns, per draft) and turn caps (games without a
  winner, per run).
* high-stakes: boards and combos restricted to turns 1-3 before any KO, and in doubles to
  focus-fire-only KO states (the log's `ffko`: an opposing mon only both actives together can KO)
  and to boards with a Rubikid active; `ffko focus` is the share of those states the candidate
  answers by focusing both slots on one target, minus the base's.

Distances get a permutation null (candidate and base games exchanged per draft); means get a paired
bootstrap over drafts. A family is DISTINCT when significant (one-sided p < 0.05, or a 95% interval
excluding 0) and at or above its practical minimum (boards / combos 0.03, breadths 0.25 per game,
swing 0.02, hits 0.25 per game). In pair mode a pair failing both boards and combos is REDUNDANT. Given
B's floor (B on another --seed-base), A is measured against B exactly as a persona against its base;
without it, TVD(A, B) net of the permutation null's mean, which compresses the combos distance
several-fold (a doubles persona distinct from its base on combos can read redundant with it).
"""

import argparse
import csv
import json
import os
import random
import sys
from collections import Counter, defaultdict

MIN = {"boards": 0.03, "combos": 0.03, "board breadth": 0.25, "combo breadth": 0.25,
       "payoff swing": 0.02, "payoff hits": 0.25, "payoff swing (mons)": 0.02}
# Signature boards / combos count raw visits ("visits", the original definition) or the games that
# visit them ("games", --breadth games: one stalled game repeating a combo 280 times cannot make it
# a signature).
BREADTH_BY = "visits"
# Doubles combos are consecutive joint actions ("joint", the original definition) or each slot's
# consecutive actions ("slot", --combos slot: the singles unit; a joint pair is team-specific
# enough that hardly any recurs in 20 games of random drafts).
COMBOS_BY = "joint"
WINDOW = 5
BIG_HIT = 0.40
SIG_RATE, SIG_VISITS = 5.0, 20


def move_classes(root):
    with open(os.path.join(root, "drool", "moves.csv"), newline="") as f:
        return {r["Name"]: r["Class"] for r in csv.DictReader(f)}


def mon_id(root, name):
    with open(os.path.join(root, "drool", "mons.csv"), newline="") as f:
        return next((int(r["Id"]) for r in csv.DictReader(f) if r["Name"] == name), None)


RUBIKID = None  # Rubikid's mon id, read with the move classes


class Game:
    """One game, read from the candidate's seat."""

    def __init__(self, lines, result, classes, first_seed):
        self.draft = result["seed"] - first_seed
        self.me = 1 if self.draft % 2 == 0 else 0
        self.lines = sorted(lines, key=lambda e: e["turn"])
        head = self.lines[0] if self.lines else {"mode": "singles", "pilots": ["?", "?"]}
        self.doubles = head["mode"] == "doubles"
        self.pilot, self.opp = head["pilots"][self.me], head["pilots"][1 - self.me]
        self.winner = result.get("winner")
        self.max_hp = {(s, m["mon"]): m["max_hp"] for s, team in enumerate(result["teams"]) for m in team}
        self.team_hp = [sum(m["max_hp"] for m in team) or 1 for team in result["teams"]]
        self.classes = classes
        self.dbl = Counter()
        self.sgl = Counter()
        self.turns = result.get("turns", 0)
        self.lead = None
        self._derive()

    def damaging(self, a):
        return self.classes.get(a.get("name")) in ("Physical", "Special")

    @staticmethod
    def act(a):
        return "rest" if a.get("rest") else "switch" if "switch" in a else a.get("name", "?")

    def _derive(self):
        me, opp = self.me, 1 - self.me
        self.boards, self.combos, self.early_boards, self.early_combos = [], [], [], []
        self.ffko_boards, self.ffko_combos, self.rubi_boards, self.rubi_combos = [], [], [], []
        self.swings, self.hits, self.invest = [], 0, []
        self.slot_combos, prev_slot = [], {}
        # Per turn: HP lost per side, and whether an opposing mon took a big hit or fell.
        dmg = {}
        for e in self.lines:
            lost, big = [0, 0], any(k["side"] == opp for k in e["kos"])
            for d in e["damage"]:
                cap = self.max_hp.get((d["side"], d["mon"]), 1 << 40)
                d["hp"] = max(-cap, min(cap, d["hp"]))  # overkill runs past 0 (and one bad read reached 71M HP): cap at the mon's max
                lost[d["side"]] += d["hp"]
                big |= d["side"] == opp and d["hp"] >= BIG_HIT * self.max_hp.get((opp, d["mon"]), 1 << 40)
            dmg[e["turn"]] = (lost, big)
        statused = {}  # opposing mon -> its status when last seen active
        hp = list(self.team_hp)
        self.adv = {}
        prev, kos_seen = None, False
        prev_action = None
        for e in self.lines:
            t = e["turn"]
            self.adv[t] = hp[me] / self.team_hp[me] - hp[opp] / self.team_hp[opp]
            for b in e["before"]:
                if b["side"] == opp:
                    statused[b["mon"]] = b["status"]
            mine = sorted((a for a in e["actions"] if a["side"] == me), key=lambda a: a["slot"])
            if t == 0 and self.doubles and mine:
                self.lead = tuple(sorted(a.get("switch", -1) for a in mine))
            elif t == 0 and mine:
                self.lead = (mine[0].get("switch", -1),)
            if t > 0 and e.get("flag", 2) == 2 and mine:
                side = lambda s: tuple(sorted((b["status"], b["boosted"]) for b in e["before"] if b["side"] == s))
                board = (tuple(sorted(e["fields"])), side(me), side(opp), sum(1 for s in statused.values() if s))
                action = tuple(self.act(a) for a in mine)
                self.boards.append(board)
                if prev is not None:
                    self.combos.append((prev, action))
                # High-stakes subsets: the opening at 4v4, focus-fire-only KO states, Rubikid boards.
                for cond, bs, cs in ((t <= 3 and not kos_seen, self.early_boards, self.early_combos),
                                     (me in e.get("ffko", []), self.ffko_boards, self.ffko_combos),
                                     (any(b["mon"] == RUBIKID for b in e["before"]), self.rubi_boards, self.rubi_combos)):
                    if cond:
                        bs.append(board)
                        if prev is not None:
                            cs.append((prev, action))
                prev = action
                for a in mine:
                    if a["slot"] in prev_slot:
                        self.slot_combos.append((prev_slot[a["slot"]], self.act(a)))
                    prev_slot[a["slot"]] = self.act(a)
                for a in mine:
                    if "name" in a and not self.damaging(a):
                        swing, hit = 0.0, False
                        for u in range(t + 1, t + 1 + WINDOW):
                            if u in dmg:
                                lost, big = dmg[u]
                                swing += lost[opp] / self.team_hp[opp] - lost[me] / self.team_hp[me]
                                hit |= big
                        self.swings.append(swing)
                        self.hits += hit
                        self.invest.append(t)
                if self.doubles:
                    self._doubles_rates(mine, e)
                else:
                    self._singles_rates(mine, e, t, action, prev_action)
                prev_action = action
            lost, _ = dmg[t]
            hp[0] -= lost[0]
            hp[1] -= lost[1]
            n_ko = sum(1 for k in e["kos"] if k["side"] == opp)
            if n_ko:
                self.dbl["ko turns"] += 1
                self.dbl["double ko"] += n_ko >= 2
            kos_seen |= bool(e["kos"])
        self.last = max(self.adv) if self.adv else 0
        self.final = hp[me] / self.team_hp[me] - hp[opp] / self.team_hp[opp]
        self._swing_mons(me, opp)

    def _swing_mons(self, me, opp):
        """trajlab's set-up swing: HP in summed per-mon fractions (each mon clipped to [0, 1], so a
        4-mon team spans 0..4), from the start of the investment turn to the start of the turn 5
        turns later (the investment turn included; the end of the game past it)."""
        hp = {k: v for k, v in self.max_hp.items()}
        frac = lambda s: sum(max(0, min(v, self.max_hp[k])) / max(1, self.max_hp[k]) for k, v in hp.items() if k[0] == s)
        at = {}
        for e in self.lines:
            at[e["turn"]] = (frac(me), frac(opp))
            for d in e["damage"]:
                k = (d["side"], d["mon"])
                if k in hp:
                    hp[k] -= d["hp"]
        end = (frac(me), frac(opp))
        self.swings_mons = []
        for t in self.invest:
            (o0, p0), (o1, p1) = at[t], at.get(t + WINDOW, end)
            self.swings_mons.append((p0 - p1) - (o0 - o1))

    def adv_at(self, t):
        """HP advantage (own team share minus opposing) at the start of turn `t`; the final one past
        the game's end."""
        return self.adv.get(t, self.final if t > self.last else 0.0)

    def _singles_rates(self, mine, e, t, action, prev_action):
        """Singles action mix per free decision (added for the singles diversity study)."""
        me, s = self.me, self.sgl
        a = mine[0]
        s["decisions"] += 1
        s["switches"] += "switch" in a
        s["rests"] += bool(a.get("rest"))
        if "name" in a:
            s["moves"] += 1
            s["support"] += not self.damaging(a)
            s["status"] += self.classes.get(a["name"]) == "Other"
            s["self"] += self.classes.get(a["name"]) == "Self"
        s["repeat"] += prev_action is not None and action == prev_action
        opp_active = [b for b in e["before"] if b["side"] != me]
        own_active = [b for b in e["before"] if b["side"] == me]
        s["opp statused"] += bool(opp_active and opp_active[0]["status"])
        s["own boosted"] += bool(own_active and own_active[0]["boosted"])
        s["early"] += t <= 3

    def _doubles_rates(self, mine, e):
        me, d = self.me, self.dbl
        own = {b["slot"]: b["mon"] for b in e["before"] if b["side"] == me}
        d["decisions"] += 1
        d["slot decisions"] += len(mine)
        switches = sum(1 for a in mine if "switch" in a)
        d["switches"] += switches
        d["double switch"] += switches == 2
        moves = [a for a in mine if "name" in a]
        d["moves"] += len(moves)
        d["support"] += sum(1 for a in moves if not self.damaging(a))
        # Ally support: a move aimed at the own side's other slot, or naming the ally (Sanctify).
        ally = lambda a: own.get(1 - a["slot"])
        d["ally"] += sum(1 for a in moves if any(x == 2 * me + 1 - a["slot"] for x in a.get("target", []))
                         or (a.get("names", {}).get("side") == me and a["names"]["mon"] == ally(a)))
        hits = [tuple(a.get("target", [])) for a in mine if self.damaging(a)]
        focus = len(hits) == 2 and hits[0] == hits[1] and len(hits[0]) == 1 and hits[0][0] // 2 != me
        d["focus"] += focus
        if me in e.get("ffko", []):
            d["ffko"] += 1
            d["ffko focus"] += focus


def load(path, classes):
    """A run's games keyed by (opponent, draft)."""
    turns, results, errors = defaultdict(list), {}, 0
    with open(path) as f:
        for line in f:
            e = json.loads(line)
            if "error" in e:
                errors += 1
            elif "turn" in e:
                turns[e["game"]].append(e)
            else:
                results[e["game"]] = e
    if errors:
        print(f"{path}: {errors} errored games skipped", file=sys.stderr)
    first = min(r["seed"] for r in results.values())
    games = {}
    for g, r in results.items():
        gm = Game(turns[g], r, classes, first)
        if COMBOS_BY == "slot" and gm.doubles:
            gm.combos = gm.slot_combos
        games[(gm.opp, gm.draft)] = gm
    return games


def align(*runs):
    """The draft keys every run holds (the candidate's mirror block has no partner and drops out)."""
    keys = set(runs[0])
    for r in runs[1:]:
        keys &= set(r)
    return sorted(keys)


# ── statistics ──────────────────────────────────────────────────────────────────


def tvd(a, b):
    na, nb = sum(a.values()) or 1, sum(b.values()) or 1
    return 0.5 * sum(abs(a.get(k, 0) / na - b.get(k, 0) / nb) for k in set(a) | set(b))


def share(g, field):
    """A game's visits as shares summing to 1: every game weighs the same in a pooled distribution
    (a stalled game repeating one pair for 200 turns would otherwise outweigh a hundred others)."""
    c = Counter(getattr(g, field))
    n = sum(c.values())
    return Counter({k: v / n for k, v in c.items()}) if n else c


def pooled_shares(games, field):
    c = Counter()
    for g in games:
        c.update(share(g, field))
    return c


def pooled(games, field):
    c = Counter()
    for g in games:
        c.update(getattr(g, field))
    return c


def by_draft(keys, per_key):
    """per_key(k) summed per draft: a draft's games against the different opponents share the
    draft and the game seed, so they are not independent, and the draft is the unit every null and
    resample exchanges."""
    groups = defaultdict(Counter)
    for k in keys:
        groups[k[1]].update(per_key(k))
    return [groups[d] for d in sorted(groups)]


def swap_null(xs, ys, stat, obs, perms, rng):
    """One-sided permutation p-value of `obs` = stat(pooled xs, pooled ys), exchanging x and y per
    draft, and the null's mean."""
    total = sum(xs + ys, Counter())
    ge, acc = 0, 0.0
    for _ in range(perms):
        px = Counter()
        for x, y in zip(xs, ys):
            px.update(y if rng.random() < 0.5 else x)
        v = stat(px, total - px)
        ge += v >= obs - 1e-12
        acc += v
    return (ge + 1) / (perms + 1), acc / max(perms, 1)


def distance(keys, C, B, F, field, perms, rng):
    """TVD(C, F) - TVD(B, F), with candidate and base games exchanged per draft for the null. The
    candidate and the base share game seeds, so both are measured against the floor's."""
    f = pooled_shares((F[k] for k in keys), field)
    cs = by_draft(keys, lambda k: share(C[k], field))
    bs = by_draft(keys, lambda k: share(B[k], field))
    stat = lambda c, b: tvd(c, f) - tvd(b, f)
    obs = stat(sum(cs, Counter()), sum(bs, Counter()))
    return obs, swap_null(cs, bs, stat, obs, perms, rng)[0]


def pair_distance(keys, A, Bp, field, perms, rng):
    """TVD(A, B') net of its permutation null's mean (A and B' exchanged per draft), and the p-value.
    The two runs share game seeds, so the null, not a floor run, is their noise level."""
    xs = by_draft(keys, lambda k: share(A[k], field))
    ys = by_draft(keys, lambda k: share(Bp[k], field))
    obs = tvd(sum(xs, Counter()), sum(ys, Counter()))
    p, null = swap_null(xs, ys, tvd, obs, perms, rng)
    return obs - null, p


def bootstrap(stat, rows, boots, rng):
    """stat(rows) and its 95% percentile interval, resampling drafts (rows are per draft)."""
    n = len(rows)
    reps = sorted(stat([rows[rng.randrange(n)] for _ in range(n)]) for _ in range(boots))
    return stat(rows), (reps[int(0.025 * boots)], reps[int(0.975 * boots) - 1])


def mean_diff(keys, value, boots, rng):
    """The mean of value(k) over games, resampling drafts."""
    rows = [(c["v"], c["n"]) for c in by_draft(keys, lambda k: {"v": value(k), "n": 1})]
    return bootstrap(lambda vs: sum(v for v, _ in vs) / sum(n for _, n in vs), rows, boots, rng)


def ratio_diff(keys, X, Y, num, den, boots, rng):
    """sum num / sum den over X's games minus the same over Y's, resampling drafts."""
    rows = [(c["a"], c["b"], c["c"], c["d"]) for c in by_draft(keys, lambda k: {"a": num(X[k]), "b": den(X[k]), "c": num(Y[k]), "d": den(Y[k])})]

    def stat(vs):
        return sum(v[0] for v in vs) / (sum(v[1] for v in vs) or 1) - sum(v[2] for v in vs) / (sum(v[3] for v in vs) or 1)

    return bootstrap(stat, rows, boots, rng)


def signature(keys, C, B, field):
    """What C visits >= SIG_RATE x as often as B (same drafts) and >= SIG_VISITS times (or in that
    many games, under BREADTH_BY = "games")."""
    if BREADTH_BY == "games":
        c, b = Counter(), Counter()
        for k in keys:
            c.update(set(getattr(C[k], field)))
            b.update(set(getattr(B[k], field)))
    else:
        c, b = pooled((C[k] for k in keys), field), pooled((B[k] for k in keys), field)
    return {x for x, n in c.items() if n >= SIG_VISITS and n >= SIG_RATE * b.get(x, 0)}


def breadth(keys, C, B, F, field, boots, rng):
    """Signature visits per game: the candidate's (against the floor) minus the base's (likewise)."""
    sc, sb = signature(keys, C, F, field), signature(keys, B, F, field)
    return mean_diff(keys, lambda k: len(set(getattr(C[k], field)) & sc) - len(set(getattr(B[k], field)) & sb), boots, rng)


def score(g):
    return 0.5 if g.winner is None else float(g.winner == g.me)


# ── report ──────────────────────────────────────────────────────────────────────


def row(name, obs, p=None, ci=None, unit=""):
    sig = (p is not None and p < 0.05) or (ci is not None and (ci[0] > 0 or ci[1] < 0))
    distinct = name in MIN and sig and obs >= MIN[name]
    tail = f"p={p:.3f}" if p is not None else f"[{ci[0]:+.3f}, {ci[1]:+.3f}]"
    floor = f"(min {MIN[name]})" if name in MIN else ""
    mark = "DISTINCT" if distinct else ("sig" if sig else "")
    return {"family": name, "value": obs, "p": p, "ci": ci, "distinct": distinct, "significant": sig,
            "text": f"  {name:<32} {obs:+.3f}{unit:<6} {tail:<20} {floor:<11} {mark}"}


def single(args, classes):
    rng = random.Random(args.seed)
    C, B, F = (load(p, classes) for p in (args.cand, args.base, args.floor))
    keys = align(C, B, F)
    doubles = any(g.doubles for g in C.values())
    print(f"{C[keys[0]].pilot} vs {B[keys[0]].pilot}: {len(keys)} drafts ({'doubles' if doubles else 'singles'})")
    rows = []
    subsets = [("early", "early")] + ([("ffko", "ffko"), ("rubikid", "rubi")] if doubles else [])
    for name, field in [("boards", "boards"), ("combos", "combos")] + [(f"{n} {f}", f"{p}_{f}") for n, p in subsets for f in ("boards", "combos")]:
        obs, p = distance(keys, C, B, F, field, args.perms, rng)
        rows.append(row(name, obs, p=p))
    for name, field in (("board breadth", "boards"), ("combo breadth", "combos")):
        obs, ci = breadth(keys, C, B, F, field, args.boots, rng)
        rows.append(row(name, obs, ci=ci, unit="/game"))
    obs, ci = ratio_diff(keys, C, B, lambda g: sum(g.swings), lambda g: len(g.swings), args.boots, rng)
    rows.append(row("payoff swing", obs, ci=ci))
    obs, ci = mean_diff(keys, lambda k: C[k].hits - B[k].hits, args.boots, rng)
    rows.append(row("payoff hits", obs, ci=ci, unit="/game"))
    obs, ci = ratio_diff(keys, C, B, lambda g: sum(g.swings_mons), lambda g: len(g.swings_mons), args.boots, rng)
    rows.append(row("payoff swing (mons)", obs, ci=ci))
    adv = lambda k, ts: sum(C[k].adv_at(t) - B[k].adv_at(t) for t in ts) / len(ts)
    early, late = range(3, 8), range(11, 16)
    for name, value in (("arc 3-7", lambda k: adv(k, early)), ("arc 11-15", lambda k: adv(k, late)),
                        ("arc late-early", lambda k: adv(k, late) - adv(k, early))):
        obs, ci = mean_diff(keys, value, args.boots, rng)
        rows.append(row(name, obs, ci=ci))
    obs, ci = mean_diff(keys, lambda k: score(C[k]) - score(B[k]), args.boots, rng)
    rows.append(row("win", obs, ci=ci))
    for opp in sorted({k[0] for k in keys}):
        sub = [k for k in keys if k[0] == opp]
        obs, ci = mean_diff(sub, lambda k: score(C[k]) - score(B[k]), args.boots, rng)
        rows.append(row(f"win vs {opp}", obs, ci=ci))
    if doubles:
        for name, num, den in (("focus fire", "focus", "decisions"), ("double switch", "double switch", "decisions"),
                               ("pivot", "switches", "slot decisions"), ("ally support", "ally", "moves"),
                               ("support moves", "support", "moves"), ("double-KO turns", "double ko", "ko turns"),
                               ("ffko focus", "ffko focus", "ffko")):
            obs, ci = ratio_diff(keys, C, B, lambda g, n=num: g.dbl[n], lambda g, d=den: g.dbl[d], args.boots, rng)
            rows.append(row(name, obs, ci=ci))
        obs, ci = mean_diff(keys, lambda k: (C[k].lead != B[k].lead) - (F[k].lead != B[k].lead), args.boots, rng)
        rows.append(row("lead pair differs", obs, ci=ci))
    else:
        for name, num, den in (("switch rate", "switches", "decisions"), ("rest rate", "rests", "decisions"),
                               ("support moves", "support", "moves"), ("self moves", "self", "moves"),
                               ("other moves", "status", "moves"), ("repeat action", "repeat", "decisions"),
                               ("opp statused", "opp statused", "decisions"), ("own boosted", "own boosted", "decisions")):
            obs, ci = ratio_diff(keys, C, B, lambda g, n=num: g.sgl[n], lambda g, d=den: g.sgl[d], args.boots, rng)
            rows.append(row(name, obs, ci=ci))
        obs, ci = mean_diff(keys, lambda k: (C[k].lead != B[k].lead) - (F[k].lead != B[k].lead), args.boots, rng)
        rows.append(row("lead differs", obs, ci=ci))
    obs, ci = mean_diff(keys, lambda k: C[k].turns - B[k].turns, args.boots, rng)
    rows.append(row("game length", obs, ci=ci, unit="turns"))
    caps = [sum(1 for k in keys if R[k].winner is None) for R in (C, B, F)]
    print(f"  turn caps (no winner): candidate {caps[0]}, base {caps[1]}, floor {caps[2]} of {len(keys)} games")
    print("\n".join(r["text"] for r in rows))
    fams = [r["family"] for r in rows if r["distinct"]]
    print(f"distinct families: {', '.join(fams) or 'none'}")
    return rows


def pair(args, classes):
    rng = random.Random(args.seed)
    A, Bp = (load(p, classes) for p in (args.cand, args.base))
    if args.floor:
        # B's own floor: A is measured against B exactly as a persona against its base.
        F = load(args.floor, classes)
        keys = align(A, Bp, F)
        print(f"{A[keys[0]].pilot} vs {Bp[keys[0]].pilot}: {len(keys)} drafts, from B's floor")
        dist = lambda name: distance(keys, A, Bp, F, name, args.perms, rng)
    else:
        keys = align(A, Bp)
        print(f"{A[keys[0]].pilot} vs {Bp[keys[0]].pilot}: {len(keys)} drafts, net of the null's mean")
        dist = lambda name: pair_distance(keys, A, Bp, name, args.perms, rng)
    rows = []
    for name in ("boards", "combos"):
        obs, p = dist(name)
        rows.append(row(name, obs, p=p))
    print("\n".join(r["text"] for r in rows))
    print("REDUNDANT" if not any(r["distinct"] for r in rows) else "distinct")
    return rows


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("cand", help="the persona's run (pair mode: persona A)")
    ap.add_argument("base", help="the base search's run on the same drafts (pair mode: persona B)")
    ap.add_argument("floor", nargs="?", help="the base on another --seed-base (not in pair mode)")
    ap.add_argument("--pair", action="store_true", help="test two personas against each other")
    ap.add_argument("--perms", type=int, default=500, help="permutations per distance (default 500)")
    ap.add_argument("--boots", type=int, default=1000, help="bootstrap resamples per mean (default 1000)")
    ap.add_argument("--seed", type=int, default=1)
    ap.add_argument("--json", help="also write the rows here")
    ap.add_argument("--combos", choices=["joint", "slot"], default="joint",
                    help="doubles combos: consecutive joint actions (default) or each slot's consecutive actions")
    ap.add_argument("--breadth", choices=["visits", "games"], default="visits",
                    help="count signature boards / combos by raw visits (default) or by games visiting them")
    ap.add_argument("--root", default=os.environ.get("CHOMP_ROOT", "."), help="repo root, for drool/moves.csv")
    args = ap.parse_args()
    classes = move_classes(args.root)
    global BREADTH_BY, COMBOS_BY
    BREADTH_BY, COMBOS_BY = args.breadth, args.combos
    global RUBIKID
    RUBIKID = mon_id(args.root, "Rubikid")
    if not args.pair and not args.floor:  # noqa: the floor is optional only in pair mode
        ap.error("a candidate run takes CAND BASE FLOOR")
    rows = pair(args, classes) if args.pair else single(args, classes)
    if args.json:
        with open(args.json, "w") as f:
            json.dump([{k: v for k, v in r.items() if k != "text"} for r in rows], f, indent=1)


if __name__ == "__main__":
    main()
