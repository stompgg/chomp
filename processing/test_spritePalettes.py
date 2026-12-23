#!/usr/bin/env python3
"""Tests for the sprite zones and palette export. Run: python processing/test_spritePalettes.py"""

import json
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

import numpy as np

sys.path.insert(0, str(Path(__file__).parent))

import spriteZones as sz
from spritePalettes import check_config, import_palettes, recolor


def segment(rows: list, parts: list[dict], colors: dict[str, str], lines: list[str]) -> sz.Anim:
    """Zone a drawing given as text (or a list of them, one per frame), padded to 96px so the
    full-size rules apply."""
    frames = [rows] if isinstance(rows[0], str) else rows
    index = np.zeros((len(frames), 96, 96), dtype=np.uint8)
    for f, frame in enumerate(frames):
        for y, row in enumerate(frame):
            for x, ch in enumerate(row):
                index[f, y + 1, x + 1] = 0 if ch == "." else list(colors).index(ch) + 1
    anim = sz.Anim("test_front", 100, index)
    sz._segment(anim, parts, list(colors.values()), lines)
    return anim


COLORS = {"k": "000000", "w": "ffffff", "r": "c03030", "b": "3060c0"}


class ZoneRules(unittest.TestCase):
    def test_a_shared_colour_joins_the_part_around_it(self):
        anim = segment(["rrrrr..bbbbb", "rwwrr..bbwwb", "rwwrr..bbwwb", "rrrrr..bbbbb"],
                       [{"colors": ["c03030", "ffffff"]}, {"colors": ["3060c0", "ffffff"]}], COLORS, [])
        self.assertEqual(anim.part[0, 2, 2], 0)
        self.assertEqual(anim.part[0, 2, 10], 1)

    def test_a_line_is_an_outline_only_where_it_touches_transparency(self):
        anim = segment(["kkkkkkkkk", "krrrkrrrk", "krrrkrrrk", "krrrkrrrk", "kkkkkkkkk"],
                       [{"colors": ["c03030", "000000"]}], COLORS, ["000000"])
        self.assertEqual(anim.role[0, 1, 1], sz.OUTLINE)
        self.assertEqual(anim.role[0, 3, 5], sz.CONTOUR)
        self.assertEqual(anim.role[0, 3, 2], sz.FILL)

    def test_a_solid_patch_of_a_line_colour_is_fill(self):
        anim = segment(["r" * 11, *["r" + "k" * 9 + "r"] * 6, "r" * 11],
                       [{"colors": ["c03030", "000000"]}], COLORS, ["000000"])
        self.assertEqual(anim.role[0, 3, 3], sz.FILL)

    def test_a_ringed_glint_is_an_eye_and_the_same_white_elsewhere_is_not(self):
        anim = segment(["rrrrrrrrrr", "rkkkrrwwrr", "rkwkrrwwrr", "rkkkrrrrrr", "rrrrrrrrrr"],
                       [{"colors": ["c03030", "ffffff", "000000"]}, {"colors": ["ffffff"], "maxBlob": 6}],
                       COLORS, ["000000"])
        self.assertEqual(anim.part[0, 3, 3], 1)
        self.assertEqual(anim.part[0, 3, 7], 0)

    def test_a_diagonal_line_separates_its_two_sides(self):
        anim = segment(["rwwk", "rwkb", "rkbb"], [{"colors": ["c03030", "ffffff", "000000"]}, {"colors": ["3060c0"]}],
                       COLORS, ["000000"])
        self.assertEqual(len(list(sz.blobs((anim.index[0] == 2).astype(np.uint8)))), 1)
        self.assertEqual([anim.part[0, 1, 2], anim.part[0, 3, 3]], [0, 1])

    def test_a_loose_speck_joins_the_nearest_part_that_can_own_it(self):
        anim = segment(["rrr.............bbb", "rrr.............bbb", "...........w......."],
                       [{"colors": ["c03030", "ffffff"]}, {"colors": ["3060c0", "ffffff"]}], COLORS, [])
        self.assertEqual(anim.part[0, 3, 12], 1)

    def test_a_small_dark_detail_is_line_all_through(self):
        anim = segment(["rrrrrrrr", "rrkkkrrr", "rrkkkkrr", "rrkkkrrr", "rrrrrrrr"],
                       [{"colors": ["c03030", "000000"]}], COLORS, ["000000"])
        self.assertEqual(set(anim.role[0][anim.index[0] == 1].tolist()), {sz.CONTOUR})

    def test_the_rim_of_a_solid_patch_is_fill_like_the_patch(self):
        wide = "r" + "k" * 12 + "r"
        anim = segment(["r" * 14, "rrrrrrkrrrrrrr", wide, wide, wide, wide, "r" * 14],
                       [{"colors": ["c03030", "000000"]}], COLORS, ["000000"])
        self.assertEqual(set(anim.role[0][anim.index[0] == 1].tolist()), {sz.FILL})

    def test_an_eye_takes_the_marks_that_touch_its_glint_up_to_its_rim(self):
        anim = segment(["rrrrrrrr", "rkkkkkkr", "rkwbbkkr", "rkkkkkkr", "rbbrrrrr", "rrrrrrrr"],
                       [{"colors": ["c03030", "ffffff", "000000", "3060c0"]},
                        {"colors": ["ffffff"], "maxBlob": 20, "marks": ["000000", "3060c0"]}], COLORS, ["000000"])
        self.assertEqual([anim.part[0, 3, 3], anim.part[0, 3, 4], anim.part[0, 2, 2]], [1, 1, 1])
        self.assertEqual([anim.part[0, 5, 2], anim.part[0, 5, 3]], [0, 0])

    def test_a_part_owns_its_marks_only_inside_it(self):
        anim = segment(["bbbbbbbbbbbb", "bwwwwwbbbbbb", "bwbbbwbbbbbb", "bwwwwwbbbbbb", "bbbbbbbbbbbb"],
                       [{"colors": ["3060c0"]}, {"colors": ["ffffff"], "marks": ["3060c0"]}], COLORS, [])
        self.assertEqual([anim.part[0, 3, 4], anim.part[0, 1, 1], anim.part[0, 3, 9]], [1, 0, 0])

    def test_a_still_pixel_keeps_its_zone_while_its_surroundings_move(self):
        still, moved = ["rrwwb...", "rrwwb...", "rrwwb..."], ["rrwwbbbb", "r.wwbbbb", "..wwbbbb"]
        anim = segment([still, still, moved], [{"colors": ["c03030", "ffffff"]}, {"colors": ["3060c0", "ffffff"]}],
                       COLORS, [])
        self.assertEqual(len(set(anim.part[:, 2, 4].tolist())), 1)


class RealSprites(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.mons = {name: sz.load_mon(name) for name in sz.mon_names()}

    def test_every_pixel_has_a_zone_and_no_file_is_out_of_date(self):
        for mon in self.mons.values():
            self.assertEqual(mon.warnings, [], mon.name)
            for anim in mon.anims.values():
                self.assertTrue(((anim.part == 255) == (anim.index == 0)).all(), anim.name)

    def test_zones_do_not_flicker(self):
        """A pixel keeps its zone from frame to frame, round the loop, while nothing around it changes."""
        for mon in self.mons.values():
            for anim in mon.anims.values():
                if anim.source is None and "damage" not in anim.name:  # hits really do jump about
                    same = sz.unchanged(anim.index)
                    for zone in (anim.part, anim.role):
                        self.assertEqual(int((same & (zone != np.roll(zone, 1, 0))).sum()), 0, anim.name)

    def test_a_mon_without_a_variant_exports_its_original_pixels(self):
        for mon in self.mons.values():
            for anim in mon.anims.values():
                rgba, missing = recolor(mon, anim.view, None)
                self.assertEqual(missing, [])
                palette = np.array([[0, 0, 0, 0]] + [[int(c[i:i + 2], 16) for i in (0, 2, 4)] + [255] for c in mon.colors])
                self.assertTrue((rgba == palette[anim.index]).all(), anim.name)

    def test_saved_variants_cover_the_art_and_keep_its_silhouette(self):
        for mon in self.mons.values():
            self.assertEqual(check_config(mon.config), [], mon.name)
            for variant in mon.config.get("variants", {}).values():
                for anim in mon.anims.values():
                    rgba, missing = recolor(mon, anim.view, variant)
                    self.assertEqual(missing, [])
                    self.assertTrue(((rgba[..., 3] > 0) == (anim.index > 0)).all(), anim.name)


class SavedFiles(unittest.TestCase):
    def test_bad_names_colours_and_zones_are_refused(self):
        parts = {"fur": {"colors": ["ffffff"]}}
        good = {"parts": parts, "variants": {"night-sky": {"colors": {"fur/fill": {"ffffff": "101020"}}}}}
        self.assertEqual(check_config(good), [])
        for variants in ({"../up": {}}, {"a": {"colors": {"tail/fill": {}}}}, {"a": {"colors": {"fur/fill": {"ffffff": "red"}}}}):
            self.assertTrue(check_config({"parts": parts, "variants": variants}), variants)

    def test_importing_adds_palettes_and_keeps_the_rest(self):
        with tempfile.TemporaryDirectory() as tmp, mock.patch.object(sz, "PALETTES_DIR", Path(tmp)):
            name, file, sent = "aurox", sz.config_path("aurox"), Path(tmp) / "palettes.json"
            old = {"lines": ["000000"], "parts": {"hide": {"colors": ["523426"]}},
                   "paint": {"aurox_front": {"art": "x", "frames": {}}}, "variants": {"shiny": {"colors": {}}}}
            red = {"red": {"colors": {"hide/fill": {"523426": "ff0000"}}}}
            file.write_text(json.dumps(old))

            sent.write_text(json.dumps({name: {"variants": red}}))
            self.assertTrue(import_palettes(sent))
            self.assertEqual(json.loads(file.read_text()), old | {"variants": old["variants"] | red})

            parts = {"hide": {"colors": ["523426"]}, "horns": {"colors": []}}
            sent.write_text(json.dumps({name: {"parts": parts, "variants": {}}}))
            self.assertTrue(import_palettes(sent))
            now = json.loads(file.read_text())
            self.assertEqual((now["parts"], now.get("paint"), set(now["variants"])), (parts, None, {"shiny", "red"}))

            before = file.read_text()
            sent.write_text(json.dumps({name: {"variants": {"Bad Name": {"colors": {}}}}}))
            self.assertFalse(import_palettes(sent))
            self.assertEqual(file.read_text(), before)

    def test_runs(self):
        self.assertEqual(list(sz.parse_runs("3:1-2 4:7")), [(3, 1), (3, 2), (4, 7)])
        with self.assertRaises(ValueError):
            list(sz.parse_runs("3,1"))


if __name__ == "__main__":
    unittest.main()
