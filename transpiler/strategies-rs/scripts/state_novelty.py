#!/usr/bin/env python3
"""Novelty of a pilot's games under the field: rare BOARD STATES and rare MOVE COMBINATIONS, over
bench --events round-robin logs (standard library only).

A pilot's decisions are its free decisions (turn > 0, both sides acting), read from the candidate's
seat (seat 1 on even drafts, seat 0 on odd ones, as persona_metrics.py reads it).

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
          low-stamina flags) and on four views: tempo (phase, live mons), health (HP thirds, hurt
          mons), status (phase, afflicted mons), effects (field, boosts, stamina bands).
          src/texture.rs reads the same abstraction from the Engine; --tables prints its rarity tables.
  lines   a mon's two-turn line: its action at the previous own free decision and at this one,
          while it stayed in front (action = move name, switch or rest).
  joints  doubles: the two slots' (mon, action) pair on the same turn.

The FIELD is every reference pilot (--field: the round-robin pilots of the mode), each pilot one equal
share and each game one equal share of its pilot, so a long or stalled game weighs no more than a short
one. A log is scored against the field without its own pilot (leave one out), cross-fitted: a game on
draft d is scored against the field's games on the drafts of the other folds (draft % 5), because the
field's personas replay many of the shipped search's games exactly. Logs on other drafts (--oos) are
scored against the whole field.

  surprise    game-weighted mean of -ln p_field, nats (p floored at 1e-5); d_surprise: paired per
              (opponent, draft) game against the base (the shipped search on the same drafts),
              bootstrap over drafts
  tail        share of decisions in the field's tail: its rarest states, together 10% of its mass
  capped      turn-capped games (no winner); tail_capped_share: the share of the tail visits that sit
              in capped games, and d_tail unc the paired tail difference over decided games only
  vjsd        board / combination distance: Jensen-Shannon divergence (bits), summed over the views,
              to the base and to the nearest other pilot (a 25-draft pilot on its 25 drafts)
  views       d_surprise per view (states, --views)
  pairing     combinations whose two parts are each familiar to the field (>= 0.1% of its
              combinations): -ln p(pair) + ln p(first) + ln p(second), paired against the base;
              novel pairings of familiar moves score high, a single rare move does not count

Calibration: the floor (the shipped search on another --seed-base, the same drafts) scored like any
log; its d_surprise / d_tail / vjsd are the noise floor.

Usage:
  state_novelty.py s|d --field=FILE [--base=LOG] [--floor=LOG] [--axis=states|lines|joints] [--views]
                   [--survey] [--oos] [--n=K] [--json=OUT] [--cache=DIR] cand.jsonl ...
  state_novelty.py s|d --field=FILE --tables       the rarity tables of src/texture.rs
  state_novelty.py s|d --field=FILE --pair-tables  the pair tables of src/pairing.rs
FILE lists one reference log per line; the shipped search's (search-shipped / doubles-sparse-shipped)
is the base unless --base names another log.
"""
import json, math, os, pickle, random, sys
from collections import Counter, defaultdict

CACHE = None
VERSION = 5  # bump when extract() changes
P_FLOOR = 1e-5
RARE = 0.005
STATUSED = range(1, 6)
FIELD_FILE = None
FLOOR = None


def ref_logs(mode):
    """pilot -> reference log path, and the floor log."""
    out = {}
    for line in open(FIELD_FILE):
        path = line.strip()
        if path:
            out[pilot_of_path(path)] = path
    return out, FLOOR


def pilot_of_path(path):
    """The candidate pilot of a log (the seat-1 pilot of its first game)."""
    with open(path) as f:
        for line in f:
            if '"turn":0,' in line:
                return json.loads(line)["pilots"][1]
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
    st = os.stat(path)
    ck = CACHE and f"{CACHE}/{os.path.abspath(path).replace('/', '_')}.{st.st_size}.{int(st.st_mtime)}.v{VERSION}.pkl"
    if ck and os.path.exists(ck):
        return pickle.load(open(ck, "rb"))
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
    out = {"games": games}
    if ck:
        os.makedirs(CACHE, exist_ok=True)
        pickle.dump(out, open(ck, "wb"))
    return out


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
    "core": lambda s: (min(s[0], 2), _ko(s), s[3], s[4], s[5], s[6], s[7], s[8], s[9], s[10], s[11]),
    "lite": lambda s: (min(s[0], 2), _ko(s), s[3], s[4], s[5], s[8], s[9], s[10], s[11]),
}
VIEWS = {  # per-family views, for where a pilot's novelty sits
    "tempo": lambda s: (s[0], s[1], s[2]),
    "health": lambda s: (s[3], s[4], s[5], s[6]),
    "status": lambda s: (min(s[0], 2), s[7], s[8]),
    "effects": lambda s: (s[9], s[10], s[11], s[12], s[13]),
}
AXIS = "states"  # or "lines" / "joints" (move combinations; --axis)
K = 5
ALPHA = 0.1  # pairwise: a pilot's out-of-fold distribution smoothed toward the field's


def fold(draft):
    return draft % K


def dists(ex, proj, n=None):
    """Per fold: game-weighted state mass and game count over the drafts in that fold."""
    mass = [defaultdict(float) for _ in range(K)]
    cnt = [0] * K
    for k, g in ex["games"].items():
        if (n is not None and k[1] >= n) or not g[AXIS]:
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


def per_game(ex, proj, fieldf, n=None, cutf=None):
    """(opp, draft) -> (surprise, tail, rare, decided); fieldf(fold) the distribution it is scored against,
    cutf(fold) its tail cut."""
    out = {}
    for k, g in ex["games"].items():
        if (n is not None and k[1] >= n) or not g[AXIS]:
            continue
        f = fold(k[1])
        F = fieldf(f)
        cut = cutf(f) if cutf else -1.0
        ps = [F.get(proj(s), 0.0) for s in g[AXIS]]
        m = len(ps)
        out[k] = (sum(-math.log(max(p, P_FLOOR)) for p in ps) / m, sum(p <= cut for p in ps) / m,
                  sum(p < RARE for p in ps) / m, g["decided"])
    return out


FAMILIAR = 1e-3  # a combination's parts must each carry this share of the field's combinations


def pmi_excess(ex, fieldf, n=None):
    """(opp, draft) -> per game: mean over its combinations of -log p(combo) minus the surprise of
    the combination's two parts under the field's marginals, over combinations whose parts are both
    familiar to the field (>= FAMILIAR): familiar moves paired in a way the field does not pair them
    score high; single rare moves do not count."""
    out, marg = {}, {}
    for k, g in ex["games"].items():
        if (n is not None and k[1] >= n) or not g[AXIS]:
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
            out[k] = (acc / cnt, 0, 0, g["decided"])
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
    out = {}
    for i, name in enumerate(("surprise", "tail", "rare")):
        out[name] = boot(pg, lambda xs, i=i: mean([x[i] for x in xs]))
        out[name + "_uncapped"] = mean([v[i] for v in pg.values() if v[3]])
        tot = sum(v[i] for v in pg.values())
        out[name + "_capped_share"] = sum(v[i] for v in pg.values() if not v[3]) / tot if tot else 0.0
    out["capped"] = sum(1 for v in pg.values() if not v[3])
    out["games"] = len(pg)
    return out


def paired(a, b, i, uncapped=False):
    keys = [k for k in a if k in b and (not uncapped or (a[k][3] and b[k][3]))]
    per = {k: (a[k][i] - b[k][i],) for k in keys}
    return boot(per, lambda xs: mean([x[0] for x in xs]))


def view_dist(ex, n=None):
    """Per view: game-weighted distribution of the log's decision states (each game one share). On a
    move-combination axis, one view: the combinations themselves."""
    views = VIEWS if AXIS == "states" else {"combo": lambda c: c}
    out = {v: defaultdict(float) for v in views}
    gs = [g for k, g in ex["games"].items() if (n is None or k[1] < n) and g[AXIS]]
    for g in gs:
        w = 1 / len(g[AXIS]) / len(gs)
        for s in g[AXIS]:
            for v, f in views.items():
                out[v][f(s)] += w
    return out


def jsd(p, q):
    kl = 0.0
    for s in set(p) | set(q):
        a, b = p.get(s, 0.0), q.get(s, 0.0)
        m = (a + b) / 2
        if a > 0:
            kl += 0.5 * a * math.log2(a / m)
        if b > 0:
            kl += 0.5 * b * math.log2(b / m)
    return kl


def view_jsd(a, b):
    """Board distance: Σ over the four views of the Jensen-Shannon divergence (bits)."""
    return sum(jsd(a[v], b[v]) for v in a)


def fmt(t, k=3):
    return f"{t[0]:+.{k}f} [{t[1]:+.{k}f},{t[2]:+.{k}f}]"


class Field:
    def __init__(self, mode, proj, fn=None, out_of_sample=False):
        self.refs, self.floor_path = ref_logs(mode)
        self.shipped = "search-shipped" if mode == "s" else "doubles-sparse-shipped"
        self.proj = proj
        self.ex = {p: extract(path) for p, path in self.refs.items()}
        self.D = {p: dists(e, proj, fn) for p, e in self.ex.items()}
        self.oos = out_of_sample  # scored logs are on other drafts: use every fold
        # Pilots whose games are the shipped search's exactly (the Trickster on random drafts): no
        # pilot is "near" because of them.
        sh = self.ex[self.shipped]["games"]
        self.dups = {q for q, e in self.ex.items() if q != self.shipped and e["games"].keys() == sh.keys()
                     and all(e["games"][k][AXIS] == sh[k][AXIS] for k in sh)}
        self._f, self._p = {}, {}

    def field(self, without, f):
        f = None if self.oos else f
        key = (without, f)
        if key not in self._f:
            self._f[key] = mix([oof(d, f) for q, d in self.D.items() if q != without])
        return self._f[key]

    def cut(self, without, f):
        f = None if self.oos else f
        key = ("cut", without, f)
        if key not in self._f:
            self._f[key] = tail_cut(self.field(without, f))
        return self._f[key]

    def score(self, ex, own, n=None):
        return per_game(ex, self.proj, lambda f: self.field(own, f), n, lambda f: self.cut(own, f))



TABLE_VIEWS = [  # src/texture.rs: index = mixed radix over these (state lane, radix) pairs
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
        print(f"pub const {'' if mode == 's' else 'D_'}{name}: [f32; {size}] = [")
        for k in range(0, size, 12):
            print("    " + ", ".join(f"{v:.2f}" for v in vals[k:k + 12]) + ",")
        print("];")


def pair_tables(mode, refs):
    """The pair tables of src/pairing.rs: per axis (lines; doubles also joints), the field's mass of each
    combination (each pilot one equal share, each game one equal share of its pilot), the familiar
    parts' log marginals and -ln p of every familiar combination the field plays above the floor
    (centinats). A joint's parts also carry their rank in this script's (str) order."""
    ex = {p: extract(path) for p, path in refs.items()}
    pre = "" if mode == "s" else "D_"
    cn = lambda x: int(round(100 * x))
    print(f"// state_novelty.py {mode} --pair-tables: {len(refs)} field pilots")
    for axis in (["lines"] if mode == "s" else ["lines", "joints"]):
        mass = defaultdict(float)
        for e in ex.values():
            gs = [g for g in e["games"].values() if g[axis]]
            for g in gs:
                for c in g[axis]:
                    mass[c] += 1 / len(g[axis]) / len(gs) / len(ex)
        m1, m2 = defaultdict(float), defaultdict(float)
        for c, v in mass.items():
            a, b = (c[:2], (c[0], c[2])) if axis == "lines" else (c[0], c[1])
            m1[a] += v
            m2[b] += v
        fam1 = {k for k, v in m1.items() if v >= FAMILIAR}
        fam2 = {k for k, v in m2.items() if v >= FAMILIAR}
        items = sorted(fam1 | fam2)
        lm = lambda m, fam, it: cn(math.log(m[it])) if it in fam else -32768
        if axis == "lines":
            print(f"pub(crate) const {pre}LINE_PARTS: &[(u8, &str, i16, i16)] = &[")
            for it in items:
                print(f'    ({it[0]}, "{it[1]}", {lm(m1, fam1, it)}, {lm(m2, fam2, it)}),')
            print("];")
            keep = sorted(c for c in mass if c[:2] in fam1 and (c[0], c[2]) in fam2 and mass[c] > P_FLOOR)
            print(f"pub(crate) const {pre}LINE_PAIRS: &[(u8, &str, &str, i16)] = &[")
            for c in keep:
                print(f'    ({c[0]}, "{c[1]}", "{c[2]}", {cn(-math.log(mass[c]))}),')
            print("];")
        else:
            rank = {it: i for i, it in enumerate(sorted(items, key=str))}
            print(f"pub(crate) const {pre}JOINT_PARTS: &[(u8, &str, u16, i16, i16)] = &[")
            for it in items:
                print(f'    ({it[0]}, "{it[1]}", {rank[it]}, {lm(m1, fam1, it)}, {lm(m2, fam2, it)}),')
            print("];")
            keep = sorted((rank[c[0]], rank[c[1]]) + (c,) for c in mass if c[0] in fam1 and c[1] in fam2 and mass[c] > P_FLOOR)
            print(f"pub(crate) const {pre}JOINT_PAIRS: &[(u16, u16, i16)] = &[")
            for r0, r1, c in keep:
                print(f"    ({r0}, {r1}, {cn(-math.log(mass[c]))}),")
            print("];")


def main():
    mode = sys.argv[1]
    args = sys.argv[2:]
    n = fn = None
    survey = oos = views = want_tables = want_pairs = False
    proj = "board"
    base_path = None
    out_json = None
    while args and args[0].startswith("--"):
        a = args.pop(0)
        if a.startswith("--n="):
            n = int(a[4:])
        elif a.startswith("--field-n="):
            fn = int(a[10:])
        elif a.startswith("--proj="):
            proj = a[7:]
        elif a.startswith("--base="):
            base_path = a[7:]  # the shipped search on the same (held-out) drafts
        elif a.startswith("--json="):
            out_json = a[7:]
        elif a == "--oos":
            oos = True
        elif a.startswith("--field="):
            global FIELD_FILE
            FIELD_FILE = a[8:]
        elif a.startswith("--floor="):
            global FLOOR
            FLOOR = a[8:]
        elif a.startswith("--cache="):
            global CACHE
            CACHE = a[8:]
        elif a == "--tables":
            want_tables = True
        elif a == "--pair-tables":
            want_pairs = True
        elif a.startswith("--axis="):
            global AXIS
            AXIS = a[7:]
        elif a == "--views":
            views = True
        elif a == "--survey":
            survey = True
    if not FIELD_FILE:
        raise SystemExit("--field=FILE is required")
    if want_tables:
        tables(mode, ref_logs(mode)[0])
        return []
    if want_pairs:
        pair_tables(mode, ref_logs(mode)[0])
        return []
    if AXIS != "states":
        proj = "full"  # combinations are scored as they are
    F = Field(mode, PROJ[proj], fn, oos)
    shipped = F.shipped
    bex = extract(base_path) if base_path else F.ex[shipped]
    base = F.score(bex, shipped, n)
    targets = []
    if survey:
        targets += [(p, F.ex[p]) for p in F.refs if p != shipped]
        if F.floor_path:
            targets.append(("floor", extract(F.floor_path)))
    targets += [(os.path.basename(path), extract(path)) for path in args]
    VF = {v: Field(mode, f, fn, oos) for v, f in VIEWS.items()} if views and AXIS == "states" else {}
    vbase = {v: G.score(bex, shipped, n) for v, G in VF.items()}
    bs = summary(base)
    nst = len(F.field(None, None))
    print(f"[{AXIS} {proj if AXIS == 'states' else ''}] field {len(F.refs)} pilots, {nst} states; shipped: surprise {bs['surprise'][0]:.3f} tail {bs['tail'][0]:.3f} "
          f"rare(<0.5%) {bs['rare'][0]:.3f} capped {bs['capped']}/{bs['games']}{' (out of sample)' if oos else ''}")
    print(f"{'pilot':24s} {'surprise':>7s} {'d_surprise vs shipped':>26s} {'tail':>6s} {'d_tail vs shipped':>26s} {'d_tail unc':>10s} "
          f"{'cap':>4s} {'capsh':>5s}  vjsd base / nearest" + ("   views d_surprise " + " ".join(VF) if views else ""))
    rows = []
    for name, e in targets:
        p = pilot_of(e)
        own = shipped if name == "floor" else (p if p in F.refs else None)
        pg = F.score(e, own, n)
        sc = summary(pg)
        dsur, dtail = paired(pg, base, 0), paired(pg, base, 1)
        dtail_u = paired(pg, base, 1, uncapped=True)
        # Board distance on the four views; a 25-draft reference pilot is compared on its 25 drafts.
        vds = {}
        for q in F.refs:
            if q == p or q in F.dups or oos:
                continue
            nq = max(k[1] for k in F.ex[q]["games"]) + 1
            vds[q] = view_jsd(view_dist(e, nq if n is None else min(n, nq)), view_dist(F.ex[q], nq if n is None else min(n, nq)))
        vship = view_jsd(view_dist(e, n), view_dist(bex, n))
        vnear = min(((q, v) for q, v in vds.items() if q != shipped), key=lambda x: x[1]) if vds else ("-", float("nan"))
        vd = {v: paired(G.score(e, own, n), vbase[v], 0) for v, G in VF.items()}
        pmi = paired(pmi_excess(e, lambda f: F.field(own, f), n), pmi_excess(bex, lambda f: F.field(shipped, f), n), 0) if AXIS != "states" else None
        rows.append({"name": name, "pilot": p, "surprise": sc["surprise"], "tail": sc["tail"], "d_surprise": dsur, "d_tail": dtail,
                     "d_tail_uncapped": dtail_u, "capped": sc["capped"], "games": sc["games"], "tail_capped_share": sc["tail_capped_share"],
                     "views": vd, "vjsd_shipped": vship, "vjsd_nearest": vnear, "vjsd": vds, "pmi_excess": pmi})
        print(f"{name:24s} {sc['surprise'][0]:7.3f} {fmt(dsur):>26s} {sc['tail'][0]:6.3f} {fmt(dtail):>26s} {dtail_u[0]:+10.3f} "
              f"{sc['capped']:4d} {sc['tail_capped_share']:5.2f}  vjsd {vship:.4f} {vnear[0]} {vnear[1]:.4f}"
              + (f"  pairing {fmt(pmi)}" if pmi else "")
              + ("   " + " ".join(f"{vd[v][0]:+.3f}" for v in VF) if views else ""), flush=True)
    if out_json:
        json.dump({"proj": proj, "mode": mode, "shipped": bs, "rows": rows}, open(out_json, "w"), indent=1, default=str)
    return rows


if __name__ == "__main__":
    main()
