#!/usr/bin/env python3
"""Novelty of a pilot's games under the field: rare BOARD STATES and rare MOVE COMBINATIONS, over
bench --events round-robin logs (standard library only).

A pilot's decisions are its free decisions (turn > 0, both sides acting), read from the candidate's
seat (seat 1 on even drafts, seat 0 on odd ones, as bench seats it).

Axes (--axis):
  states  the board at each decision, abstracted to
              phase       turns 1-3 / 4-8 / 9-15 / 16+
              live        own / opposing live mons
              hp          own / opposing team HP share in thirds
              hurt        own / opposing live mons under a third of their HP: 0 / 1 / 2+
              afflicted   own / opposing live mons whose last seen status is burn..zap: 0 / 1 / 2+
              field       any battlefield effect up
              boosted     own / opposing active(s) net boosted (doubles: either)
              stamina     own / opposing active stamina <= 1 / 2-3 / 4+ (doubles: the lower)
          scored on a projection ("board": phases 9+ merged, live counts as a KO lead clipped to +-2,
          low-stamina flags). src/texture.rs reads the same abstraction from the Engine; --tables prints
          its rarity tables per view (tempo, health, status, effects).
  lines   a mon's two-turn line: its action at the previous own free decision and at this one,
          while it stayed in front (action = move name, switch or rest).
  joints  doubles: the two slots' (mon, action) pair on the same turn.

--mirror=BASE scores each log against BASE alone (the shipped search mirror on the same drafts),
cross-fitted: a game on draft d is scored against BASE's games on the drafts of the other folds
(draft % 5). It adds the paired win (points, draws 1/2). This is the promoted roster's measure
(notes/PERSONAS.md, "Evaluating a persona"); pass the floor (the mirror on another --seed-base) as
one of the logs: its numbers are the noise.

--field=FILE scores against the FIELD instead: every reference pilot listed in FILE (one log per
line, the round-robin pilots of the mode), each pilot one equal share and each game one equal share
of its pilot, the log's own pilot left out, cross-fitted the same way, paired against --base (the
shipped search on the same drafts; default: the shipped search's log in FILE).

  surprise    game-weighted mean of -ln p, nats (p floored at 1e-5); d_surprise: paired per
              (opponent, draft) game against the base, bootstrap over drafts
  tail        share of decisions in the field's tail: its rarest states, together 10% of its mass
  pairing     combinations whose two parts are each familiar (>= 0.1% of the combinations):
              -ln p(pair) + ln p(first) + ln p(second), paired against the base; novel pairings of
              familiar moves score high, a single rare move does not count

Usage:
  state_novelty.py s|d --mirror=BASE [--axis=states|lines|joints] floor.jsonl cand.jsonl ...
  state_novelty.py s|d --field=FILE [--base=LOG] [--axis=states|lines|joints] cand.jsonl ...
  state_novelty.py s|d --field=FILE --tables       the rarity tables of src/texture.rs
  state_novelty.py s|d --field=FILE --pair-tables  the pair tables of src/pairing.rs
"""
import json, math, os, random, sys
from collections import Counter, defaultdict

P_FLOOR = 1e-5
STATUSED = range(1, 6)


def ref_logs(field_file):
    """pilot -> reference log path."""
    out = {}
    for line in open(field_file):
        path = line.strip()
        if path:
            out[pilot_of_path(path)] = path
    return out


def pilot_of_path(path):
    """The candidate pilot of a log (the seat-1 pilot of its first game)."""
    with open(path) as f:
        for line in f:
            e = json.loads(line)
            if e.get("turn") == 0:
                return e["pilots"][1]
    raise SystemExit(f"{path}: no games")


def band3(x):
    return 0 if x < 1 / 3 else 1 if x < 2 / 3 else 2


def c2(n):
    return min(n, 2)


def stam(v):
    return 0 if v <= 1 else 1 if v <= 3 else 2


def phase(t):
    return 0 if t <= 3 else 1 if t <= 8 else 2 if t <= 15 else 3


def extract(path):
    """Per game: key (opp, draft), win, decided, turns, and per free decision its board state, its
    mons' two-turn lines and (doubles) its joint."""
    turns, results = defaultdict(list), {}
    with open(path) as f:
        for line in f:
            e = json.loads(line)
            if "error" in e:
                continue
            (turns[e["game"]].append(e) if "turn" in e else results.__setitem__(e["game"], e))
    first = min(r["seed"] for r in results.values())
    games = {}
    for g, r in results.items():
        draft = r["seed"] - first
        me = 1 if draft % 2 == 0 else 0
        opp = 1 - me
        ls = sorted(turns[g], key=lambda e: e["turn"])
        if not ls:
            continue
        key = (ls[0]["pilots"][opp], draft)
        pilot = ls[0]["pilots"][me]
        mx = {(s, m["mon"]): m["max_hp"] for s, t in enumerate(r["teams"]) for m in t}
        tot = [sum(m["max_hp"] for m in t) or 1 for t in r["teams"]]
        cur = dict(mx)
        dead = set()
        status = {}
        states, lines, joints = [], [], []
        prev_act = {}  # slot -> (mon, action) at the previous own free decision
        for e in ls:
            t = e["turn"]
            for b in e["before"]:
                status[(b["side"], b["mon"])] = b["status"]
            mine = [a for a in e["actions"] if a["side"] == me]
            if t > 0 and e["flag"] == 2 and mine:
                # Move combinations: a mon's two-turn line (its action at the previous own free
                # decision and this one, while it stayed in front) and, in doubles, the slots' joint.
                front = {b["slot"]: b["mon"] for b in e["before"] if b["side"] == me}
                now = {}
                for a in mine:
                    act = "rest" if a.get("rest") else "switch" if "switch" in a else a.get("name", "?")
                    mon = front.get(a.get("slot", 0))
                    now[a.get("slot", 0)] = (mon, act)
                    pm = prev_act.get(a.get("slot", 0))
                    if pm and pm[0] == mon:
                        lines.append((mon, pm[1], act))
                if len(now) == 2:
                    joints.append(tuple(sorted(now.values(), key=str)))
                prev_act = now
                share = [sum(v for (s, _), v in cur.items() if s == side) / tot[side] for side in (0, 1)]
                live = [[m for (s, m) in mx if s == side and (s, m) not in dead] for side in (0, 1)]
                hurt = [sum(1 for m in live[s] if cur[(s, m)] < mx[(s, m)] / 3) for s in (0, 1)]
                aff = [sum(1 for m in live[s] if status.get((s, m), 0) in STATUSED) for s in (0, 1)]
                act = [[b for b in e["before"] if b["side"] == s and (s, b["mon"]) not in dead] for s in (0, 1)]
                boost = [int(any(b["boosted"] for b in act[s])) for s in (0, 1)]
                sta = [stam(min((b["stamina"] for b in act[s]), default=5)) for s in (0, 1)]
                states.append((phase(t), len(live[me]), len(live[opp]), band3(share[me]), band3(share[opp]),
                               c2(hurt[me]), c2(hurt[opp]), c2(aff[me]), c2(aff[opp]), int(bool(e["fields"])),
                               boost[me], boost[opp], sta[me], sta[opp]))
            for w in e["switches"]:  # before this turn's KOs: a mon can be dragged in and fall in one turn
                if (w["side"], w["to"]) in dead:
                    dead.discard((w["side"], w["to"]))  # revived: a KO'd mon switched back in
            for d in e["damage"]:
                k = (d["side"], d["mon"])
                cur[k] = max(0, min(mx.get(k, 0), cur.get(k, 0) - d["hp"]))
                if d["hp"] != 0 and k in dead:
                    dead.discard(k)  # revived: a KO'd mon healed or hit again
            for k in e["kos"]:
                dead.add((k["side"], k["mon"]))

        games[key] = {"win": r.get("winner") == me, "decided": r.get("winner") is not None,
                      "turns": r.get("turns", 0), "states": states, "lines": lines, "joints": joints, "pilot": pilot}
    return {"games": games}


def pilot_of(ex):
    return Counter(g["pilot"] for g in ex["games"].values()).most_common(1)[0][0]


# Fine state lanes: 0 phase(4) 1 alive_me 2 alive_opp 3 hp_me(3) 4 hp_opp(3) 5 hurt_me 6 hurt_opp 7 aff_me 8 aff_opp
# 9 field 10 boost_me 11 boost_opp 12 stam_me 13 stam_opp
def _ko(s):
    return max(-2, min(2, s[1] - s[2]))


PROJ = {
    "full": lambda s: s,
    # the board: phase, material, HP, hurt mons, afflictions, field, boosts, stamina (drops exact live counts and
    # merges the late phases)
    "board": lambda s: (min(s[0], 2), _ko(s), s[3], s[4], min(s[5], 1) if s[5] < 2 else 2, s[6], min(s[7], 1), s[8], s[9], s[10], s[11],
                        int(s[12] == 0), int(s[13] == 0)),
}
AXIS = "states"  # or "lines" / "joints" (move combinations; --axis)
K = 5


def fold(draft):
    return draft % K


def dists(ex, proj):
    """Per fold: game-weighted state mass and game count over the drafts in that fold."""
    mass = [defaultdict(float) for _ in range(K)]
    cnt = [0] * K
    for k, g in ex["games"].items():
        if not g[AXIS]:
            continue
        f = fold(k[1])
        w = 1 / len(g[AXIS])
        for s in g[AXIS]:
            mass[f][proj(s)] += w
        cnt[f] += 1
    return mass, cnt


def oof(dd, f):
    """A pilot's distribution over the folds other than f (f = None: every fold)."""
    mass, cnt = dd
    out = defaultdict(float)
    tot = sum(c for i, c in enumerate(cnt) if i != f)
    for i in range(K):
        if i != f:
            for s, v in mass[i].items():
                out[s] += v / tot
    return out


def mix(ds):
    m = defaultdict(float)
    for d in ds:
        for s, v in d.items():
            m[s] += v / len(ds)
    return m


TAIL = 0.10  # a field's tail: its rarest states, together this share of its mass


def tail_cut(F):
    """The probability at or below which a state is in F's tail (states F never visits always are)."""
    acc, cut = 0.0, 0.0
    for v in sorted(F.values()):
        acc += v
        if acc > TAIL:
            break
        cut = v
    return cut


def per_game(ex, proj, fieldf, cutf=None):
    """(opp, draft) -> (surprise, tail, decided); fieldf(fold) the distribution it is scored against,
    cutf(fold) its tail cut."""
    out = {}
    for k, g in ex["games"].items():
        if not g[AXIS]:
            continue
        f = fold(k[1])
        F = fieldf(f)
        cut = cutf(f) if cutf else -1.0
        ps = [F.get(proj(s), 0.0) for s in g[AXIS]]
        m = len(ps)
        out[k] = (sum(-math.log(max(p, P_FLOOR)) for p in ps) / m, sum(p <= cut for p in ps) / m, g["decided"])
    return out


FAMILIAR = 1e-3  # a combination's parts must each carry this share of the field's combinations


def pmi_excess(ex, fieldf):
    """(opp, draft) -> per game: mean over its combinations of -log p(combo) minus the surprise of
    the combination's two parts under the field's marginals, over combinations whose parts are both
    familiar to the field (>= FAMILIAR): familiar moves paired in a way the field does not pair them
    score high; single rare moves do not count."""
    out, marg = {}, {}
    for k, g in ex["games"].items():
        if not g[AXIS]:
            continue
        f = fold(k[1])
        F = fieldf(f)
        if id(F) not in marg:
            m1, m2 = defaultdict(float), defaultdict(float)
            for c, v in F.items():
                a, b = (c[:2], (c[0], c[2])) if AXIS == "lines" else (c[0], c[1])
                m1[a] += v
                m2[b] += v
            marg[id(F)] = (m1, m2)
        m1, m2 = marg[id(F)]
        acc, cnt = 0.0, 0
        for c in g[AXIS]:
            a, b = (c[:2], (c[0], c[2])) if AXIS == "lines" else (c[0], c[1])
            if m1.get(a, 0.0) < FAMILIAR or m2.get(b, 0.0) < FAMILIAR:
                continue  # an unfamiliar part: that is single-move rarity, not pairing
            acc += -math.log(max(F.get(c, 0.0), P_FLOOR)) + math.log(m1[a]) + math.log(m2[b])
            cnt += 1
        if cnt:
            out[k] = (acc / cnt, 0, g["decided"])
    return out


def boot(per, f, boots=1000):
    drafts = sorted({k[1] for k in per})
    by = defaultdict(list)
    for k, v in per.items():
        by[k[1]].append(v)
    rng = random.Random(7)

    def stat(ds):
        return f([x for d in ds for x in by[d]])
    m = stat(drafts)
    bs = sorted(stat([rng.choice(drafts) for _ in drafts]) for _ in range(boots))
    return m, bs[int(0.025 * boots)], bs[int(0.975 * boots)]


def mean(xs):
    return sum(xs) / len(xs) if xs else float("nan")


def summary(pg):
    return {name: boot(pg, lambda xs, i=i: mean([x[i] for x in xs])) for i, name in enumerate(("surprise", "tail"))}


def paired(a, b, i):
    per = {k: (a[k][i] - b[k][i],) for k in a if k in b}
    return boot(per, lambda xs: mean([x[0] for x in xs]))


def fmt(t, k=3):
    return f"{t[0]:+.{k}f} [{t[1]:+.{k}f},{t[2]:+.{k}f}]"


class Field:
    """The reference pilots of FILE, scored out of fold, each pilot left out of its own field."""

    def __init__(self, mode, field_file, proj):
        self.refs = ref_logs(field_file)
        self.shipped = "search-shipped" if mode == "s" else "doubles-sparse-shipped"
        self.proj = proj
        self.ex = {p: extract(path) for p, path in self.refs.items()}
        self.D = {p: dists(e, proj) for p, e in self.ex.items()}
        self._f = {}

    def field(self, without, f):
        if (without, f) not in self._f:
            self._f[(without, f)] = mix([oof(d, f) for q, d in self.D.items() if q != without])
        return self._f[(without, f)]

    def cut(self, without, f):
        if ("cut", without, f) not in self._f:
            self._f[("cut", without, f)] = tail_cut(self.field(without, f))
        return self._f[("cut", without, f)]

    def score(self, ex, own):
        return per_game(ex, self.proj, lambda f: self.field(own, f), lambda f: self.cut(own, f))


TABLE_VIEWS = [  # index = mixed radix over these (state lane, radix) pairs; src/texture.rs keeps STATUS, EFFECTS
    ("TEMPO", [(0, 4), (1, 5), (2, 5)]),
    ("HEALTH", [(3, 3), (4, 3), (5, 3), (6, 3)]),
    ("STATUS", [(0, 4), (7, 3), (8, 3)]),
    ("EFFECTS", [(9, 2), (10, 2), (11, 2), (12, 3), (13, 3)]),
]


def tables(mode, refs):
    """The rarity tables of src/texture.rs: per view, -ln p_field (additively smoothed)."""
    ex = {p: extract(path) for p, path in refs.items()}
    print(f"// state_novelty.py {mode} --tables: {len(refs)} field pilots")
    for name, lanes in TABLE_VIEWS:
        size = 1
        for _, r in lanes:
            size *= r
        mass = [0.0] * size
        for e in ex.values():
            gs = [g for g in e["games"].values() if g["states"]]
            for g in gs:
                w = 1 / len(g["states"]) / len(gs) / len(ex)
                for st in g["states"]:
                    i = 0
                    for lane, r in lanes:
                        i = i * r + st[lane]
                    mass[i] += w
        eps = 1e-4
        tot = sum(mass) + eps * size
        vals = [-math.log((m + eps) / tot) for m in mass]
        print(f"const {'' if mode == 's' else 'D_'}{name}: [f32; {size}] = [")
        for k in range(0, size, 12):
            print("    " + ", ".join(f"{v:.2f}" for v in vals[k:k + 12]) + ",")
        print("];")


CATEGORIES = ("Physical", "Special", "Self", "Other", "rest", "switch")


def move_classes():
    """Move name -> category index (drool/moves.csv's Class)."""
    import csv
    path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "..", "drool", "moves.csv")
    with open(path, newline="") as f:
        return {r["Name"]: CATEGORIES.index(r["Class"]) for r in csv.DictReader(f)}


def pair_tables(mode, refs):
    """The pair tables of src/pairing.rs, over action categories (a move's class, rest, switch): the
    field's lines (a mon's action, then its next), the field's mass of each category pair (each pilot one equal share, each game one equal share of its pilot), the familiar
    parts' log marginals and -ln p of every pair (centinats; unseen pairs at the floor)."""
    ex = {p: extract(path) for p, path in refs.items()}
    cls = move_classes()
    cat = lambda act: CATEGORIES.index(act) if act in ("rest", "switch") else cls.get(act)
    pre = "" if mode == "s" else "D_"
    cn = lambda x: int(round(100 * x))
    n = len(CATEGORIES)
    print(f"// state_novelty.py {mode} --pair-tables: {len(refs)} field pilots")
    for axis in ["lines"]:
        mass = defaultdict(float)
        for e in ex.values():
            gs = [g for g in e["games"].values() if g[axis]]
            for g in gs:
                for c in g[axis]:
                    a, b = c[1], c[2]
                    ca, cb = cat(a), cat(b)
                    if ca is None or cb is None:
                        continue
                    mass[(ca, cb)] += 1 / len(g[axis]) / len(gs) / len(ex)
        tot = sum(mass.values())
        mass = {k: v / tot for k, v in mass.items()}
        m1, m2 = [0.0] * n, [0.0] * n
        for (a, b), v in mass.items():
            m1[a] += v
            m2[b] += v
        lm = lambda m: [cn(math.log(x)) if x >= FAMILIAR else -32768 for x in m]
        rows = [[cn(-math.log(max(mass.get((a, b), 0.0), P_FLOOR))) for b in range(n)] for a in range(n)]
        name = f"{pre}{axis.upper()}"
        print(f"pub(crate) const {name}: Table = Table {{")
        print(f"    m1: {lm(m1)},")
        print(f"    m2: {lm(m2)},")
        print("    pairs: [")
        for r in rows:
            print(f"        {r},")
        print("    ],")
        print("};")


def mirror(base_path, paths):
    """--mirror: each log against the base alone, cross-fitted by draft fold, paired with the base."""
    proj = PROJ["board"] if AXIS == "states" else PROJ["full"]
    bex = extract(base_path)
    refs = [oof(dists(bex, proj), f) for f in range(K)]
    fieldf = refs.__getitem__
    base = per_game(bex, proj, fieldf)
    bpmi = pmi_excess(bex, fieldf) if AXIS != "states" else None

    def score(g):
        return float(g["win"]) if g["decided"] else 0.5
    print(f"[{AXIS}] each log against {base_path} alone")
    print(f"{'log':24s} {'win (points)':>22s} {'d_surprise':>24s}" + ("   pairing" if bpmi else ""))
    for path in paths:
        e = extract(path)
        bg = bex["games"]
        win = boot({k: (score(g) - score(bg[k]),) for k, g in e["games"].items() if k in bg}, lambda xs: 100 * mean([x[0] for x in xs]))
        d = paired(per_game(e, proj, fieldf), base, 0)
        pm = f"   {fmt(paired(pmi_excess(e, fieldf), bpmi, 0))}" if bpmi else ""
        print(f"{os.path.basename(path):24s} {fmt(win, 1):>22s} {fmt(d):>24s}{pm}", flush=True)


def main():
    global AXIS
    mode, args = sys.argv[1], sys.argv[2:]
    opts = {}
    while args and args[0].startswith("--"):
        k, _, v = args.pop(0)[2:].partition("=")
        opts[k] = v
    AXIS = opts.get("axis", "states")
    if "mirror" in opts:
        return mirror(opts["mirror"], args)
    if "field" not in opts:
        raise SystemExit("--field=FILE or --mirror=BASE is required")
    if "tables" in opts:
        return tables(mode, ref_logs(opts["field"]))
    if "pair-tables" in opts:
        return pair_tables(mode, ref_logs(opts["field"]))
    F = Field(mode, opts["field"], PROJ["board" if AXIS == "states" else "full"])
    bex = extract(opts["base"]) if "base" in opts else F.ex[F.shipped]
    base = F.score(bex, F.shipped)
    bs = summary(base)
    print(f"[{AXIS}] field {len(F.refs)} pilots; base: surprise {bs['surprise'][0]:.3f} tail {bs['tail'][0]:.3f}")
    print(f"{'log':24s} {'surprise':>8s} {'d_surprise vs base':>26s} {'tail':>6s} {'d_tail vs base':>26s}" + ("   pairing" if AXIS != "states" else ""))
    for path in args:
        e = extract(path)
        p = pilot_of(e)
        own = p if p in F.refs else None
        pg = F.score(e, own)
        sc = summary(pg)
        pmi = ""
        if AXIS != "states":
            pmi = "   " + fmt(paired(pmi_excess(e, lambda f: F.field(own, f)), pmi_excess(bex, lambda f: F.field(F.shipped, f)), 0))
        print(f"{os.path.basename(path):24s} {sc['surprise'][0]:8.3f} {fmt(paired(pg, base, 0)):>26s} {sc['tail'][0]:6.3f} {fmt(paired(pg, base, 1)):>26s}{pmi}", flush=True)


if __name__ == "__main__":
    main()
