#!/usr/bin/env python3
"""Create spritesheets from attack animation PNG files with JSON metadata.

Every frame is cut down to its ink. A frame in the JSON is [x, y, w, h, left, top]: where the ink sits
in the sheet, its size, and where it goes in the width x height frame. A blank frame is all zeros.
"""

import hashlib
import json
import math
import shutil
import subprocess
import sys
from pathlib import Path
from PIL import Image

DEFAULT_FRAME_SIZE = 96

# Special case: files with non-standard frame sizes (width, height)
# For most files, width == height (square frames)
# The chain_expansion pair is full-field: 360x180 for the desktop canvas (2:1),
# 240x180 for mobile's (4:3) — the same field drawn at two aspects, not scaled.
SPECIAL_FRAME_SIZES = {
    "stat_boost_player": (106, 106),
    "stat_debuff_player": (128, 128),  # Source 128x128, cropped to 106x106
    "chain_expansion": (360, 180),
    "chain_expansion_sm": (240, 180),
}

# Special case: files that need cropping (top, right, bottom, left) - applied before flip
FRAME_CROP = {
    "stat_debuff_player": (22, 11, 0, 11),  # Crop 128x128 to 106x106
}

# Special case: files that need vertical flip applied to each frame
VERTICAL_FLIP_FILES = {"stat_boost_enemy", "stat_debuff_player"}

# Output files to exclude from input scanning
OUTPUT_FILES = {"attack_spritesheet.png", "non_standard_spritesheet.png"}

# Moves packed into a file of their own, so only battles that use them load it.
# Maps source name -> frame size. `<name>_under.png` holds the frames drawn beneath the mons.
OWN_SHEETS = {
    "time_flip": (360, 180),
    "time_flip_dbl": (360, 180),
    "time_flip_sm": (240, 180),
    "time_flip_sm_dbl": (240, 180),
    "thorns_and_shrapnel": (192, 192),
    "thorns_and_shrapnel_opp": (192, 192),
    "feed_the_machine": (192, 192),
    "iron_wall": (192, 192),
    "iron_wall_opp": (192, 192),
    "snack_break": (192, 192),
    "snack_break_opp": (192, 192),
    "water_claw": (192, 192),
    "thunderclap": (192, 192),
    "creeping_vines": (192, 192),
    "blow": (192, 192),
    "cloud_strike": (192, 192),
    "big_bite": (192, 192),
    "bull_rush": (192, 192),
    "brain_scramble": (192, 192),
    "old_vengeance": (192, 192),
    "old_vengeance_payback": (192, 192),
    "rock_pull": (192, 192),
    "all_in_1": (192, 192),
    "all_in_2": (192, 192),
    "all_in_3": (192, 192),
    "all_in_4": (192, 192),
    "all_in_5": (192, 192),
    "pistol_squat": (192, 192),
    "rock_pull_self": (192, 192),
    "rock_pull_self_opp": (192, 192),
    "impending_doom": (192, 192),
    "holy_water_claw": (192, 192),
    "foul_language": (192, 192),
    "overflow": (192, 192),
    "overflow_big": (192, 192),
    "renormalize": (192, 192),
    "renormalize_opp": (192, 192),
    "osteoporosis": (192, 192),
    "heat_beacon": (192, 192),
    "heat_beacon_opp": (192, 192),
    "color_launch": (192, 192),
    "color_launch_big": (192, 192),
}
UNDER_SUFFIX = "_under"
OWN_SHEETS_JSON = "own_spritesheets.json"
OWN_SHEETS_DIR = "own"


def find_valid_attack_pngs(directory: str) -> list[tuple[str, int, int, tuple[int, int], tuple[int, int]]]:
    """Find all PNG files whose dimensions are evenly divisible by their frame size.

    Returns list of (path, cols, rows, source_frame_size, output_frame_size) tuples.
    Frame sizes are (width, height) tuples.
    """
    result = []
    for f in sorted(Path(directory).glob("*.png")):
        if f.name in OUTPUT_FILES or f.stem.removesuffix(UNDER_SUFFIX) in OWN_SHEETS:
            continue
        try:
            name = f.stem
            size_info = SPECIAL_FRAME_SIZES.get(name)
            if size_info:
                source_w, source_h = size_info
                # Calculate output size after cropping
                crop = FRAME_CROP.get(name)
                if crop:
                    top, right, bottom, left = crop
                    output_w = source_w - left - right
                    output_h = source_h - top - bottom
                else:
                    output_w, output_h = source_w, source_h
            else:
                source_w = source_h = output_w = output_h = DEFAULT_FRAME_SIZE

            with Image.open(f) as img:
                w, h = img.size
                if w % source_w == 0 and h % source_h == 0:
                    cols = w // source_w
                    rows = h // source_h
                    result.append((str(f), cols, rows, (source_w, source_h), (output_w, output_h)))
                else:
                    print(f"⚠ Skipping {f.name}: {w}x{h} not divisible by {source_w}x{source_h}")
        except Exception as e:
            print(f"Warning: Could not read {f}: {e}")
    return result


def extract_frames_from_spritesheet(
    png_path: str, cols: int, rows: int, frame_size: tuple[int, int] = (DEFAULT_FRAME_SIZE, DEFAULT_FRAME_SIZE),
    crop: tuple[int, int, int, int] | None = None, vertical_flip: bool = False
) -> list[Image.Image]:
    """Extract all frames from a spritesheet PNG (left-to-right, top-to-bottom).

    Args:
        frame_size: (width, height) of each frame
        crop: Optional (top, right, bottom, left) pixels to crop from each frame.
              Applied before vertical flip.
    """
    frames = []
    frame_w, frame_h = frame_size
    with Image.open(png_path) as img:
        img = img.convert('RGBA')
        for row in range(rows):
            for col in range(cols):
                x = col * frame_w
                y = row * frame_h
                frame = img.crop((x, y, x + frame_w, y + frame_h))
                if crop:
                    top, right, bottom, left = crop
                    frame = frame.crop((left, top, frame_w - right, frame_h - bottom))
                if vertical_flip:
                    frame = frame.transpose(Image.FLIP_TOP_BOTTOM)
                frames.append(frame.copy())
    return frames


def shelf_pack(sizes: list[tuple[int, int]]) -> tuple[tuple[int, int], list[tuple[int, int]]]:
    """Place rectangles in rows, tallest first, at whichever width near a square wastes least."""
    order = sorted(range(len(sizes)), key=lambda i: (-sizes[i][1], -sizes[i][0], i))
    widest = max(w for w, _ in sizes)
    side = math.sqrt(sum(w * h for w, h in sizes))
    best = None
    for step in range(41):
        limit = max(widest, int(side * (0.7 + step * 0.03)))
        positions = [(0, 0)] * len(sizes)
        x = y = shelf = used = 0
        for i in order:
            w, h = sizes[i]
            if x + w > limit:
                x, y, shelf = 0, y + shelf, 0
            positions[i] = (x, y)
            x, shelf = x + w, max(shelf, h)
            used = max(used, x)
        size = (used, y + shelf)
        if best is None or size[0] * size[1] < best[0][0] * best[0][1]:
            best = (size, positions)
    return best


def pack_animations(
    animations: dict[str, dict[str, list[Image.Image]]], existing: dict[str, dict]
) -> tuple[Image.Image, dict[str, dict]]:
    """Pack each animation's layers into one sheet, drawing any repeated ink once.

    `existing` is the previous metadata, whose msPerFrame values are kept.
    """
    inks: list[Image.Image] = []
    index_of: dict[tuple[tuple[int, int], str], int] = {}
    placed: dict[str, dict[str, list[tuple[int, int, int] | None]]] = {}
    for name, layers in animations.items():
        placed[name] = {}
        for layer, frames in layers.items():
            placed[name][layer] = []
            for frame in frames:
                box = frame.getchannel("A").getbbox()
                if box is None:
                    placed[name][layer].append(None)
                    continue
                ink = frame.crop(box)
                key = (ink.size, hashlib.md5(ink.tobytes()).hexdigest())
                if key not in index_of:
                    index_of[key] = len(inks)
                    inks.append(ink)
                placed[name][layer].append((index_of[key], box[0], box[1]))

    size, positions = shelf_pack([ink.size for ink in inks])
    sheet = Image.new("RGBA", size, (0, 0, 0, 0))
    for ink, position in zip(inks, positions):
        sheet.paste(ink, position)

    def entry(place: tuple[int, int, int] | None) -> list[int]:
        if place is None:
            return [0] * 6
        index, left, top = place
        return [*positions[index], *inks[index].size, left, top]

    metadata = {}
    for name, layers in animations.items():
        width, height = layers["frames"][0].size
        metadata[name] = {
            "msPerFrame": existing.get(name, {}).get("msPerFrame", 100),
            "width": width,
            "height": height,
            **{layer: [entry(place) for place in places] for layer, places in placed[name].items()},
        }
    return sheet, metadata


def run_oxipng(png_path: Path) -> None:
    """Run oxipng compression on a PNG file."""
    try:
        result = subprocess.run(
            ["oxipng", "-o", "6", "--strip", "safe", str(png_path)],
            capture_output=True,
            text=True,
            timeout=300
        )
        if result.returncode == 0:
            print(f"  ✓ Compressed with oxipng")
        else:
            print(f"  ⚠ oxipng warning (non-zero exit): {result.returncode}")
    except FileNotFoundError:
        print(f"  ⚠ oxipng not found, skipping compression")
    except subprocess.TimeoutExpired:
        print(f"  ⚠ oxipng timed out")
    except Exception as e:
        print(f"  ⚠ oxipng error: {e}")


def save_sheet(sheet: Image.Image, path: Path, munch_dir: Path) -> None:
    """Save a sheet through oxipng, and copy it into munch's assets if munch is checked out."""
    path.parent.mkdir(exist_ok=True)
    sheet.save(path, "PNG")
    print(f"✅ {path.name}: {sheet.size[0]}x{sheet.size[1]}")
    run_oxipng(path)
    if munch_dir.parent.exists():
        munch_dir.mkdir(exist_ok=True)
        shutil.copyfile(path, munch_dir / path.name)


def compact_json(obj, indent=2):
    """JSON with objects indented but all arrays inline."""
    def format_value(v, level):
        if isinstance(v, dict):
            if not v:
                return '{}'
            items = []
            for k, val in v.items():
                items.append(' ' * (level + indent) + json.dumps(k) + ': ' + format_value(val, level + indent))
            return '{\n' + ',\n'.join(items) + '\n' + ' ' * level + '}'
        elif isinstance(v, list):
            return json.dumps(v)
        else:
            return json.dumps(v)
    return format_value(obj, 0)


def pack_own_sheets(source_dir: Path, munch_assets_dir: Path) -> None:
    """Pack each OWN_SHEETS move, both layers together, into own/<name>.png."""
    json_path = source_dir / OWN_SHEETS_JSON
    existing = json.loads(json_path.read_text()) if json_path.exists() else {}
    metadata = {}

    for name, size in OWN_SHEETS.items():
        layers = {}
        for key, stem in (("frames", name), ("underFrames", name + UNDER_SUFFIX)):
            path = source_dir / f"{stem}.png"
            if not path.exists():
                continue
            with Image.open(path) as img:
                w, h = img.size
            if w % size[0] or h % size[1]:
                raise ValueError(f"{path.name}: {w}x{h} not divisible by {size[0]}x{size[1]}")
            layers[key] = extract_frames_from_spritesheet(str(path), w // size[0], h // size[1], size)
        if not layers:
            continue
        if "frames" not in layers:
            raise ValueError(f"{name}{UNDER_SUFFIX}.png has no {name}.png to go with it")
        if "underFrames" in layers and len(layers["underFrames"]) != len(layers["frames"]):
            raise ValueError(
                f"{name}: {len(layers['frames'])} frames over, {len(layers['underFrames'])} under"
            )

        sheet, packed = pack_animations({name: layers}, existing)
        save_sheet(sheet, source_dir / OWN_SHEETS_DIR / f"{name}.png", munch_assets_dir / OWN_SHEETS_DIR)
        metadata.update(packed)

    if metadata:
        json_path.write_text(compact_json(metadata))
        print(f"✅ Own-sheet metadata saved to: {json_path}")


def create_attack_spritesheets(png_files: list[tuple[str, int, int, tuple[int, int], tuple[int, int]]], output_dir: str):
    """Create the shared attack spritesheets with their metadata, then the own-file ones."""
    output_path = Path(output_dir)
    munch_assets_dir = Path(__file__).parent.parent.parent / "munch" / "src" / "assets" / "attacks"
    if not munch_assets_dir.exists():
        print(f"\n⚠ Munch directory not found, skipping copy: {munch_assets_dir}")

    standard, non_standard = {}, {}
    for png_path, cols, rows, source_size, output_size in png_files:
        name = Path(png_path).stem
        group = standard if output_size == (DEFAULT_FRAME_SIZE, DEFAULT_FRAME_SIZE) else non_standard
        group[name] = {"frames": extract_frames_from_spritesheet(
            png_path, cols, rows, source_size, FRAME_CROP.get(name), name in VERTICAL_FLIP_FILES
        )}

    for sheet_name, animations in (("attack_spritesheet", standard), ("non_standard_spritesheet", non_standard)):
        if not animations:
            continue
        json_path = output_path / f"{sheet_name}.json"
        existing = json.loads(json_path.read_text()) if json_path.exists() else {}
        sheet, metadata = pack_animations(animations, existing)
        save_sheet(sheet, output_path / f"{sheet_name}.png", munch_assets_dir)
        json_path.write_text(compact_json(metadata))

    pack_own_sheets(output_path, munch_assets_dir)


def run(target_dir: str = None) -> bool:
    """
    Run attack spritesheet generation. Returns True on success, False on failure.

    Args:
        target_dir: Directory containing attack PNG files. Defaults to drool/imgs/attacks/
    """
    if target_dir is None:
        target_dir = str(Path(__file__).parent.parent / "drool" / "imgs" / "attacks")

    if not Path(target_dir).is_dir():
        print(f"Error: Directory '{target_dir}' does not exist")
        return False

    print(f"Searching for attack PNG files in: {target_dir}\n")
    png_files = find_valid_attack_pngs(target_dir)

    if not png_files:
        print("No valid attack PNG files found (dimensions must be divisible by frame size)")
        return False

    print(f"\nFound {len(png_files)} valid PNG files:")
    for png_path, cols, rows, source_size, output_size in png_files:
        source_w, source_h = source_size
        output_w, output_h = output_size
        if source_size != output_size:
            size_info = f"{source_w}x{source_h}→{output_w}x{output_h}"
        else:
            size_info = f"{output_w}x{output_h}"
        print(f"  - {Path(png_path).name} ({cols}x{rows} = {cols * rows} frames @ {size_info})")

    create_attack_spritesheets(png_files, target_dir)
    print("\n✅ Done!")
    return True


def main():
    """CLI entry point."""
    target_dir = sys.argv[1] if len(sys.argv) >= 2 else None
    if not run(target_dir):
        sys.exit(1)


if __name__ == "__main__":
    main()

