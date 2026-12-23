#!/usr/bin/env python3
"""Alternate-colour versions of the mon sprites: a visual editor, and the export of what it saves.

The editor recolours sprites by zone rather than by colour (see spriteZones.py), so the white of an
eye can stay put while the same white in the fur changes. Each mon's zones and named variants are
saved to drool/imgs/palettes/<mon>.json. A variant maps each original colour to a new one, separately
for every part and role.

Usage:
    python processing/spritePalettes.py edit [--port 8778] [--no-open]
    python processing/spritePalettes.py import <palettes.json>   # add what the editor's Export wrote
    python processing/spritePalettes.py export [variant ...]     # default: every variant
    python processing/spritePalettes.py site <dir>               # the editor as static files

Export writes drool/imgs/variants/<variant>/: a gif per sprite, plus the three packed sheets in the
same layout as the base ones, so spritesheet.json describes them too. Mons without the variant keep
their original colours in the sheets.
"""

import argparse
import base64
import hashlib
import json
import re
import shutil
import sys
import webbrowser
import zlib
from concurrent.futures import ProcessPoolExecutor
from http.server import HTTPServer, SimpleHTTPRequestHandler
from pathlib import Path

import numpy as np
from PIL import Image

# Add processing directory to path for local imports
sys.path.insert(0, str(Path(__file__).parent))

import spriteZones
from createMonSpritesheets import compact_json, run_pngout
from spriteZones import IMGS_DIR, PALETTES_DIR, ROLES, Mon, load_mon, mon_names

EDITOR_HTML = Path(__file__).parent / "paletteEditor.html"
VARIANTS_DIR = IMGS_DIR / "variants"
NAME_RE = re.compile(r"[a-z0-9]+(-[a-z0-9]+)*")
COLOR_RE = re.compile(r"[0-9a-f]{6}")
SHEETS = {"mon_spritesheet.png": 96, "mon_mini.png": 32, "mon_micro.png": 16}


def _pack(array: np.ndarray) -> str:
    return base64.b64encode(zlib.compress(array.tobytes(), 9)).decode()


def _zones(part: np.ndarray, role: np.ndarray) -> np.ndarray:
    """One byte per pixel: part * 3 + role, or 255 where transparent."""
    return np.where(part == 255, 255, part.astype(np.uint16) * len(ROLES) + role).astype(np.uint8)


def editor_record(name: str) -> dict:
    """Everything the editor page needs about one mon."""
    mon = load_mon(name)
    anims, pixels = {}, []
    for anim in mon.anims.values():
        frames, height, width = anim.index.shape
        record = {"frames": frames, "width": width, "height": height, "ms": anim.duration, "art": anim.digest}
        if anim.source is not None:  # the page looks its pixels up in the mini; 0 is transparent
            record["source"] = _pack(np.where(anim.index > 0, anim.source + 1, 0).astype("<i4"))
        else:
            zones = [_zones(anim.part, anim.role), _zones(anim.auto_part, anim.auto_role)]
            pixels.append(np.stack([anim.index, *zones], -1).reshape(-1, 3))
        anims[anim.view] = record
    # A mon only has a few dozen (colour, zone, automatic zone) combinations, so each pixel is one byte.
    slots, ids = np.unique(np.concatenate(pixels), axis=0, return_inverse=True)
    if len(slots) > 256:
        raise ValueError(f"{name}: {len(slots)} colour and zone combinations; the editor's format holds 256")
    config = {"lines": mon.lines, "parts": {p["name"]: _without_name(p) for p in mon.parts}, **mon.config}
    config.pop("paint", None)  # already in the zones
    return {
        "name": name, "colors": mon.colors, "warnings": mon.warnings, "parts": [{"name": p["name"]} for p in mon.parts],
        "config": config, "anims": anims, "slots": slots.tolist(), "pixels": _pack(ids.astype(np.uint8)),
    }


def _without_name(part: dict) -> dict:
    return {k: v for k, v in part.items() if k != "name"}


def _record_line(name: str) -> str:
    return json.dumps(editor_record(name), separators=(",", ":"))


_lines: dict[str, tuple[list, str]] = {}  # mon -> (its files when read, its line of the data)


def editor_data() -> bytes:
    """A JSON array with one mon per line. Only mons whose files changed since the last call are read again."""
    files = {name: [spriteZones.config_path(name)] for name in mon_names()}
    for path in IMGS_DIR.glob("*_*.gif"):
        files[path.name.lower().split("_")[0]].append(path)
    seen = {name: sorted((str(p), p.stat().st_mtime_ns) for p in paths if p.exists()) for name, paths in files.items()}
    stale = [name for name in files if _lines.get(name, (None,))[0] != seen[name]]
    if len(stale) > 1:
        with ProcessPoolExecutor() as pool:
            fresh = list(pool.map(_record_line, stale))
    else:
        fresh = map(_record_line, stale)
    _lines.update((name, (seen[name], line)) for name, line in zip(stale, fresh))
    return ("[\n" + ",\n".join(_lines[name][1] for name in files) + "\n]\n").encode()


def data_version(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()[:12]


def editor_page(data: bytes) -> bytes:
    """The page, told which sprites.json goes with it so that it can reuse the copy it kept."""
    return EDITOR_HTML.read_bytes().replace(b"const SPRITES = ''", f"const SPRITES = '{data_version(data)}'".encode(), 1)


def check_config(config: dict) -> list[str]:
    """Problems that would make a config unusable, in words the editor can show."""
    errors = []
    parts = config.get("parts", {})
    if not parts:
        errors.append("a mon needs at least one part")
    for part, spec in parts.items():
        if "/" in part or not part.strip():
            errors.append(f"part name {part!r} is empty or has a slash")
        errors += [f"{part}: bad colour {c!r}" for c in spec.get("colors", []) if not COLOR_RE.fullmatch(c)]
    for name, variant in config.get("variants", {}).items():
        if not NAME_RE.fullmatch(name):
            errors.append(f"variant name {name!r} must be lowercase words joined by dashes")
        for zone, colors in variant.get("colors", {}).items():
            part, _, role = zone.partition("/")
            if part not in parts or role not in ROLES:
                errors.append(f"{name}: unknown zone {zone!r}")
            errors += [f"{name}: bad colour {c!r}" for pair in colors.items() for c in pair if not COLOR_RE.fullmatch(c)]
    for anim, entry in config.get("paint", {}).items():
        for zones in entry["frames"].values():
            for zone, runs in zones.items():
                part, _, role = zone.partition("/")
                if part not in parts or role not in ROLES:
                    errors.append(f"{anim}: paint for unknown zone {zone!r}")
                for _ in spriteZones.parse_runs(runs):
                    pass
    return errors


def save_config(name: str, config: dict) -> list[str]:
    if name not in mon_names():
        return [f"unknown mon {name!r}"]
    errors = check_config(config)
    if not errors:
        PALETTES_DIR.mkdir(exist_ok=True)
        spriteZones.config_path(name).write_text(compact_json(config) + "\n")
    return errors


def import_palettes(path: Path) -> bool:
    """Add palettes the editor exported. A palette of the same name is replaced; the rest are kept."""
    configs, errors = {}, []
    for name, new in json.loads(path.read_text()).items():
        if name not in mon_names():
            errors.append(f"unknown mon {name!r}")
            continue
        file = spriteZones.config_path(name)
        config = json.loads(file.read_text()) if file.exists() else editor_record(name)["config"]
        variants = config.pop("variants", {}) | new["variants"]
        if "parts" in new:  # the sections were corrected too, so they come as a whole
            config.pop("paint", None)
            config |= {k: new[k] for k in ("parts", "paint") if k in new}
        configs[name] = config | {"variants": variants}
        errors += [f"{name}: {e}" for e in check_config(configs[name])]
    if errors:
        print("Nothing imported:\n" + "\n".join(f"⚠ {e}" for e in errors))
        return False
    for name, config in configs.items():
        save_config(name, config)
        print(f"✅ {name}: {', '.join(config['variants'])}")
    return True


# ---- export ----

def recolor(mon: Mon, view: str, variant: dict | None) -> tuple[np.ndarray, list[str]]:
    """RGBA frames of one animation in a variant's colours, and any slot the variant doesn't cover."""
    anim = mon.anims[f"{mon.name}_{view}"]
    out = np.zeros((*anim.index.shape, 4), dtype=np.uint8)
    missing = []
    mapped = (variant or {}).get("colors", {})
    recolored_parts = {zone.split("/")[0] for zone in mapped}
    slots = np.unique(np.stack([anim.part, anim.role, anim.index], -1)[anim.index > 0], axis=0)
    for part, role, index in slots.tolist():
        source, part_name = mon.colors[index - 1], mon.parts[part]["name"]
        target = mapped.get(f"{part_name}/{ROLES[role]}", {}).get(source)
        if target is None:
            target = source
            if part_name in recolored_parts:
                missing.append(f"{mon.name}_{view}: {part_name}/{ROLES[role]} #{source}")
        mask = (anim.index == index) & (anim.part == part) & (anim.role == role)
        out[mask] = [int(target[i:i + 2], 16) for i in (0, 2, 4)] + [255]
    return out, missing


def _sheet_cells(layout: dict):
    """(sheet, mon, view, positions) for every animation in spritesheet.json."""
    for key, entry in layout.items():
        mon, view = key.lower().removesuffix(".gif").split("_", 1)
        if view == "mini":
            yield "mon_mini.png", mon, "mini", entry["frames"]
            yield "mon_micro.png", mon, "micro", entry["micro"]["frames"]
        else:
            yield "mon_spritesheet.png", mon, view, entry["frames"]
            if "damageFront" in entry:
                yield "mon_spritesheet.png", mon, "front_damage", entry["damageFront"]["frames"]


def export(names: list[str] | None = None) -> bool:
    with ProcessPoolExecutor() as pool:
        mons = {mon.name: mon for mon in pool.map(load_mon, mon_names())}
    known = sorted({v for mon in mons.values() for v in mon.config.get("variants", {})})
    unknown = [n for n in names or [] if n not in known]
    if unknown or not known:
        print(f"No such variant: {', '.join(unknown)}" if unknown else "No variants saved yet")
        print(f"Saved variants: {', '.join(known) or 'none'}")
        return False

    icons = spriteZones.load_icon_maker()
    layout = json.loads((IMGS_DIR / "spritesheet.json").read_text())
    packed = {mon for _, mon, _, _ in _sheet_cells(layout)}
    problems = [w for mon in mons.values() for w in (f"{mon.name}: {w}" for w in mon.warnings)]
    problems += [f"{m}: not in spritesheet.json, so left out of the sheets; run createMonSpritesheets.py"
                 for m in mons if m not in packed]

    for name in names or known:
        out_dir = VARIANTS_DIR / name
        out_dir.mkdir(parents=True, exist_ok=True)
        frames, count = {}, 0
        for mon in mons.values():
            variant = mon.config.get("variants", {}).get(name)
            for anim in mon.anims.values():
                rgba, missing = recolor(mon, anim.view, variant)
                frames[mon.name, anim.view] = rgba
                problems += [f"{name}: {m} has no colour saved; open the mon in the editor and save it" for m in missing]
                if variant:
                    file = f"{mon.name}_{'icon' if anim.view == 'micro' else anim.view}.gif"
                    icons.save_gif(list(rgba), out_dir / file, duration=anim.duration, loop=0)
                    count += 1

        sheets = {}
        for file in SHEETS:
            with Image.open(IMGS_DIR / file) as base:
                sheets[file] = np.zeros((base.height, base.width, 4), dtype=np.uint8)
        for file, mon, view, positions in _sheet_cells(layout):
            art, size = frames[mon, view], SHEETS[file]
            if len(art) != len(positions):
                problems.append(f"{mon}_{view}: {len(art)} frames but spritesheet.json has {len(positions)}; "
                                "run createMonSpritesheets.py")
            for frame, (x, y) in zip(art, positions):
                sheets[file][y:y + size, x:x + size] = frame
        for file, pixels in sheets.items():
            Image.fromarray(pixels).save(out_dir / file)
            if shutil.which("pngout"):
                run_pngout(out_dir / file)
        print(f"✅ {name}: {count} gifs and {len(sheets)} sheets -> {out_dir.relative_to(IMGS_DIR.parent.parent)}")

    for problem in dict.fromkeys(problems):
        print(f"⚠ {problem}")
    return True


# ---- editor ----

class EditorHandler(SimpleHTTPRequestHandler):
    """Serves the page and its data, and nothing else from disk."""

    def do_GET(self):
        if self.path in ("/", "/index.html"):
            self._send(editor_page(editor_data()), "text/html; charset=utf-8")
        elif self.path == "/sprites.json":
            self._send(editor_data(), "application/json")
        elif self.path == "/version":
            self._send(data_version(editor_data()).encode(), "text/plain")
        else:
            self.send_error(404)

    def do_POST(self):
        # Only the editor page itself may write; a JSON body forces other sites through a preflight.
        if self.path != "/save" or self.headers.get("Content-Type") != "application/json":
            self.send_error(404)
            return
        try:
            payload = json.loads(self.rfile.read(int(self.headers.get("Content-Length") or 0)))
            errors = save_config(payload["mon"], payload["config"])
        except (KeyError, TypeError, AttributeError, ValueError) as e:
            errors = [f"{type(e).__name__}: {e}"]
        reply = {"errors": errors} if errors else {"errors": [], "version": data_version(editor_data())}
        self._send(json.dumps(reply).encode(), "application/json", 400 if errors else 200)

    def log_message(self, fmt, *args):
        if self.command == "POST":
            super().log_message(fmt, *args)

    def _send(self, body: bytes, content_type: str, status: int = 200):
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)


def edit(port: int, open_browser: bool) -> None:
    url = f"http://127.0.0.1:{port}"
    server = HTTPServer(("127.0.0.1", port), EditorHandler)
    editor_data()  # so the first page load is as quick as the rest
    print(f"chomp palette editor: {url}")
    print("Saving writes drool/imgs/palettes/<mon>.json. Ctrl-C to stop.")
    if open_browser:
        webbrowser.open(url)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        print("\nStopped.")
    finally:
        server.server_close()


def write_site(target: Path) -> None:
    target.mkdir(parents=True, exist_ok=True)
    data = editor_data()
    (target / "index.html").write_bytes(editor_page(data))
    (target / "sprites.json").write_bytes(data)
    print(f"✅ Static editor -> {target}")


def main():
    parser = argparse.ArgumentParser(description="Recolour the mon sprites by zone")
    commands = parser.add_subparsers(dest="command", required=True)
    p = commands.add_parser("edit", help="open the visual editor")
    p.add_argument("--port", type=int, default=8778, help="Port to serve on (default: 8778)")
    p.add_argument("--no-open", action="store_true", help="Do not open a browser window")
    p = commands.add_parser("import", help="add palettes exported from the editor")
    p.add_argument("file", type=Path)
    p = commands.add_parser("export", help="write gifs and sheets for saved variants")
    p.add_argument("variants", nargs="*", help="variant names (default: all)")
    p = commands.add_parser("site", help="write the editor as static files")
    p.add_argument("dir", type=Path)
    args = parser.parse_args()

    if args.command == "edit":
        edit(args.port, not args.no_open)
    elif args.command == "import":
        sys.exit(0 if import_palettes(args.file) else 1)
    elif args.command == "export":
        sys.exit(0 if export(args.variants) else 1)
    else:
        write_site(args.dir)


if __name__ == "__main__":
    main()
