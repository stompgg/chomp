#!/usr/bin/env python3
"""Split the mon sprites into zones, so one source colour can be recoloured differently by context.

Every opaque pixel gets a slot (part, role, colour):
  part — which material it belongs to: a named colour ramp such as `fur` or `flame`. A colour may be
         listed under several parts; each blob of it then joins the part it is surrounded by.
  role — `fill`, `outline` (a line touching transparency) or `contour` (a line inside the body).
         Only a part's darkest, thinly drawn colours can be lines; a solid patch of one stays fill,
         unless it is a small detail inside the body, such as a pupil.
A pixel keeps its zone from one frame to the next, round the loop, while it and the pixels around it
keep their colours.

Parts live in drool/imgs/palettes/<mon>.json, as {name: {"colors": [...]}} plus, optionally:
  locked    — recipes leave the part alone unless they say otherwise (eyes)
  maxBlob   — the part claims only details up to this many pixels (at 96px) that are ringed by dark
              colours, or by `ringedBy` when given. This is how an eye glint is told from white fur.
  marks     — colours the part owns only as small details it surrounds: the creases of a hand,
              or, with maxBlob, the pupil, iris and rim around a glint.
A mon with no file gets a proposal from its palette.
Hand corrections (`paint`) are stored per pixel there and win over everything computed here.
"""

import hashlib
import importlib.util
import json
import re
from collections import Counter
from dataclasses import dataclass, field
from functools import cached_property
from pathlib import Path

import numpy as np
from PIL import Image

IMGS_DIR = Path(__file__).parent.parent / "drool" / "imgs"
PALETTES_DIR = IMGS_DIR / "palettes"
ROLES = ("fill", "outline", "contour")
FILL, OUTLINE, CONTOUR = range(3)
MICRO_SIZE = 16

# A colour can only be a line if it is this dark, and at least this share of it is drawn thin.
LINE_MAX_L = 0.36
LINE_MIN_THIN_SHARE = 0.6
# Below this OKLCh chroma a colour reads as grey, so its hue says nothing about its material.
NEUTRAL_CHROMA = 0.035
HUE_GAP_DEG = 26
MOSTLY_GREY_SHARE = 0.4
# How much of a detail's surroundings must be the ring colour, and how much smaller minis draw it.
RINGED_SHARE = 0.6
MINI_BLOB_DIVISOR = 4
# An enclosed blob of a line colour this small (at 96px) is a line however solid, and a larger one is
# a line all through if at least LINE_MIN_THIN_SHARE of it is thin.
LINE_DETAIL_PIXELS = 24
# The largest blob (at 96px) that can be one of a part's `marks`.
MARK_MAX_PIXELS = 60
# Blobs in consecutive frames are the same blob if they share this much of the larger one.
SAME_BLOB_OVERLAP = 0.5


def hex_of(rgb) -> str:
    return "%02x%02x%02x" % tuple(int(v) for v in rgb[:3])


def oklab(hex_color: str) -> np.ndarray:
    rgb = np.array([int(hex_color[i:i + 2], 16) for i in (0, 2, 4)]) / 255
    lin = np.where(rgb <= 0.04045, rgb / 12.92, ((rgb + 0.055) / 1.055) ** 2.4)
    lms = np.cbrt(np.array([
        [0.4122214708, 0.5363325363, 0.0514459929],
        [0.2119034982, 0.6806995451, 0.1073969566],
        [0.0883024619, 0.2817188376, 0.6299787005]]) @ lin)
    return np.array([
        [0.2104542553, 0.7936177850, -0.0040720468],
        [1.9779984951, -2.4285922050, 0.4505937099],
        [0.0259040371, 0.7827717662, -0.8086757660]]) @ lms


def chroma(hex_color: str) -> float:
    _, a, b = oklab(hex_color)
    return float(np.hypot(a, b))


@dataclass
class Anim:
    """One sprite animation as palette indices: 0 is transparent, i is colors[i - 1]."""
    name: str       # e.g. aurox_front
    duration: int
    index: np.ndarray                     # (frames, h, w) uint8
    part: np.ndarray | None = None        # same shape, index into Mon.parts
    role: np.ndarray | None = None
    # What the rules alone gave, before any paint.
    auto_part: np.ndarray | None = None
    auto_role: np.ndarray | None = None
    # Micro only: for each pixel, the flat index of the mini pixel it takes its zone from.
    source: np.ndarray | None = None

    @property
    def view(self) -> str:
        return self.name.split("_", 1)[1]

    @cached_property
    def digest(self) -> str:
        """Identifies the drawing, so paint made on an older version can be spotted."""
        return hashlib.sha256(str(self.index.shape).encode() + self.index.tobytes()).hexdigest()[:12]


@dataclass
class Mon:
    name: str
    colors: list[str]
    anims: dict[str, Anim]
    config: dict
    parts: list[dict] = field(default_factory=list)
    lines: list[str] = field(default_factory=list)
    warnings: list[str] = field(default_factory=list)


def _read_gif(path: Path) -> tuple[np.ndarray, int]:
    frames = []
    with Image.open(path) as img:
        duration = img.info.get("duration", 100)
        for i in range(img.n_frames):
            img.seek(i)
            frames.append(np.array(img.convert("RGBA")))
    return np.stack(frames), duration


def load_icon_maker():
    """make_icons.py lives beside the art it processes, so load it by path."""
    spec = importlib.util.spec_from_file_location("make_icons", IMGS_DIR / "make_icons.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def _micro_frames(mini: np.ndarray, icons) -> np.ndarray:
    """The 16x16 icon exactly as make_icons.process builds it, without going through disk."""
    palette = icons.extract_palette(list(mini))
    out = []
    for frame in mini:
        small = icons.binarize_alpha(icons.downscale(icons.smooth_alpha(frame), MICRO_SIZE))
        if (small[..., 3] == 255).sum() < icons.FATTEN_RATIO * (frame[..., 3] > 0).sum() / 4:
            small = icons.fatten(small)
        out.append(icons.snap_palette(small, palette))
    return np.stack(out)


def _micro_source(micro: np.ndarray, mini: np.ndarray) -> np.ndarray:
    """Nearest mini pixel of the same colour for every micro pixel, from the same frame if it has one.

    Icons snap to the palette of the whole animation, so a colour can be missing from its own frame.
    """
    source = np.zeros(micro.shape, dtype=np.int32)
    _, h, w = mini.shape
    for f, y, x in np.argwhere(micro > 0):
        fs, ys, xs = np.nonzero(mini == micro[f, y, x])
        best = np.argmin((fs != f) * 1e6 + (ys - (2 * y + 0.5)) ** 2 + (xs - (2 * x + 0.5)) ** 2)
        source[f, y, x] = fs[best] * h * w + ys[best] * w + xs[best]
    return source


def mon_names() -> list[str]:
    return sorted({p.name.lower().split("_")[0] for p in IMGS_DIR.glob("*_*.gif")})


def _load_art(name: str) -> tuple[list[str], dict[str, Anim]]:
    rgba = {}
    for path in sorted(IMGS_DIR.glob("*.gif"), key=lambda p: p.name.lower()):
        if path.name.lower().startswith(f"{name}_"):
            rgba[path.stem.lower()] = _read_gif(path)
    mini_name = f"{name}_mini"
    if mini_name in rgba:
        rgba[f"{name}_micro"] = (_micro_frames(rgba[mini_name][0], load_icon_maker()), rgba[mini_name][1])

    counts = Counter()
    packed = {}
    for key, (frames, _) in rgba.items():
        value = (frames[..., 0].astype(np.uint32) << 16) | (frames[..., 1].astype(np.uint32) << 8) | frames[..., 2]
        packed[key] = np.where(frames[..., 3] > 0, value + 1, 0)
        colors, n = np.unique(packed[key][packed[key] > 0], return_counts=True)
        counts.update(dict(zip(colors.tolist(), n.tolist())))
    order = [c for c, _ in sorted(counts.items(), key=lambda kv: (-kv[1], kv[0]))]

    anims = {}
    for key, value in packed.items():
        index = np.zeros(value.shape, dtype=np.uint8)
        for i, c in enumerate(order):
            index[value == c] = i + 1
        anims[key] = Anim(key, rgba[key][1], index)
    if mini_name in anims:
        anims[f"{name}_micro"].source = _micro_source(anims[f"{name}_micro"].index, anims[mini_name].index)
    return ["%06x" % (c - 1) for c in order], anims


def _shift(a: np.ndarray, dy: int, dx: int, fill=0) -> np.ndarray:
    """a moved by (dy, dx) over its last two axes, padded with `fill`."""
    out = np.full_like(a, fill)
    h, w = a.shape[-2:]
    out[..., max(dy, 0):h + min(dy, 0), max(dx, 0):w + min(dx, 0)] = \
        a[..., max(-dy, 0):h + min(-dy, 0), max(-dx, 0):w + min(-dx, 0)]
    return out


def _thin(mask: np.ndarray, block: int) -> np.ndarray:
    """Pixels of mask that no solid block x block square inside it covers."""
    corner = mask.copy()
    for dy in range(block):
        for dx in range(block):
            corner &= _shift(mask, -dy, -dx, False)
    covered = np.zeros_like(mask)
    for dy in range(block):
        for dx in range(block):
            covered |= _shift(corner, dy, dx, False)
    return mask & ~covered


def _line_block(size: int) -> int:
    """Lines are up to 2px wide on the 96px art and 1px on the minis."""
    return 3 if size > 48 else 2


def blobs(labels: np.ndarray):
    """Components of equal nonzero labels in one frame, as (label, ys, xs).

    4-connected, because a 1px diagonal line has to separate what is on either side of it.
    """
    h, w = labels.shape
    grid = labels.tolist()
    seen = [[False] * w for _ in range(h)]
    for y0, x0 in np.argwhere(labels > 0).tolist():
        if seen[y0][x0]:
            continue
        value = grid[y0][x0]
        seen[y0][x0] = True
        stack, ys, xs = [(y0, x0)], [], []
        while stack:
            y, x = stack.pop()
            ys.append(y)
            xs.append(x)
            for ny, nx in ((y - 1, x), (y + 1, x), (y, x - 1), (y, x + 1)):
                if 0 <= ny < h and 0 <= nx < w and not seen[ny][nx] and grid[ny][nx] == value:
                    seen[ny][nx] = True
                    stack.append((ny, nx))
        yield value, np.array(ys), np.array(xs)


def propose_lines(colors: list[str], anims: dict[str, Anim]) -> list[str]:
    """Dark colours that the art mostly draws thin."""
    dark = {i + 1 for i, c in enumerate(colors) if oklab(c)[0] < LINE_MAX_L}
    thin, total = Counter(), Counter()
    for anim in anims.values():
        if anim.source is not None:
            continue
        for i in dark:
            mask = anim.index == i
            thin[i] += int(_thin(mask, _line_block(anim.index.shape[-1])).sum())
            total[i] += int(mask.sum())
    return [colors[i - 1] for i in sorted(dark) if total[i] and thin[i] >= LINE_MIN_THIN_SHARE * total[i]]


def propose_parts(colors: list[str], anims: dict[str, Anim]) -> list[dict]:
    """Group a palette into ramps by hue. Greys and near-blacks are listed under every ramp, so their
    blobs settle by context, unless the mon is mostly grey: then the greys are its body.
    """
    hued = sorted((float(np.degrees(np.arctan2(*oklab(c)[[2, 1]]))) % 360, c)
                  for c in colors if chroma(c) >= NEUTRAL_CHROMA)
    groups = []
    if hued:
        gaps = [(hued[(i + 1) % len(hued)][0] - hued[i][0]) % 360 or 360 for i in range(len(hued))]
        start = (int(np.argmax(gaps)) + 1) % len(hued)
        groups = [[]]
        for k in range(len(hued)):
            i = (start + k) % len(hued)
            if k and gaps[i - 1] > HUE_GAP_DEG:
                groups.append([])
            groups[-1].append(hued[i][1])
    neutral = [c for c in colors if chroma(c) < NEUTRAL_CHROMA]
    total = sum(int((a.index > 0).sum()) for a in anims.values())
    body = [c for c in neutral if oklab(c)[0] >= LINE_MAX_L]
    grey = sum(int((a.index == colors.index(c) + 1).sum()) for a in anims.values() for c in body)
    if not groups or grey > MOSTLY_GREY_SHARE * total:
        shared = [c for c in neutral if c not in body]
        groups.append(body)
    else:
        shared = neutral
    return [{"name": f"ramp{i + 1}", "colors": g + shared} for i, g in enumerate(groups)]


def _ids(names: list[str], colors: list[str]) -> list[int]:
    return [colors.index(c) + 1 for c in names if c in colors]


def _size_limit(pixels: int, width: int) -> int:
    return max(pixels // (1 if width > 48 else MINI_BLOB_DIVISOR), 1)


def _grow(mask: np.ndarray, diagonal: bool = False) -> np.ndarray:
    grown = mask.copy()
    for dy in (-1, 0, 1):
        for dx in (-1, 0, 1):
            if (dy or dx) and (diagonal or not (dy and dx)):
                grown |= _shift(mask, dy, dx, False)
    return grown


def unchanged(index: np.ndarray) -> np.ndarray:
    """Opaque pixels that are the same as in the frame before, along with the 8 around them."""
    return ~_grow(index != np.roll(index, 1, 0), diagonal=True) & (index > 0)


def _steady(index: np.ndarray, zone: np.ndarray, where: np.ndarray | None = None) -> None:
    """Where nothing changes at or around a pixel over consecutive frames, give the whole run its
    commonest zone. Animations loop, so the last frame is followed by the first."""
    frames = index.shape[0]
    same = unchanged(index)
    if where is not None:
        same &= where & np.roll(where, 1, 0)
    for y, x in np.argwhere((same & (zone != np.roll(zone, 1, 0))).any(0)).tolist():
        joined = same[:, y, x]
        breaks = np.flatnonzero(~joined).tolist() or [0]
        for start, end in zip(breaks, breaks[1:] + [breaks[0] + frames]):
            run = np.arange(start, end) % frames
            zone[run, y, x] = Counter(zone[run, y, x].tolist()).most_common(1)[0][0]


def _roles(index: np.ndarray, line_ids: list[int]) -> np.ndarray:
    w = index.shape[-1]
    block, detail = _line_block(w), _size_limit(LINE_DETAIL_PIXELS, w)
    edge = _grow(index == 0, diagonal=True)  # the canvas border is a crop, not a silhouette
    role = np.full(index.shape, FILL, dtype=np.uint8)
    for i in line_ids:
        mask = index == i
        thin = _thin(mask, block)
        # What is left over around a solid patch is its rim, not a line.
        solid = mask & ~thin
        for _ in range(block - 1):
            solid = _grow(solid) & mask & ~(thin & edge)
        for f in range(index.shape[0]):
            for _, ys, xs in blobs(mask[f].astype(np.uint8)):
                small = len(ys) <= detail or thin[f, ys, xs].mean() >= LINE_MIN_THIN_SHARE
                if small and not edge[f, ys, xs].any():
                    solid[f, ys, xs] = False
        role[mask & ~solid] = CONTOUR
    role[(role == CONTOUR) & edge] = OUTLINE
    _steady(index, role)
    return role


def _tracks(labels: np.ndarray) -> list[tuple[int, list]]:
    """Blobs followed through the animation, as (label, [(frame, ys, xs), ...])."""
    tracks, before, before_blobs = [], None, []
    for f in range(labels.shape[0]):
        ids, now = np.full(labels.shape[1:], -1), []
        for value, ys, xs in blobs(labels[f]):
            track = None
            if before is not None:
                hits = Counter(before[ys, xs].tolist())
                hits.pop(-1, None)
                for b, n in hits.most_common(1):
                    old_value, old_size, old_track = before_blobs[b]
                    if old_value == value and n >= SAME_BLOB_OVERLAP * max(len(ys), old_size):
                        track = old_track
            if track is None:
                track = len(tracks)
                tracks.append((value, []))
            tracks[track][1].append((f, ys, xs))
            ids[ys, xs] = len(now)
            now.append((value, len(ys), track))
        before, before_blobs = ids, now
    return tracks


def _surroundings(track, part, scope, reach) -> Counter:
    """Weighted count of the known parts within `reach` pixels of a blob, nearest rings first."""
    _, h, w = part.shape
    votes = Counter()
    for f, ys, xs in track:
        y0, y1 = max(ys.min() - reach, 0), min(ys.max() + reach + 1, h)
        x0, x1 = max(xs.min() - reach, 0), min(xs.max() + reach + 1, w)
        ring = np.zeros((y1 - y0, x1 - x0), dtype=bool)
        ring[ys - y0, xs - x0] = True
        known = scope[f, y0:y1, x0:x1] & (part[f, y0:y1, x0:x1] != 255)
        for step in range(reach):
            grown = _grow(ring)
            for p, n in enumerate(np.bincount(part[f, y0:y1, x0:x1][grown & ~ring & known]).tolist()):
                if n:
                    votes[p] += n / 3 ** step
            ring = grown
    return votes


def _nearest(track, part, options: list[int]) -> int:
    """The part, out of options, with the pixel closest to this blob."""
    best = (np.inf, options[0])
    for f, ys, xs in track:
        for p in options:
            oy, ox = np.nonzero(part[f] == p)
            if len(oy):
                best = min(best, (float(((oy - ys.mean()) ** 2 + (ox - xs.mean()) ** 2).min()), p))
    return best[1]


def _claim_details(part, index, parts, colors) -> None:
    """Give small ringed blobs (eyes, claws) to the parts that ask for them with maxBlob."""
    for p, spec in enumerate(parts):
        if "maxBlob" not in spec:
            continue
        limit = _size_limit(spec["maxBlob"], index.shape[-1])
        is_ring = np.isin(index, _ids(spec.get("ringedBy") or [c for c in colors if oklab(c)[0] < LINE_MAX_L], colors))
        own = np.isin(index, _ids(spec["colors"], colors)) & ~is_ring
        for _, track in _tracks(own.astype(np.uint8)):
            if np.median([len(ys) for _, ys, _ in track]) > limit:
                continue
            ringed = total = 0
            for f, ys, xs in track:
                mask = np.zeros(index.shape[1:], dtype=bool)
                mask[ys, xs] = True
                ring = _grow(mask) & ~mask
                ringed, total = ringed + is_ring[f][ring].sum(), total + ring.sum()
            if ringed >= RINGED_SHARE * total:
                for f, ys, xs in track:
                    part[f, ys, xs] = p


def _claim_marks(part, index, parts, colors, line_ids, eyes: bool) -> None:
    """Give small blobs of a part's `marks` colours to it when it surrounds them, working outwards from
    what it has. An eye (a maxBlob part) takes any that touch it, but not past a line, which is its rim.
    Eyes go first; the others can only tell what they surround once the fill around it is settled.
    """
    enclosed = ~_grow(index == 0)
    is_line = np.isin(index, line_ids)
    taken = np.isin(part, [p for p, spec in enumerate(parts) if "maxBlob" in spec])
    for p, spec in enumerate(parts):
        if "marks" not in spec or ("maxBlob" in spec) != eyes:
            continue
        own = np.isin(index, _ids(spec["marks"], colors))
        limit = _size_limit(max(MARK_MAX_PIXELS, spec.get("maxBlob", 0)), index.shape[-1])
        for f in range(index.shape[0]):
            rest = [(ys, xs) for _, ys, xs in blobs(np.where(own[f] & (part[f] != p) & ~taken[f], index[f], 0))
                    if len(ys) <= limit and (enclosed[f, ys, xs].all() or not eyes)]
            while rest:
                near = _grow((part[f] == p) & ~is_line[f])
                joined = [b for b in rest if near[b].any() and (eyes or _surrounded(b, part[f] == p, is_line[f]))]
                if not joined:
                    break
                for b in joined:
                    part[f][b] = p
                rest = [b for b in rest if part[f][b][0] != p]


def _surrounded(blob, inside: np.ndarray, is_line: np.ndarray) -> bool:
    """Most of the pixels around a blob are inside, not counting lines."""
    mask = np.zeros(inside.shape, dtype=bool)
    mask[blob] = True
    around = _grow(mask) & ~mask & ~is_line
    return inside[around].sum() * 2 > around.sum()


def _line_owners(part, fill, todo, candidates, index, n_parts: int) -> None:
    """Give each line pixel to the fill nearest to it, judged together with the line either side of it
    so that a line between two parts does not alternate between them."""
    votes = np.zeros((n_parts, *index.shape), dtype=np.float32)
    for p in range(n_parts):
        ring = fill & (part == p)
        for step in range(3):
            grown = _grow(ring)
            votes[p] += (grown & ~ring & todo) / 3 ** step
            ring = grown
    for _ in range(2):
        total = votes.copy()
        for dy in (-1, 0, 1):
            for dx in (-1, 0, 1):
                if dy or dx:
                    total += _shift(votes, dy, dx) * 0.5
        votes = total * todo
    for i, options in candidates.items():
        mask = todo & (index == i)
        if not mask.any():
            continue
        own = votes[options][:, mask]
        part[mask] = np.array(options)[own.argmax(0)]
        for f, y, x in np.argwhere(mask)[own.max(0) == 0].tolist():
            part[f, y, x] = _nearest([(f, np.array([y]), np.array([x]))], np.where(fill, part, 255), options)


def _segment(anim: Anim, parts: list[dict], colors: list[str], lines: list[str]) -> None:
    index = anim.index
    reach = 4 if index.shape[-1] > 48 else 2
    candidates = {}
    for i, c in enumerate(colors):
        listed = [p for p, spec in enumerate(parts) if c in spec["colors"]]
        candidates[i + 1] = [p for p in listed if "maxBlob" not in parts[p]] or listed

    line_ids = _ids(lines, colors)
    role = _roles(index, line_ids)
    fill = role == FILL
    part = np.full(index.shape, 255, dtype=np.uint8)
    _claim_details(part, index, parts, colors)
    _claim_marks(part, index, parts, colors, line_ids, eyes=True)
    for i, options in candidates.items():
        if len(options) == 1:
            part[(index == i) & (part == 255)] = options[0]

    # Fill blobs of a shared colour, best-evidenced first so each can inform the next.
    pending = _tracks(np.where(fill & (part == 255), index, 0))
    boxes = [(min(t[0] for t in tr), max(t[0] for t in tr),
              min(t[1].min() for t in tr) - reach, max(t[1].max() for t in tr) + reach,
              min(t[2].min() for t in tr) - reach, max(t[2].max() for t in tr) + reach) for _, tr in pending]
    sizes = [sum(len(ys) for _, ys, _ in tr) / len(tr) for _, tr in pending]
    scores = [None] * len(pending)
    left = set(range(len(pending)))
    while left:
        for k in left:
            if scores[k] is None:
                color, track = pending[k]
                votes = {p: v / len(track) for p, v in _surroundings(track, part, fill, reach).items()
                         if p in candidates[color]}
                scores[k] = (sum(votes.values()) / sizes[k] ** 0.5, votes)
        best = max(sorted(left), key=lambda k: scores[k][0])
        left.remove(best)
        (color, track), votes = pending[best], scores[best][1]
        owner = max(votes, key=votes.get) if votes else _nearest(track, part, candidates[color])
        for f, ys, xs in track:
            part[f, ys, xs] = owner
        # Only blobs within reach of this one can have gained evidence.
        f0, f1, y0, y1, x0, x1 = boxes[best]
        for k in left:
            g0, g1, v0, v1, u0, u1 = boxes[k]
            if g0 <= f1 and f0 <= g1 and v0 <= y1 and y0 <= v1 and u0 <= x1 and x0 <= u1:
                scores[k] = None

    _claim_marks(part, index, parts, colors, line_ids, eyes=False)
    _line_owners(part, fill, ~fill & (part == 255) & (index > 0), candidates, index, len(parts))
    _steady(index, part, ~fill)  # fill was settled a whole blob at a time
    anim.part, anim.role = part, role


def parse_runs(runs: str):
    """`y:x0-x1 y:x ...` to pixel coordinates."""
    for run in runs.split():
        m = re.fullmatch(r"(\d+):(\d+)(?:-(\d+))?", run)
        if not m:
            raise ValueError(f"bad paint run {run!r}")
        y, x0 = int(m[1]), int(m[2])
        for x in range(x0, int(m[3] or x0) + 1):
            yield y, x


def _apply_paint(mon: Mon) -> None:
    """paint: {anim: {"art": digest, "frames": {frame: {"part/role": runs}}}}"""
    part_ids = {p["name"]: i for i, p in enumerate(mon.parts)}
    for name, entry in mon.config.get("paint", {}).items():
        anim = mon.anims.get(name)
        if anim is None or entry["art"] != anim.digest:
            mon.warnings.append(f"{name}: the art changed since it was painted; those corrections are ignored")
            continue
        for frame, zones in entry["frames"].items():
            for zone, runs in zones.items():
                part, role = zone.split("/")
                for y, x in parse_runs(runs):
                    anim.part[int(frame), y, x] = part_ids[part]
                    anim.role[int(frame), y, x] = ROLES.index(role)


def config_path(name: str) -> Path:
    return PALETTES_DIR / f"{name}.json"


def load_mon(name: str) -> Mon:
    colors, anims = _load_art(name)
    path = config_path(name)
    config = json.loads(path.read_text()) if path.exists() else {}
    mon = Mon(name, colors, anims, config)
    if "parts" in config:
        mon.parts = [{"name": part, **spec} for part, spec in config["parts"].items()]
    else:
        mon.parts = propose_parts(colors, anims)
    mon.lines = config.get("lines") or propose_lines(colors, anims)

    unlisted = [c for c in colors if not any(c in p["colors"] for p in mon.parts)]
    if unlisted:
        mon.warnings.append(f"colours in no part, kept as they are: {', '.join(unlisted)}")
        mon.parts = mon.parts + [{"name": "unlisted", "colors": unlisted, "locked": True}]

    for anim in anims.values():
        if anim.source is None:
            _segment(anim, mon.parts, colors, mon.lines)
            anim.auto_part, anim.auto_role = anim.part.copy(), anim.role.copy()
    _apply_paint(mon)
    for anim in anims.values():
        if anim.source is not None:
            mini = anims[f"{name}_mini"]
            anim.part = np.where(anim.index > 0, mini.part.ravel()[anim.source], 255).astype(np.uint8)
            anim.role = np.where(anim.index > 0, mini.role.ravel()[anim.source], 0).astype(np.uint8)
    return mon
