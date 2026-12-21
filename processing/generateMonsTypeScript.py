#!/usr/bin/env python3
"""
Script to combine mons.csv, moves.csv, and abilities.csv into a TypeScript const data structure.
"""

import csv
import json
import re
import sys
from decimal import ROUND_HALF_UP, Decimal
from pathlib import Path
from typing import Dict, List, Any

from types_enum import REAL_TYPE_NAMES
from packMoves import find_json_moves, inline_params_from_csv, pack_move, parse_constants
from createAddressAndABIs import to_screaming_snake_case


def to_address_key(name: str) -> str:
    """Address-registry key for a move/ability display name. Shares the slugifier with
    createAddressAndABIs so `Address.X` here always names a key that exists there."""
    return to_screaming_snake_case(name)


def to_spritesheet_key(name: str) -> str:
    """Spritesheet key for a move name — same slug as the address key, lowercased."""
    return to_screaming_snake_case(name).lower()


def _format_percent(value: float) -> str:
    """Render a percentage with at most 1 decimal place, halves rounded up (trailing .0 dropped)."""
    rounded = Decimal(repr(value)).quantize(Decimal("0.1"), rounding=ROUND_HALF_UP)
    if rounded == rounded.to_integral_value():
        return f"{int(rounded)}%"
    return f"{rounded}%"


def substitute_description(
    description: str, constants: Dict[str, int], allow_unknown: bool = False
) -> str:
    """Replace {NAME} / {NAME:frac} / {NAME:num} tokens with their constant's value.

    {NAME:num} renders the plain number (turns, stamina, power). Everything else renders as a
    percentage: a fraction (100/value) when it carries :frac or its name ends in _DENOM,
    otherwise the constant is already a percent.
    Unknown tokens pass through raw; with allow_unknown they do so silently — a battle
    template intentionally leaves live tokens for MoveDynamic resolvers to fill at runtime.
    """

    def repl(m: re.Match) -> str:
        name, modifier = m.group(1), m.group(2)
        if name not in constants:
            if not allow_unknown:
                print(f"⚠ description token {{{name}}} has no matching Constants entry — left raw")
            return m.group(0)
        value = constants[name]
        if modifier == "num":
            return str(value)
        is_frac = modifier == "frac" or name.endswith("_DENOM")
        return _format_percent(100.0 / value if is_frac else float(value))

    return re.sub(r"\{(\w+)(?::(\w+))?\}", repl, description or "")


def read_csv(file_path: str) -> List[Dict[str, str]]:
    """Read a CSV file and return list of row dicts."""
    with open(file_path, "r", encoding="utf-8") as f:
        return list(csv.DictReader(f))


def read_json(file_path: str) -> Dict[str, Any]:
    """Read a JSON file and return the data."""
    with open(file_path, "r", encoding="utf-8") as f:
        return json.load(f)


# Global playback speedup applied to every sprite/attack frame delay. Authored
# source-GIF delays are 100ms (10fps) / 200ms (5fps) / 50ms (20fps); dividing by
# 1.2 yields ~12 / 6 / 24 fps without re-encoding any art, preserving each
# animation's relative timing.
FRAME_RATE_SPEEDUP = 1.2


def build_sprite_config(
    spritesheet_url: str,
    source: Dict[str, Any],
    frame_width: int,
    frame_height: int,
    loop: bool,
) -> Dict[str, Any]:
    """Build a sprite animation config from source data."""
    config = {
        "spritesheetUrl": spritesheet_url,
        "frames": source["frames"],
        "frameWidth": frame_width,
        "frameHeight": frame_height,
        "frameDurationMs": round(source.get("msPerFrame", 100) / FRAME_RATE_SPEEDUP),
        "loop": loop,
    }
    if source.get("underFrames"):
        config["underFrames"] = source["underFrames"]
    # Only front/back idle entries carry content bounds; scopes the fields to those.
    for bound in ("contentTop", "contentBottom", "contentLeft", "contentRight"):
        if source.get(bound) is not None:
            config[bound] = source[bound]
    # Ground shadows carry the footprint center column (cx) used to align the blob under the mon.
    if source.get("cx") is not None:
        config["cx"] = source["cx"]
    return config


# Moves whose animation depends on the runtime branch taken.
# Maps move name → { variant key → spritesheet key }. The variant key is what
# the renderer picks by; the spritesheet key is looked up in attack/non_standard
# data the same way a normal move's lookup runs. All variants share a single
# spritesheet (currently attack_spritesheet.png).
MOVE_SPRITE_VARIANTS: Dict[str, Dict[str, str]] = {
    "Gachachacha": {
        "normal": "gachachacha_carrots",
        "oppKO": "gachachacha_bunnies",
        "selfKO": "gachachacha_skulls",
    },
    # Keys match the branchClassifier in munch's contract-profiles.ts, which maps
    # the submitted mode-select pick to fire / ice / lightning.
    "Modal Bolt": {
        "fire": "modal_bolt_fire",
        "ice": "modal_bolt_ice",
        "lightning": "modal_bolt_lightning",
    },
    # What Rubikid called, not whether the call was right.
    "Preordain": {
        "move": "preordain_move",
        "switch": "preordain_switch",
        "rest": "preordain_rest",
    },
    "Time Flip": {
        "cast": "time_flip",
        "cancel": "time_flip",
    },
}

# (move name, variant key) pairs that play their sheet backwards.
REVERSED_VARIANTS = {("Time Flip", "cancel")}

# Sheet-name suffix -> the SpriteContext (munch types/animation.ts) that sheet replaces the base in.
ALT_SUFFIXES: Dict[str, str] = {
    "_sm": "mobile",
    "_dbl": "doubles",
    "_sm_dbl": "mobileDoubles",
    "_opp": "fromOpponent",
}

# Overlays that sit on the target's floor line instead of centering on its frame.
FLOOR_ANCHORED_MOVES = {"Thorns And Shrapnel"}
# Overlays that play on every mon of the target's side.
WHOLE_SIDE_MOVES = {"Thorns And Shrapnel"}

# Maps move name → attack-overlay placement. Absent means the default 'target'
# (overlay drawn on the opposing mon); 'canvas-center' lifts it to the middle
# of the battle canvas. Renderer-only per-move metadata with no CSV column —
# same kind of override as MOVE_SPRITE_VARIANTS, keyed by exact move name.
MOVE_OVERLAY_PLACEMENT: Dict[str, str] = {
    "Gachachacha": "canvas-center",
    # Self-buffs play on the caster, not the opposing mon.
    "Sanctify": "self",
    "Holy Molt": "self",
    "Triple Think": "self",
    "Loop": "self",
    "Feed The Machine": "self",
    # Battlefield effect — the overlay spans the whole field, not one mon.
    "Chain Expansion": "canvas-full",
    "Time Flip": "canvas-full",
}

# Maps move name → the spritesheet key holding its narrower mobile-aspect sheet.
# Only full-field overlays need one: the desktop field is 2:1 (360x180 source) and
# mobile is 4:3 (240x180), so a single sheet can't serve both. The renderer falls
# back to `sprite` when a move has no entry here.
MOVE_MOBILE_SPRITE: Dict[str, str] = {
    "Chain Expansion": "chain_expansion_sm",
}


def own_alt_keys(key: str, own_spritesheet_data: Dict[str, Any]) -> Dict[str, str]:
    """Map each SpriteContext that has a redrawn sheet for `key` to that sheet's name."""
    return {
        context: key + suffix
        for suffix, context in ALT_SUFFIXES.items()
        if key + suffix in own_spritesheet_data
    }


def reverse_frames(config: Dict[str, Any]) -> Dict[str, Any]:
    """The same animation played backwards, in every layout."""
    reversed_config = dict(config)
    for layer in ("frames", "underFrames"):
        if layer in config:
            reversed_config[layer] = config[layer][::-1]
    if "alts" in config:
        reversed_config["alts"] = {c: reverse_frames(alt) for c, alt in config["alts"].items()}
    return reversed_config


def apply_overlay_flags(move_name: str, config: Dict[str, Any]) -> None:
    """Set the per-move overlay flags on a config and all of its alternates."""
    for cfg in (config, *config.get("alts", {}).values()):
        if move_name in FLOOR_ANCHORED_MOVES:
            cfg["floorAnchored"] = True
        if move_name in WHOLE_SIDE_MOVES:
            cfg["wholeSide"] = True


def _resolve_sprite_for_key(
    key: str,
    attack_spritesheet_data: Dict[str, Any],
    non_standard_spritesheet_data: Dict[str, Any],
    own_spritesheet_data: Dict[str, Any],
) -> Dict[str, Any] | None:
    """Resolve a single spritesheet key to a SpriteAnimationConfig dict."""
    if key in own_spritesheet_data:
        config, *alts = [
            build_sprite_config(
                f"/assets/attacks/own/{sheet_key}.png",
                own_spritesheet_data[sheet_key],
                frame_width=own_spritesheet_data[sheet_key]["width"],
                frame_height=own_spritesheet_data[sheet_key]["height"],
                loop=False,
            )
            for sheet_key in (key, *own_alt_keys(key, own_spritesheet_data).values())
        ]
        if alts:
            config["alts"] = dict(zip(own_alt_keys(key, own_spritesheet_data), alts))
        return config
    if key in attack_spritesheet_data:
        source_data = attack_spritesheet_data[key]
        return build_sprite_config(
            "/assets/attacks/attack_spritesheet.png",
            source_data,
            frame_width=source_data.get("width", 96),
            frame_height=source_data.get("height", 96),
            loop=False,
        )
    if key in non_standard_spritesheet_data:
        source_data = non_standard_spritesheet_data[key]
        return build_sprite_config(
            "/assets/attacks/non_standard_spritesheet.png",
            source_data,
            frame_width=source_data.get("width", 106),
            frame_height=source_data.get("height", 106),
            loop=False,
        )
    return None


def build_attack_sprite(
    move_name: str,
    attack_spritesheet_data: Dict[str, Any],
    non_standard_spritesheet_data: Dict[str, Any],
    own_spritesheet_data: Dict[str, Any],
) -> tuple[Dict[str, Any] | None, set[str]]:
    """Build sprite config for an attack move.

    Returns (config, matched_keys). config is either a single SpriteAnimationConfig
    or a MoveSpriteVariants dict; matched_keys is the set of spritesheet keys
    consumed (so find_non_standard_sprites can exclude them).
    """
    matched: set[str] = set()

    # Multi-variant moves take precedence — exact name match, not slugified.
    variants_cfg = MOVE_SPRITE_VARIANTS.get(move_name)
    if variants_cfg:
        variants: Dict[str, Any] = {}
        for variant_key, sheet_key in variants_cfg.items():
            sprite = _resolve_sprite_for_key(
                sheet_key, attack_spritesheet_data, non_standard_spritesheet_data, own_spritesheet_data
            )
            if sprite is None:
                print(f"⚠ {move_name}: variant '{variant_key}' missing spritesheet entry '{sheet_key}'")
                continue
            if (move_name, variant_key) in REVERSED_VARIANTS:
                sprite = reverse_frames(sprite)
            apply_overlay_flags(move_name, sprite)
            variants[variant_key] = sprite
            matched.add(sheet_key)
        return (variants or None, matched)

    key = to_spritesheet_key(move_name)
    sprite = _resolve_sprite_for_key(
        key, attack_spritesheet_data, non_standard_spritesheet_data, own_spritesheet_data
    )
    if sprite is not None:
        apply_overlay_flags(move_name, sprite)
        matched.add(key)
    return sprite, matched


def build_sprites(
    mon_name_lower: str,
    spritesheet_data: Dict[str, Any],
    shadow_data: Dict[str, Any],
) -> Dict[str, Any]:
    """Build sprite configurations for a mon."""
    sprites = {}

    # Define sprite variants: (side, output_key, data_key, spritesheet, loops)
    SPRITE_VARIANTS = [
        ("front", "frontIdle", None, "mon_spritesheet.png", True),
        ("front", "frontHurt", "damageFront", "mon_spritesheet.png", False),
        ("back", "backIdle", None, "mon_spritesheet.png", True),
    ]

    for side, output_key, data_key, sheet, loops in SPRITE_VARIANTS:
        side_data = spritesheet_data.get(f"{mon_name_lower}_{side}.gif", {})
        if not side_data:
            continue

        # Idle animations use root-level frames; the others are nested under their data key
        source = side_data if data_key is None else side_data.get(data_key, {})
        if not source or "frames" not in source:
            continue

        sprites[output_key] = build_sprite_config(
            f"/assets/mons/all/{sheet}",
            source,
            frame_width=96,
            frame_height=96,
            loop=loops,
        )

    # 32x32 mini sprite (looping idle) lives at the top level of the
    # *_mini.gif entry; the 16x16 micro sprite lives under its `micro` sub-key.
    mini_data = spritesheet_data.get(f"{mon_name_lower}_mini.gif", {})
    if mini_data and "frames" in mini_data:
        sprites["mini"] = build_sprite_config(
            "/assets/mons/all/mon_mini.png",
            mini_data,
            frame_width=32,
            frame_height=32,
            loop=True,
        )

    micro_source = mini_data.get("micro") if mini_data else None
    if micro_source and "frames" in micro_source:
        sprites["micro"] = build_sprite_config(
            "/assets/mons/all/mon_micro.png",
            micro_source,
            frame_width=16,
            frame_height=16,
            loop=True,
        )

    # Per-frame ground shadow (one blob per front idle frame, looping in lockstep).
    shadow_source = shadow_data.get(mon_name_lower)
    if shadow_source and "frames" in shadow_source:
        sprites["shadow"] = build_sprite_config(
            "/assets/mons/all/mon_shadow.png",
            shadow_source,
            frame_width=96,
            frame_height=96,
            loop=True,
        )

    return sprites


def read_mons_data(
    file_path: str,
    spritesheet_data: Dict[str, Any],
    shadow_data: Dict[str, Any],
) -> Dict[int, Dict[str, Any]]:
    """Read mons.csv and return a dictionary keyed by mon ID."""
    mons_data = {}

    for row in read_csv(file_path):
        mon_id = int(row["Id"])
        mon_name_lower = row["Name"].lower()

        mons_data[mon_id] = {
            "id": mon_id,
            "name": row["Name"],
            "flavor": row.get("Flavor", ""),
            "sprites": build_sprites(mon_name_lower, spritesheet_data, shadow_data),
            "stats": {
                "hp": int(row["HP"]),
                "attack": int(row["Attack"]),
                "defense": int(row["Defense"]),
                "specialAttack": int(row["SpecialAttack"]),
                "specialDefense": int(row["SpecialDefense"]),
                "speed": int(row["Speed"]),
            },
            "type1": row["Type1"],
            "type2": row["Type2"] if row["Type2"] != "NA" else None,
            "moves": [],
            "ability": {"address": "", "name": "", "effect": ""},
        }

    return mons_data


def read_moves_data(
    file_path: str,
    attack_spritesheet_data: Dict[str, Any],
    non_standard_spritesheet_data: Dict[str, Any],
    own_spritesheet_data: Dict[str, Any],
    json_moves: Dict[str, Dict[str, dict]],
) -> tuple[Dict[str, List[Dict[str, Any]]], set[str]]:
    """Read moves.csv and return a dictionary keyed by mon name, plus set of all move keys."""
    moves_by_mon: Dict[str, List[Dict[str, Any]]] = {}
    all_move_keys: set[str] = set()

    def parse_int_or_unknown(val: str) -> int | str:
        try:
            return int(val)
        except ValueError:
            return "?"

    for row in read_csv(file_path):
        mon_name = row["Mon"]
        move_name = row["Name"]
        move_key = to_spritesheet_key(move_name)
        all_move_keys.add(move_key)

        constants = parse_constants(row.get("Constants", ""))
        move_data: Dict[str, Any] = {
            "address": f"Address.{to_address_key(move_name)}",
            "name": move_name,
            "power": parse_int_or_unknown(row["Power"]),
            "stamina": parse_int_or_unknown(row["Stamina"]),
            "accuracy": parse_int_or_unknown(row["Accuracy"]),
            "priority": parse_int_or_unknown(row["Priority"]),
            "type": row["Type"],
            "class": row["Class"],
            "description": substitute_description(row["DevDescription"], constants),
            "inputType": row.get("InputType", "none").strip() or "none",
            "targetSpec": (row.get("TargetSpec") or "").strip() or "any-other-slot",
            "unlockLevel": int((row.get("UnlockLevel") or "0").strip() or "0"),
        }
        # Battle-context template: static tokens pre-baked, live tokens left raw for a
        # MoveDynamic resolver to fill at render time. Only emitted when authored.
        battle_template = substitute_description(
            row.get("BattleDescription", ""), constants, allow_unknown=True
        )
        if battle_template:
            move_data["descriptionTemplate"] = battle_template
        # Inline (JSON) moves carry an effect-address-independent identity (the upper 96 bits of the
        # packed move word) so the frontend can map a frozen on-chain move word back to its catalog
        # entry. Deployed moves are matched by `address`, so they need no inlineKey.
        contract_name = re.sub(r"\W+", "", move_name.replace(" ", ""))
        inline_json = json_moves.get(mon_name.lower(), {}).get(contract_name)
        if inline_json is not None:
            move_data["inlineKey"] = hex(pack_move(inline_params_from_csv(row), effect_address=0) >> 160)

        placement = MOVE_OVERLAY_PLACEMENT.get(move_name)
        if placement:
            move_data["overlayPlacement"] = placement
        sprite, matched_keys = build_attack_sprite(
            move_name, attack_spritesheet_data, non_standard_spritesheet_data, own_spritesheet_data
        )
        if sprite:
            move_data["sprite"] = sprite
        mobile_key = MOVE_MOBILE_SPRITE.get(move_name)
        if mobile_key:
            mobile_sprite = _resolve_sprite_for_key(
                mobile_key, attack_spritesheet_data, non_standard_spritesheet_data, own_spritesheet_data
            )
            if mobile_sprite is None:
                print(f"⚠ {move_name}: mobile sheet '{mobile_key}' has no spritesheet entry")
            else:
                move_data["spriteMobile"] = mobile_sprite
                matched_keys.add(mobile_key)
        # Variants consume keys other than to_spritesheet_key(move_name); mark
        # them matched so find_non_standard_sprites won't re-emit them.
        all_move_keys.update(matched_keys)
        moves_by_mon.setdefault(mon_name, []).append(move_data)

    # Emit moves in ascending unlock level (stable) so lane index == on-chain lane order: level-0
    # moves fill lanes 0..3, higher-tier moves follow. Mirrors generateSolidity's lane sort.
    for moves in moves_by_mon.values():
        moves.sort(key=lambda m: m["unlockLevel"])

    return moves_by_mon, all_move_keys


def find_non_standard_sprites(
    attack_spritesheet_data: Dict[str, Any],
    non_standard_spritesheet_data: Dict[str, Any],
    matched_move_keys: set[str],
) -> Dict[str, Dict[str, Any]]:
    """Find spritesheet animations that don't match any move on a mon."""
    non_standard: Dict[str, Dict[str, Any]] = {}

    # Check standard spritesheet for unmatched animations
    for key, source_data in attack_spritesheet_data.items():
        if key not in matched_move_keys:
            non_standard[key] = build_sprite_config(
                "/assets/attacks/attack_spritesheet.png",
                source_data,
                frame_width=source_data.get("width", 96),
                frame_height=source_data.get("height", 96),
                loop=False,
            )

    # Check non-standard spritesheet for unmatched animations
    for key, source_data in non_standard_spritesheet_data.items():
        if key not in matched_move_keys:
            non_standard[key] = build_sprite_config(
                "/assets/attacks/non_standard_spritesheet.png",
                source_data,
                frame_width=source_data.get("width", 106),
                frame_height=source_data.get("height", 106),
                loop=False,
            )

    return non_standard


def read_abilities_data(file_path: str) -> Dict[str, Dict[str, str]]:
    """Read abilities.csv and return a dictionary keyed by mon name."""
    return {
        row["Mon"]: {
            "address": f"Address.{to_address_key(row['Name'])}",
            "name": row["Name"],
            "effect": substitute_description(row["Effect"], parse_constants(row.get("Constants") or "")),
        }
        for row in read_csv(file_path)
    }


def combine_data(
    mons_data: Dict[int, Dict[str, Any]],
    moves_by_mon: Dict[str, List[Dict[str, Any]]],
    abilities_by_mon: Dict[str, Dict[str, str]],
) -> Dict[int, Dict[str, Any]]:
    """Combine all data sources into a single structure."""
    for mon_data in mons_data.values():
        mon_name = mon_data["name"]
        mon_data["moves"] = moves_by_mon.get(mon_name, [])
        mon_data["ability"] = abilities_by_mon.get(mon_name, mon_data["ability"])
    return mons_data


def collapse_frame_arrays(json_str: str) -> str:
    """Collapse frame arrays like [[0,0], [96,0]] back to single lines."""

    # Match "frames" / "underFrames": followed by a multi-line array of coordinate pairs
    def collapse_match(m: re.Match) -> str:
        content = m.group(2)
        # Remove newlines and excess whitespace, normalize to compact format
        collapsed = re.sub(r"\s+", " ", content).strip()
        # Clean up spacing around brackets
        collapsed = re.sub(r"\[ +", "[", collapsed)
        collapsed = re.sub(r" +\]", "]", collapsed)
        return f'"{m.group(1)}": {collapsed}'

    return re.sub(
        r'"(frames|underFrames)": (\[\s*\[[\d\s,\[\]]+\])',
        collapse_match,
        json_str,
        flags=re.MULTILINE,
    )


def generate_typescript_const(data: Dict[int, Dict[str, Any]], output_file: str):
    """Generate TypeScript const declaration and write to file."""
    json_str = json.dumps(data, indent=2, ensure_ascii=False)

    # Collapse frame arrays to single lines
    json_str = collapse_frame_arrays(json_str)

    # Replace string keys with integer keys
    json_str = re.sub(r'"(\d+)":', r"\1:", json_str)

    # Replace address string references with Address object references
    json_str = re.sub(r'"Address\.([A-Z0-9_]+)"', r"Address.\1", json_str)

    # Replace string values with enum references
    ENUM_REPLACEMENTS = {
        "Type": REAL_TYPE_NAMES,  # single-sourced from src/Enums.sol
        "MoveClass": ["Physical", "Special", "Other", "Self"],
    }
    for enum_name, values in ENUM_REPLACEMENTS.items():
        for val in values:
            json_str = json_str.replace(f'"{val}"', f"{enum_name}.{val}")

    typescript_content = f"""// Auto-generated type file
import {{ Address }} from '../data/address-config';
import {{ LowercaseHex, Type }} from '../types/structs';
import {{ SpriteAnimationConfig }} from '../types/animation';
import {{ applyFacetToStats, TOTAL_FACETS }} from '../data/facets';

export enum MoveClass {{
  Physical = 'Physical',
  Special = 'Special',
  Other = 'Other',
  Self = 'Self',
}};

export type MoveInputType = 'none' | 'self-mon' | 'opponent-mon' | 'mode-select';

// Legal slot-target domain for the doubles target step. Authored in moves.csv (the authoritative
// targeting source — there is no Solidity enum); validateMoves.py checks each move's targetBits
// behavior against it.
export type MoveTargetSpec = 'any-other-slot' | 'none' | 'self-only' | 'opponent-slot' | 'ally-slot' | 'any-subset';

export const MonMetadata = {json_str} as const;

// Moves that fan out to more than one attack animation emit this open map on
// `sprite` instead of a single SpriteAnimationConfig; the renderer picks the
// key by branch (the move's MoveBranch). Each variant move owns its own keys —
// Gachachacha uses runtime outcomes (normal/oppKO/selfKO), Modal Bolt uses the
// cast-time mode (fire/ice/lightning) — so nothing central enumerates them.
export type MoveSpriteVariants = {{
  readonly [variant: string]: SpriteAnimationConfig;
}};

// Where a move's attack overlay renders. Default 'target' overlays the sprite
// on the opposing mon; 'canvas-center' lifts it to the middle of the battle
// canvas and 'canvas-full' spans the whole field (both work across
// desktop/mobile/large without per-breakpoint coords).
export type AttackOverlayPlacement = 'target' | 'canvas-center' | 'canvas-full' | 'self';

export type Move = {{
  readonly address: LowercaseHex;
  readonly name: string;
  readonly power: number | '?';
  readonly stamina: number | '?';
  readonly accuracy: number | '?';
  readonly priority: number | '?';
  readonly type: Type;
  readonly class: MoveClass;
  readonly description: string;
  // Battle-context description with live {{token}}s left raw for MoveDynamic resolvers to fill
  // (static tokens are pre-baked). Absent when the move has no dynamic display value.
  readonly descriptionTemplate?: string;
  readonly inputType: MoveInputType;
  readonly targetSpec: MoveTargetSpec;
  // Level a player's mon must reach before this move can be brought into battle. 0 = always
  // available (battle lanes 0..3); higher-lane moves unlock at 6 (see MonExp._unlockLevelForLane).
  readonly unlockLevel: number;
  // Effect-address-independent identity for inline (JSON) moves: the upper 96 bits of the packed
  // move word. Lets a frozen on-chain battle move resolve to this catalog entry. Absent for
  // deployed moves (those resolve by `address`).
  readonly inlineKey?: string;
  readonly sprite?: SpriteAnimationConfig | MoveSpriteVariants;
  // Narrower sheet for the mobile field (4:3), where `sprite` is drawn for desktop's 2:1.
  // Only full-field overlays need one; everything else reads fine from a single sheet.
  readonly spriteMobile?: SpriteAnimationConfig;
  readonly overlayPlacement?: AttackOverlayPlacement;
}};

export type Mon = {{
  readonly id: number;
  readonly name: string;
  readonly flavor: string;
  readonly sprites: {{
    readonly frontIdle: SpriteAnimationConfig;
    readonly frontHurt?: SpriteAnimationConfig;
    readonly backIdle: SpriteAnimationConfig;
    readonly backHurt?: SpriteAnimationConfig;
    readonly mini: SpriteAnimationConfig;
    readonly micro?: SpriteAnimationConfig;
    readonly shadow?: SpriteAnimationConfig;
  }};
  readonly stats: {{
    readonly hp: number;
    readonly attack: number;
    readonly defense: number;
    readonly specialAttack: number;
    readonly specialDefense: number;
    readonly speed: number;
  }};
  readonly type1: Type;
  readonly type2: Type | null;
  readonly moves: readonly [Move, Move, Move, Move, ...Array<Move>];
  readonly ability: {{
    readonly address: LowercaseHex;
    readonly name: string;
    readonly effect: string;
  }};
}};

export type MonDatabase = Record<number, Mon>;

export interface MonStatMatch {{
  readonly mon: Mon;
  readonly facetId: number; // 0 = no facet, 1..12 = facet id (mirrors Facets.sol)
}}

// Pre-baked with all 13 variants per mon (no-facet + facets 1..12) so a
// Facet'd mon's on-chain stats hit directly.
export const monStatLookup = new Map<string, MonStatMatch>();

export function getMonStatsKey(stats: {{ hp: number; attack: number; defense: number; specialAttack: number; specialDefense: number; speed: number }}): string {{
  return `${{stats.hp}}-${{stats.attack}}-${{stats.defense}}-${{stats.specialAttack}}-${{stats.specialDefense}}-${{stats.speed}}`;
}}

for (const mon of Object.values(MonMetadata)) {{
  monStatLookup.set(getMonStatsKey(mon.stats), {{ mon, facetId: 0 }});
  for (let facetId = 1; facetId <= TOTAL_FACETS; facetId++) {{
    const key = getMonStatsKey(applyFacetToStats(mon.stats, facetId));
    // No-facet variant always wins on collision (it's inserted first); among
    // facet variants, first writer wins — chain is the source of truth.
    if (!monStatLookup.has(key)) {{
      monStatLookup.set(key, {{ mon, facetId }});
    }}
  }}
}}

// Pre-computed max stats across all mons
export const MAX_MON_STATS: Record<keyof Mon['stats'], number> = {{
  hp: 0,
  attack: 0,
  defense: 0,
  specialAttack: 0,
  specialDefense: 0,
  speed: 0,
}};

for (const monData of Object.values(MonMetadata)) {{
  const stats = monData.stats;
  for (const statName of Object.keys(stats) as (keyof typeof stats)[]) {{
    if (stats[statName] > MAX_MON_STATS[statName]) {{
      MAX_MON_STATS[statName] = stats[statName];
    }}
  }}
}}
"""

    with open(output_file, "w", encoding="utf-8") as f:
        f.write(typescript_content)


def generate_non_standard_sprites_file(
    sprites: Dict[str, Dict[str, Any]], output_file: str
):
    """Generate TypeScript file for non-standard attack sprites not matched to any mon's moves."""
    json_str = json.dumps(sprites, indent=2, ensure_ascii=False)

    # Collapse frame arrays to single lines
    json_str = collapse_frame_arrays(json_str)

    typescript_content = f"""// Auto-generated file for non-standard attack sprites not matched to any mon's moves
import {{ SpriteAnimationConfig }} from '../types/animation';

export const NonStandardAttackSprites: Record<string, SpriteAnimationConfig> = {json_str};
"""

    with open(output_file, "w", encoding="utf-8") as f:
        f.write(typescript_content)


def run() -> bool:
    """Run TypeScript generation. Returns True on success, False on failure."""
    # Data is in drool/ directory (sibling to processing/)
    base_path = Path(__file__).parent.parent / "drool"

    files = {
        "mons": base_path / "mons.csv",
        "moves": base_path / "moves.csv",
        "abilities": base_path / "abilities.csv",
        "spritesheet": base_path / "imgs" / "spritesheet.json",
        "shadow": base_path / "imgs" / "mon_shadow.json",
        "attack_spritesheet": base_path
        / "imgs"
        / "attacks"
        / "attack_spritesheet.json",
        "non_standard_spritesheet": base_path
        / "imgs"
        / "attacks"
        / "non_standard_spritesheet.json",
        "own_spritesheets": base_path / "imgs" / "attacks" / "own_spritesheets.json",
    }

    # Determine output location. Generated artifacts are quarantined under generated/;
    # data/ (still present, with hand-written files) is the "munch is checked out" guard.
    game_dir = base_path.parent.parent
    munch_data_dir = game_dir / "munch" / "src" / "app" / "data"
    munch_generated_dir = game_dir / "munch" / "src" / "app" / "generated"
    munch_output = munch_generated_dir / "mon.ts"
    output_file = munch_output if munch_data_dir.exists() else base_path / "mon_data.ts"
    print(f"Output target: {output_file}")

    # Verify required input files exist (see `optional`)
    optional = {"non_standard_spritesheet", "own_spritesheets", "shadow"}
    required_files = {k: v for k, v in files.items() if k not in optional}
    missing = [name for name, path in required_files.items() if not path.exists()]
    if missing:
        print(f"Error: Missing files: {', '.join(missing)}")
        return False

    print("Reading CSV files and spritesheet data...")

    spritesheet_data = read_json(str(files["spritesheet"]))
    attack_spritesheet_data = read_json(str(files["attack_spritesheet"]))

    # Ground-shadow metadata (per-mon footprint + frames); optional.
    shadow_data = read_json(str(files["shadow"])) if files["shadow"].exists() else {}
    if shadow_data:
        print(f"  ✓ Loaded ground shadows for {len(shadow_data)} mons")

    # Load non-standard spritesheet if it exists
    non_standard_spritesheet_data = {}
    if files["non_standard_spritesheet"].exists():
        non_standard_spritesheet_data = read_json(
            str(files["non_standard_spritesheet"])
        )
        print(f"  ✓ Loaded non-standard attack spritesheet")

    # Moves packed into a file of their own; optional.
    own_path = files["own_spritesheets"]
    own_spritesheet_data = read_json(str(own_path)) if own_path.exists() else {}

    # Inline-move JSON definitions (for inlineKey identity); src/ sits next to drool/.
    json_moves = find_json_moves(str(base_path.parent / "src"))

    mons_data = read_mons_data(str(files["mons"]), spritesheet_data, shadow_data)
    moves_by_mon, all_move_keys = read_moves_data(
        str(files["moves"]), attack_spritesheet_data, non_standard_spritesheet_data,
        own_spritesheet_data, json_moves
    )
    abilities_by_mon = read_abilities_data(str(files["abilities"]))

    print(
        f"Loaded {len(mons_data)} mons, moves for {len(moves_by_mon)} mons, abilities for {len(abilities_by_mon)} mons"
    )

    combined_data = combine_data(mons_data, moves_by_mon, abilities_by_mon)
    generate_typescript_const(combined_data, str(output_file))
    print(f"✅ Generated TypeScript const in {output_file}")

    # Find and generate non-standard sprites not matched to any mon's moves
    non_standard = find_non_standard_sprites(
        attack_spritesheet_data, non_standard_spritesheet_data, all_move_keys
    )
    if non_standard:
        non_standard_output = (
            munch_generated_dir / "non-standard-sprites.ts"
            if munch_data_dir.exists()
            else base_path / "non_standard_sprites.ts"
        )
        generate_non_standard_sprites_file(non_standard, str(non_standard_output))
        print(
            f"✅ Generated non-standard sprites ({len(non_standard)} animations) in {non_standard_output}"
        )
    else:
        print("✅ All non-standard spritesheet animations matched to moves")

    return True


def main():
    """CLI entry point."""
    if not run():
        sys.exit(1)


if __name__ == "__main__":
    main()
