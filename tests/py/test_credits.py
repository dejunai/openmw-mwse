"""Author / intent detection and the files omw2mwse writes for them (0.5.4)."""
from __future__ import annotations

import io
import sys
import tempfile
import unittest
from contextlib import redirect_stderr
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "tools"))

from omw2mwse import tes3  # noqa: E402
from omw2mwse.build import (  # noqa: E402
    credits_of, detect_credits, notice_text, render_metadata,
)
from omw2mwse.convert import convert  # noqa: E402
from omw2mwse.credits import (  # noqa: E402
    CONVERTER_CREDIT, UNKNOWN_AUTHOR, _from_readme_text, authors_list,
    original_author_line, render_fomod, tes3_author_field, tes3_description_field,
)

MAGE_README = """# Mage Robes for OpenMW-Lua

Dynamically dresses NPCs with [Mage Robes by Melchior Dahrk](https://www.nexusmods.com/morrowind/mods/45739).

**Requires OpenMW 0.49 or newer!**

#### Credits

Mage Robes author: **Melchior Dahrk**

OpenMW-Lua script author: **johnnyhostile**
"""

SHIELD_README = """# Shield Unequipper

Un-equips the shield when equipping any two-handed weapon. You no longer can benefit from the armor rating of the shield while both hands are occupied.

#### Credits

Authors:
- **johnnyhostile**
- **mym** (optimizations)
"""


class ReadmeDetection(unittest.TestCase):
    def test_mage_robes_prefers_script_author(self):
        got = _from_readme_text(MAGE_README)
        self.assertEqual(got["author"], "johnnyhostile")
        self.assertNotIn("Melchior", got["author"])
        self.assertIn("Dynamically dresses NPCs with Mage Robes by Melchior Dahrk", got["description"])

    def test_shield_lists_both_authors(self):
        got = _from_readme_text(SHIELD_README)
        self.assertEqual(got["authors"], ["johnnyhostile", "mym"])
        self.assertTrue(got["description"].startswith("Un-equips the shield"))


class Tes3Header(unittest.TestCase):
    def test_rejects_unrelated_header(self):
        # Like the real No Fires in Bad Weather.omwaddon: johnnyhostile / Go Home!
        data = tes3.build_plugin([], masters=["Morrowind.esm"],
                                 author="johnnyhostile", description="MWScript bridge for Go Home!")
        # build_plugin uses a 304-byte HEDR; patch/read must still work
        info = tes3.hedr_fields(data)
        self.assertIsNotNone(info)
        self.assertEqual(info["author"], "johnnyhostile")
        with tempfile.TemporaryDirectory() as t:
            d = Path(t)
            (d / "No Fires in Bad Weather.omwaddon").write_bytes(data)
            (d / "No Fires in Bad Weather.omwscripts").write_text("GLOBAL: scripts/x.lua\n", encoding="utf-8")
            (d / "scripts").mkdir(); (d / "scripts" / "x.lua").write_text("return {}\n", encoding="utf-8")
            found = detect_credits([d], title_hint="No Fires in Bad Weather")
            self.assertNotIn("author", found)
            self.assertNotIn("description", found)

    def test_accepts_matching_header(self):
        data = tes3.build_plugin([], masters=["Morrowind.esm"],
                                 author="OwnlyMe", description="Leave The Lights Off: lanterns at night.")
        with tempfile.TemporaryDirectory() as t:
            d = Path(t)
            (d / "LeaveTheLightsOff.omwaddon").write_bytes(data)
            found = detect_credits([d], title_hint="Leave The Lights Off")
            self.assertEqual(found.get("author"), "OwnlyMe")
            self.assertIn("lanterns at night", found.get("description", ""))

    def test_patch_header_keeps_records(self):
        data = tes3.build_plugin(
            [tes3.named("GLOB", "someGlobal")],
            masters=["Morrowind.esm"], author="old", description="old desc",
        )
        out = tes3.patch_header(data, author="dej (dejunai)", description="New intent. MWSE conversion by dej (dejunai).")
        self.assertEqual(len(out), len(data))
        self.assertEqual(out[:16], data[:16])
        info = tes3.hedr_fields(out)
        self.assertEqual(info["author"], "dej (dejunai)")
        self.assertTrue(info["description"].startswith("New intent"))
        # the GLOB record is still there
        self.assertIn(b"someGlobal", out)


class MetadataAndFomod(unittest.TestCase):
    def test_authors_and_intent(self):
        c = credits_of("ShieldUnequipper", None, "Shield Unequipper",
                       None, {"author": "johnnyhostile, mym",
                              "authors": ["johnnyhostile", "mym"],
                              "description": "Un-equips the shield when using a two-handed weapon."})
        self.assertEqual(original_author_line(c), "johnnyhostile, mym")
        self.assertEqual(authors_list(c),
                         ["johnnyhostile", "mym", CONVERTER_CREDIT])
        meta = render_metadata("ShieldUnequipper", "shield-unequipper", c, [])
        self.assertIn('authors = ["johnnyhostile", "mym", "converted for MWSE by dej (dejunai)"]', meta)
        self.assertTrue(meta.startswith("[package]"))
        self.assertIn("Un-equips the shield", meta)
        self.assertNotIn("unknown", meta)
        xml = render_fomod("ShieldUnequipper", c, "0.5.4")
        self.assertIn("<Name>Shield Unequipper</Name>", xml)
        self.assertIn("<Author>johnnyhostile, mym, converted for MWSE by dej (dejunai)</Author>", xml)
        self.assertIn("<Version>0.5.4</Version>", xml)
        self.assertIn("Un-equips the shield", xml)
        self.assertLessEqual(len(tes3_author_field(c)), 31)
        self.assertIn("mym", tes3_author_field(c))

    def test_unknown_author_is_not_an_author(self):
        c = credits_of("NoFiresinBadWeather", None, "No Fires in Bad Weather",
                       {"description": "Puts out outdoor torches in rain."}, {})
        self.assertEqual(original_author_line(c), UNKNOWN_AUTHOR)
        self.assertEqual(authors_list(c), [CONVERTER_CREDIT])
        meta = render_metadata("NoFiresinBadWeather", "src", c, [])
        self.assertIn(f'authors = ["{CONVERTER_CREDIT}"]', meta)
        self.assertNotIn("unknown", meta)
        self.assertIn("Puts out outdoor torches in rain", meta)
        self.assertNotIn("unknown", meta)
        self.assertEqual(tes3_author_field(c), "dej (dejunai)")
        self.assertNotIn("unknown", notice_text(c))
        self.assertIn(UNKNOWN_AUTHOR, notice_text(c))


class ConvertWrites(unittest.TestCase):
    def test_installed_esp_is_patched_off_is_not(self):
        with tempfile.TemporaryDirectory() as t:
            root = Path(t)
            junk = tes3.build_plugin([], masters=["Morrowind.esm"],
                                     author="johnnyhostile", description="MWScript bridge for Go Home!")
            (root / "Demo.omwscripts").write_text("GLOBAL: scripts/Demo/g.lua\n", encoding="utf-8")
            (root / "scripts" / "Demo").mkdir(parents=True)
            (root / "scripts" / "Demo" / "g.lua").write_text("return { engineHandlers = {} }\n", encoding="utf-8")
            (root / "Demo.omwaddon").write_bytes(junk)
            with redirect_stderr(io.StringIO()):
                convert(root, "normal", credits={
                    "author": "OwnlyMe",
                    "description": "Turns lanterns off by day and on at night.",
                    "title": "Demo Lights",
                })
            inst = tes3.hedr_fields((root / "Demo.esp").read_bytes())
            self.assertIsNotNone(inst)
            self.assertIn("OwnlyMe", inst["author"])
            self.assertIn("dej", inst["author"])
            self.assertIn("lanterns off by day", inst["description"])
            self.assertNotIn("Go Home", inst["description"])
            off = tes3.hedr_fields(
                (root / "Off" / "Demo" / "OpenMW" / "Demo.omwaddon").read_bytes()
            )
            self.assertEqual(off["author"], "johnnyhostile")
            self.assertIn("Go Home", off["description"])
            meta = (root / "Demo-metadata.toml").read_text(encoding="utf-8")
            self.assertIn("Turns lanterns off by day", meta)
            self.assertIn("OwnlyMe", meta)
            self.assertIn(CONVERTER_CREDIT, meta)
            main = (root / "MWSE" / "mods" / "mwsuite" / "openmw" / "Demo" / "main.lua").read_text(encoding="utf-8")
            self.assertIn('credits = { author = "OwnlyMe"', main)
            self.assertNotIn("['", main)
            self.assertNotIn('authors =', main)
            # Off original bytes unchanged

            self.assertEqual((root / "Off" / "Demo" / "OpenMW" / "Demo.omwaddon").read_bytes(), junk)
            # A second convert without --author must not treat "dej (dejunai)"
            # in the installed .esp as the original author.
            with redirect_stderr(io.StringIO()):
                convert(root, "normal", credits={
                    "description": "Turns lanterns off by day and on at night.",
                    "title": "Demo Lights",
                })
            meta2 = (root / "Demo-metadata.toml").read_text(encoding="utf-8")
            self.assertNotIn('"dej"', meta2)
            self.assertNotIn("by dej.", meta2)
            self.assertIn(f'authors = ["{CONVERTER_CREDIT}"]', meta2)


if __name__ == "__main__":
    unittest.main()
