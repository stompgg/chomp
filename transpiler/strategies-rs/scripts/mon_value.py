#!/usr/bin/env python3
"""What is each mon worth in the meta, and what does one of its moves add?

  mon_value.py fit  MODEL.npz [--mode doubles]          every mon, about 5 minutes in singles
  mon_value.py move MODEL.npz MON "MOVE"                MON's best loadout with MOVE against its best without

A mon is worth what the best teams holding it score against the teams people would bring:
  1. scan     random teams and loadouts, played by the fast pilot, fit a logistic model:
              mon + loadout strength, plus one term per opposing pair of mons
  2. adjust   strong-pilot games between likely teams correct that model (the scan is its prior)
  3. meta     teams are played in proportion to exp(win rate / TAU) against each other
  4. confirm  fresh strong-pilot games: each mon's best teams against teams drawn from the meta
Reported edges come from step 4 only; no game that picked a team or a loadout also scores it.

Needs numpy, and ./bench.sh setup after a contract change. The model file remembers the game data it
was fitted on, and `move` refuses another version's.
"""
import argparse, csv, hashlib, itertools, pathlib, subprocess, sys, time
import numpy as np

ROOT = pathlib.Path(__file__).resolve().parents[3]
TAU = 0.03       # softness of the meta, in win probability
TOP = 10         # teams standing for "the best teams with this mon"
RIDGE = {"mon": 0.5, "loadout": 10.0, "pair": 20.0}
PILOTS = {"singles": ("search-scan", "search-shipped"), "doubles": ("doubles-sparse-shipped",) * 2}


def rows(name):
    return list(csv.DictReader(open(ROOT / "drool" / name)))


def digest():
    h = hashlib.sha256()
    for f in sorted([*(ROOT / "drool").glob("*.csv"), *(ROOT / "src").rglob("*.sol"), *(ROOT / "src/mons").rglob("*.json")]):
        h.update(f.read_bytes())
    return h.hexdigest()


class Roster:
    def __init__(self):
        self.names = [r["Name"] for r in rows("mons.csv")]
        self.ids = [int(r["Id"]) for r in rows("mons.csv")]
        self.moves = [[r["Name"] for r in rows("moves.csv") if r["Mon"] == n] for n in self.names]
        self.n = len(self.names)
        # Every (mon, lanes) build, grouped by mon.
        self.builds = [(m, "".join(map(str, c))) for m, mv in enumerate(self.moves)
                       for c in itertools.combinations(range(len(mv)), min(4, len(mv)))]
        self.of = [[b for b, (m, _) in enumerate(self.builds) if m == k] for k in range(self.n)]
        self.mon = np.array([m for m, _ in self.builds])
        self.pair = np.zeros((self.n, self.n), int)
        for i, (a, b) in enumerate(itertools.combinations(range(self.n), 2)):
            self.pair[a, b] = self.pair[b, a] = i
        self.pairs = self.n * (self.n - 1) // 2
        self.teams = np.array(list(itertools.combinations(range(self.n), 4)))
        self.has = np.zeros((len(self.teams), self.n))
        np.put_along_axis(self.has, self.teams, 1, 1)

    def label(self, b):
        m, lanes = self.builds[b]
        out = [mv for i, mv in enumerate(self.moves[m]) if str(i) not in lanes]
        return f"without {', '.join(out)}" if out else "all moves"


def play(r, bot, a, b, seeds):
    """Wins of build teams `a` against `b` (1 / 0, nan undecided). `a` sits on p1 in even games."""
    side = lambda t: ",".join(f"{r.ids[r.builds[x][0]]}:{r.builds[x][1]}" for x in t)
    seat = np.arange(len(a)) % 2 == 0
    text = "\n".join(f"{s} {side(y if p1 else x)} {side(x if p1 else y)}" for x, y, s, p1 in zip(a, b, seeds, seat))
    exe = ROOT / "transpiler/rs-output/target/release/matches"
    res = subprocess.run([exe, "--bot", bot], input=text, capture_output=True, text=True, env={"CHOMP_ROOT": str(ROOT)})
    if res.returncode:
        sys.exit(res.stderr)
    got = res.stdout.split()
    assert len(got) == len(a)
    if got.count("!"):
        print(f"warning: {got.count('!')} games panicked and are left out", file=sys.stderr)
    return np.array([np.nan if g in "-!" else float((g == "1") == p1) for g, p1 in zip(got, seat)])


def features(r, a, b):
    """Seat, then mons, builds and opposing pairs; `a` minus `b`."""
    n, k = len(a), np.arange(len(a))
    x = np.zeros((n, 1 + r.n + len(r.builds) + r.pairs), np.float32)
    x[:, 0] = np.where(k % 2 == 0, 1, -1)
    for t, sign in ((a, 1), (b, -1)):
        for i in range(4):
            np.add.at(x, (k, 1 + r.mon[t[:, i]]), sign)
            np.add.at(x, (k, 1 + r.n + t[:, i]), sign)
    for i in range(4):
        for j in range(4):
            p, q = r.mon[a[:, i]], r.mon[b[:, j]]
            d = p != q
            np.add.at(x, (k[d], 1 + r.n + len(r.builds) + r.pair[p[d], q[d]]), np.where(p < q, 1, -1)[d])
    return x


def fit(r, x, y, prior=None):
    """Ridge-penalised logistic regression around `prior`, by Newton's method."""
    ok = ~np.isnan(y)
    x, y = x[ok].astype(float), y[ok]
    lam = np.r_[1e-3, np.full(r.n, RIDGE["mon"]), np.full(len(r.builds), RIDGE["loadout"]), np.full(r.pairs, RIDGE["pair"])]
    if prior is not None:
        lam = np.maximum(lam, RIDGE["pair"])
    w0 = np.zeros(x.shape[1]) if prior is None else prior
    w = w0.copy()
    for _ in range(8):
        p = 1 / (1 + np.exp(-x @ w))
        w -= np.linalg.solve((x * (p * (1 - p))[:, None]).T @ x + np.diag(lam), x.T @ (p - y) + lam * (w - w0))
    return w


def strengths(r, w):
    load = w[1 + r.n:1 + r.n + len(r.builds)]
    best = np.array([max(bs, key=lambda b: load[b]) for bs in r.of])
    m = np.zeros((r.n, r.n))
    for a, b in itertools.combinations(range(r.n), 2):
        m[a, b] = w[1 + r.n + len(r.builds) + r.pair[a, b]]
        m[b, a] = -m[a, b]
    return best, w[1:1 + r.n] + load[best], m


def meta(r, w):
    """(best build per mon, each team's share of the meta, each team's win rate against it)."""
    best, s, m = strengths(r, w)
    t = r.has @ s
    pay = (1 / (1 + np.exp(-(t[:, None] - t[None] + r.has @ m @ r.has.T)))).astype(np.float32)
    share = np.full(len(t), 1 / len(t), np.float32)
    for i in range(400):
        v = pay @ share
        q = np.exp((v - v.max()) / TAU)
        share += (q / q.sum() - share) * (2 / (i + 3) if i < 40 else 0.05)
    return best, share / share.sum(), pay @ share


def draw(rng, share, n):
    return rng.choice(len(share), n, p=share.astype(float) / share.astype(float).sum())


def ci(y):
    y = y[~np.isnan(y)]
    return 100 * y.mean(), 196 * y.std() / np.sqrt(len(y))


def cmd_fit(a):
    r, rng, t0 = Roster(), np.random.default_rng(a.seed), time.time()
    fast, strong = PILOTS[a.mode]
    tick = lambda s: print(f"[{time.time() - t0:4.0f}s] {s}", file=sys.stderr, flush=True)
    seeds = lambda n: rng.integers(1, 2**32 - 1, n)
    any_build = lambda mons: np.array([[r.of[m][rng.integers(len(r.of[m]))] for m in t] for t in mons])
    rand = lambda n: any_build(r.teams[rng.integers(len(r.teams), size=n)])

    x, y = (rand(a.scan), rand(a.scan)), None
    y = play(r, fast, *x, seeds(a.scan))
    raw = [np.nanmean(np.r_[y[(r.mon[x[0]] == m).any(1)], 1 - y[(r.mon[x[1]] == m).any(1)]]) for m in range(r.n)]
    w = fit(r, features(r, *x), y)
    tick(f"scan: {a.scan} {fast} games")

    best, share, _ = meta(r, w)
    likely = 0.5 * share + 0.5 / len(share)
    x = [any_build(r.teams[draw(rng, likely, a.adjust)]) for _ in range(2)]
    for t in x:  # half the mons on their best build so far
        keep = rng.random(t.shape) < 0.5
        t[keep] = best[r.mon[t[keep]]]
    y, fx = play(r, strong, *x, seeds(a.adjust)), features(r, *x)
    ok = ~np.isnan(y)
    loss = lambda w: np.mean(np.logaddexp(0, fx[ok] @ w) - y[ok] * (fx[ok] @ w))
    tick(f"adjust: {a.adjust} {strong} games; the scan's model explains {np.log(2) - loss(w):.3f} nats of them")
    w = fit(r, fx, y, w)
    best, share, v = meta(r, w)

    foes, s = best[r.teams[draw(rng, share, a.confirm)]], seeds(a.confirm)  # every mon meets the same teams
    top = [np.argsort(-np.where(r.has[:, m] > 0, v, -1))[:TOP] for m in range(r.n)]
    y = play(r, strong, np.concatenate([best[r.teams[np.resize(t, a.confirm)]] for t in top]), np.tile(foes, (r.n, 1)), np.tile(s, r.n))
    y = y.reshape(r.n, -1)
    tick(f"confirm: {r.n} x {a.confirm} {strong} games")
    np.savez(a.model, w=w, digest=digest(), mode=a.mode)

    _, _, m = strengths(r, w)
    print(f"{'mon':10s} {'edge':>12s} {'model':>6s} {'in meta':>8s} {'random':>7s}  best loadout; worst / best into")
    for k in sorted(range(r.n), key=lambda k: -np.nanmean(y[k])):
        c, h = ci(y[k])
        o = [r.names[j] for j in np.argsort(m[k]) if j != k]
        print(f"{r.names[k]:10s} {c - 50:+5.1f} ±{h:4.1f} {100 * v[top[k]].mean() - 50:+6.1f} {100 * share @ r.has[:, k]:7.0f}% "
              f"{100 * raw[k]:6.1f}%  {r.label(best[k])}; {', '.join(o[:3])} / {', '.join(o[-3:][::-1])}")


def cmd_move(a):
    r, rng = Roster(), np.random.default_rng(a.seed)
    z = np.load(a.model)
    if str(z["digest"]) != digest():
        sys.exit("the model was fitted on other game data: rerun `fit`")
    mode, k = str(z["mode"]), r.names.index(a.mon)
    lane = str(r.moves[k].index(a.move))
    best, share, v = meta(r, z["w"])
    top = np.argsort(-np.where(r.has[:, k] > 0, v, -1))[:2 * TOP]
    groups = [[b for b in r.of[k] if (lane in r.builds[b][1]) == w] for w in (True, False)]
    if not all(groups):
        sys.exit(f"{a.mon} always holds {a.move}")

    def run(builds, n):
        foes, s = r.teams[draw(rng, share, n)], rng.integers(1, 2**32 - 1, n)
        mine = np.resize(top, n)
        t = np.concatenate([np.where(r.mon[best[r.teams[mine]]] == k, b, best[r.teams[mine]]) for b in builds])
        return play(r, PILOTS[mode][1], t, np.tile(best[foes], (len(builds), 1)), np.tile(s, len(builds))).reshape(len(builds), -1), foes

    # Pick each side's loadout on one set of games, compare the two on another.
    cand = groups[0] + groups[1]
    y, _ = run(cand, a.pick)
    score = dict(zip(cand, np.nanmean(y, 1)))
    print(f"{a.mon}'s loadouts ({a.pick} games each, picks only):")
    for b in sorted(cand, key=lambda b: -score[b]):
        print(f"  {100 * score[b] - 50:+5.1f}  {r.label(b)}")
    pair = [max(g, key=score.get) for g in groups]
    y, foes = run(pair, a.compare)
    for b, row, tag in zip(pair, y, ("with", "without")):
        c, h = ci(row)
        print(f"best {tag:7s} {a.move}: {c - 50:+5.1f} ±{h:.1f}  ({r.label(b)})")
    d = y[0] - y[1]
    c, h = ci(d)
    print(f"{a.move} adds {c:+.1f} ±{h:.1f} points")
    by = [(j, *ci(d[(foes == j).any(1)]), (foes == j).any(1).sum()) for j in range(r.n)]
    by = sorted((b for b in by if b[3] >= 200), key=lambda b: -b[1])
    print("against teams with: " + ", ".join(f"{r.names[j]} {c:+.0f}±{h:.0f}" for j, c, h, _ in by))


p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
sub = p.add_subparsers(required=True)
f = sub.add_parser("fit")
f.add_argument("model")
f.add_argument("--mode", choices=PILOTS, default="singles")
for flag, n in (("--scan", 30000), ("--adjust", 8000), ("--confirm", 1000), ("--seed", 1)):
    f.add_argument(flag, type=int, default=n)
f.set_defaults(run=cmd_fit)
f = sub.add_parser("move")
for x in ("model", "mon", "move"):
    f.add_argument(x)
for flag, n in (("--pick", 600), ("--compare", 5000), ("--seed", 1)):
    f.add_argument(flag, type=int, default=n)
f.set_defaults(run=cmd_move)
if __name__ == "__main__":
    args = p.parse_args()
    args.run(args)
