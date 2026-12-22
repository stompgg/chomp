#!/usr/bin/env python3
"""Split the mon sprites into zones, so one source colour can be recoloured differently by context.

Every opaque pixel gets a slot (part, role, colour):
  part — which material it belongs to: a named colour ramp such as `fur` or `flame`. A colour may be
         listed under several parts; each blob of it then joins the part it is surrounded by.
  role — `fill`, `outline` (a line touching transparency) or `contour` (a line inside the body).
         Only a part's darkest, thinly drawn colours can be lines; a solid patch of one stays fill.

Parts live in drool/imgs/palettes/<mon>.json, as {name: {"colors": [...]}} plus, optionally:
  locked    — recipes leave the part alone unless they say otherwise (eyes)
  maxBlob   — the part claims only details up to this many pixels (at 96px) that are ringed by dark
              colours, or by `ringedBy` when given. This is how an eye glint is told from white fur.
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


def _surroundings(ys, xs, part, scope, shape, reach) -> Counter:
    """Weighted count of the known parts within `reach` pixels of a blob, nearest rings first."""
    h, w = shape
    y0, y1 = max(ys.min() - reach, 0), min(ys.max() + reach + 1, h)
    x0, x1 = max(xs.min() - reach, 0), min(xs.max() + reach + 1, w)
    ring = np.zeros((y1 - y0, x1 - x0), dtype=bool)
    ring[ys - y0, xs - x0] = True
    votes = Counter()
    for step in range(reach):
        grown = ring.copy()
        for dy, dx in ((1, 0), (-1, 0), (0, 1), (0, -1)):
            grown |= _shift(ring, dy, dx, False)
        near = part[y0:y1, x0:x1][(grown & ~ring) & scope[y0:y1, x0:x1]]
        for p in near[near != 255].tolist():
            votes[p] += 1 / 3 ** step
        ring = grown
    return votes


def _claim_details(part, index, fill, parts, colors, width) -> None:
    """Give small ringed blobs (eyes, claws) to the parts that ask for them with maxBlob."""
    for p, spec in enumerate(parts):
        if "maxBlob" not in spec:
            continue
        limit = max(spec["maxBlob"] // (1 if width > 48 else MINI_BLOB_DIVISOR), 1)
        ring_colors = spec.get("ringedBy") or [c for c in colors if oklab(c)[0] < LINE_MAX_L]
        is_ring = np.isin(index, [colors.index(c) + 1 for c in ring_colors if c in colors])
        own = np.isin(index, [colors.index(c) + 1 for c in spec["colors"] if c in colors]) & fill & ~is_ring
        for _, ys, xs in blobs(own.astype(np.uint8)):
            if len(ys) > limit:
                continue
            mask = np.zeros_like(own)
            mask[ys, xs] = True
            ring = _shift(mask, 1, 0) | _shift(mask, -1, 0) | _shift(mask, 0, 1) | _shift(mask, 0, -1)
            ring &= ~mask
            if ring.any() and is_ring[ring].mean() >= RINGED_SHARE:
                part[mask] = p


def _segment(anim: Anim, parts: list[dict], colors: list[str], lines: list[str]) -> None:
    index = anim.index
    _, h, w = index.shape
    reach = 4 if w > 48 else 2
    candidates = {}
    for i, c in enumerate(colors):
        listed = [p for p, spec in enumerate(parts) if c in spec["colors"]]
        candidates[i + 1] = [p for p in listed if "maxBlob" not in parts[p]] or listed

    line_mask = np.isin(index, [colors.index(c) + 1 for c in lines if c in colors])
    line_mask = _thin(line_mask, _line_block(w))
    empty = index == 0
    edge = np.zeros_like(empty)
    for dy in (-1, 0, 1):
        for dx in (-1, 0, 1):
            edge |= _shift(empty, dy, dx, False)  # the canvas border is a crop, not a silhouette
    role = np.where(line_mask, np.where(edge, OUTLINE, CONTOUR), FILL).astype(np.uint8)

    part = np.full(index.shape, 255, dtype=np.uint8)
    for i, options in candidates.items():
        if len(options) == 1:
            part[index == i] = options[0]

    for f in range(index.shape[0]):
        fill = role[f] == FILL
        _claim_details(part[f], index[f], fill, parts, colors, w)
        # Fill blobs of a shared colour, best-evidenced first so each can inform the next.
        pending = [b for b in blobs(np.where(fill & (part[f] == 255), index[f], 0))]
        scores = [None] * len(pending)
        while pending:
            for k, (color, ys, xs) in enumerate(pending):
                if scores[k] is None:
                    votes = _surroundings(ys, xs, part[f], fill, (h, w), reach)
                    votes = {p: v for p, v in votes.items() if p in candidates[color]}
                    scores[k] = (sum(votes.values()) / len(ys) ** 0.5, votes)
            best = max(range(len(pending)), key=lambda k: scores[k][0])
            color, ys, xs = pending.pop(best)
            votes = scores.pop(best)[1]
            part[f][ys, xs] = max(votes, key=votes.get) if votes else candidates[color][0]
            # Only blobs within reach of this one can have gained evidence.
            for k, (_, oy, ox) in enumerate(pending):
                if (oy.min() - reach <= ys.max() and ys.min() <= oy.max() + reach
                        and ox.min() - reach <= xs.max() and xs.min() <= ox.max() + reach):
                    scores[k] = None

        # Lines run around the whole body, so each line pixel follows whatever fill is nearest to it.
        for y, x in np.argwhere(~fill & (part[f] == 255)).tolist():
            votes = _surroundings(np.array([y]), np.array([x]), part[f], fill, (h, w), 3)
            votes = {p: v for p, v in votes.items() if p in candidates[index[f, y, x]]}
            part[f, y, x] = max(votes, key=votes.get) if votes else candidates[index[f, y, x]][0]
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
