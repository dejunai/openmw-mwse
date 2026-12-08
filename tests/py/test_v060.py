"""omw2mwse with omwcompat 0.6.0: settings-only MENU scripts are hosted through the settings probe,
the API added for the Nexus survey (2026-12-07) is in the manifest, engine events are reported, and
generated Lua strings escape control characters (stdlib unittest; Python 3.9+).
The mod sources below are written for the tests and modeled on the surveyed mods' calls.
Written for omw2mwse by dej (dejunai)."""
from __future__ import annotations

import subprocess
import shutil
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "tools"))

from omw2mwse import build as B  # noqa: E402
from omw2mwse.package import package  # noqa: E402
from omw2mwse.scan import classify, load_manifest, scan_mod  # noqa: E402

MANIFEST = load_manifest()

MENU_SETTINGS = """local I = require('openmw.interfaces')
I.Settings.registerPage { key = 'SFD', l10n = 'SFD', name = 'page_name' }
I.Settings.registerGroup { key = 'SettingsSFD', page = 'SFD', l10n = 'SFD', name = 'g', permanentStorage = true,
  settings = { { key = 'baseDrain', renderer = 'number', default = 7.5 } } }
"""
PLAYER = """local self = require('openmw.self')
local storage = require('openmw.storage')
local s = storage.playerSection('SettingsSFD')
return { engineHandlers = { onUpdate = function(dt)
  if self.type.getCurrentSpeed(self) == 0 then return end
  local enc = self.type.getEncumbrance(self) / self.type.getCapacity(self)
  local f = self.type.stats.dynamic.fatigue(self)
  f.current = f.current - s:get('baseDrain') * enc * dt
end } }
"""


def make_mod(root: Path, files: dict, omwscripts: str) -> None:
    for rel, text in files.items():
        p = root / rel
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_bytes(text.encode("utf-8"))
    (root / "M.omwscripts").write_bytes(omwscripts.encode("utf-8"))


class Base(unittest.TestCase):
    def scan(self, files: dict, omwscripts: str):
        with tempfile.TemporaryDirectory() as t:
            make_mod(Path(t), files, omwscripts)
            return scan_mod(Path(t), MANIFEST)


class Versions(Base):
    def test_runtime_version(self):
        self.assertEqual(MANIFEST["version"], "0.6.0")
        self.assertEqual(B.runtime_version(), "0.6.0")


class MenuSettingsOnly(Base):
    def test_settings_only_menu_script_is_hosted(self):
        s = self.scan({"scripts/M/menu.lua": MENU_SETTINGS, "scripts/M/player.lua": PLAYER},
                      "MENU: scripts/M/menu.lua\nPLAYER: scripts/M/player.lua\n")
        self.assertEqual(s.verdict, "ready", s.blockers)
        self.assertEqual(s.flags["MENU"], "partial")
        self.assertEqual(s.menu_settings, {"scripts/M/menu.lua": []})
        self.assertEqual(s.to_dict()["menuSettingsOnly"], {"scripts/M/menu.lua": True})
        flag = [p for p in s.partial_apis if p["api"] == "scriptFlag:MENU"]
        self.assertEqual(len(flag), 1)
        self.assertIn("settings probe", flag[0]["missing"])

    def test_settings_module_with_storage_and_async(self):
        # Reset Service Providers: the MENU script calls a shared settings module
        mod = ("local interfaces = require('openmw.interfaces')\nlocal storage = require('openmw.storage')\n"
               "local async = require('openmw.async')\nlocal NS = require('scripts.M.ns')\n"
               "local function init() interfaces.Settings.registerPage { key = NS, l10n = NS, name = 'n' } end\n"
               "local function section() local s = storage.globalSection('Settings/' .. NS)\n"
               "  s:subscribe(async:callback(function() end)); return s end\n"
               "return { init = init, section = section }\n")
        s = self.scan({"scripts/M/settings.lua": mod, "scripts/M/ns.lua": "return 'M'\n",
                       "scripts/M/menu.lua": "local st = require('scripts.M.settings')\nst.init()\n"},
                      "MENU: scripts/M/menu.lua\n")
        self.assertEqual(s.verdict, "ready", s.blockers)

    def test_menu_script_doing_more_stays_blocked(self):
        cases = {
            "ui": "local ui = require('openmw.ui')\n" + MENU_SETTINGS,
            "menu": "local menu = require('openmw.menu')\n" + MENU_SETTINGS + "menu.newGame()\n",
            "handlers": MENU_SETTINGS + "return { engineHandlers = { onFrame = function() end } }\n",
            "events": MENU_SETTINGS + "return { eventHandlers = { X = function() end } }\n",
            "core": "local core = require('openmw.core')\n" + MENU_SETTINGS + "core.sendGlobalEvent('x')\n",
            "nothing": "return {}\n",
        }
        for why, src in cases.items():
            with self.subTest(why):
                s = self.scan({"scripts/M/menu.lua": src}, "MENU: scripts/M/menu.lua\n")
                self.assertEqual(s.verdict, "blocked")
                self.assertEqual(s.flags["MENU"], "unsupported")
                text = "\n".join(s.blockers)
                self.assertIn("script flag MENU not hosted", text)
                self.assertIn("MENU script scripts/M/menu.lua does more than register settings", text)

    def test_one_bad_menu_script_blocks_the_flag(self):
        s = self.scan({"scripts/M/a.lua": MENU_SETTINGS, "scripts/M/b.lua": "local ui = require('openmw.ui')\nreturn {}\n"},
                      "MENU: scripts/M/a.lua\nMENU: scripts/M/b.lua\n")
        self.assertEqual(s.verdict, "blocked")
        self.assertEqual(s.menu_settings["scripts/M/a.lua"], [])
        self.assertTrue(s.menu_settings["scripts/M/b.lua"])

    def test_package_sets_probe_for_a_page_only_menu_script(self):
        page_only = "local I = require('openmw.interfaces')\nI.Settings.registerPage { key = 'P', name = 'P' }\n"
        with tempfile.TemporaryDirectory() as t:
            src, out = Path(t) / "src", Path(t) / "out"
            make_mod(src, {"scripts/M/menu.lua": page_only}, "MENU: scripts/M/menu.lua\n")
            sc = scan_mod(src, MANIFEST)
            self.assertEqual(sc.verdict, "ready", sc.blockers)
            self.assertFalse(sc.settings.get("groups"))
            package(src, out, name="PageOnly")
            main = (out / "Data Files" / B.SUITE_DIR / "PageOnly" / "main.lua").read_text(encoding="utf-8")
            self.assertIn("probeSettings = true", main)
            self.assertIn('{ flags = { "MENU" }, path = "scripts/M/menu.lua" }', main)

    @unittest.skipUnless(shutil.which("luajit"), "luajit not installed")
    def test_packaged_menu_settings_reach_the_mcm(self):
        with tempfile.TemporaryDirectory() as t:
            src, out = Path(t) / "src", Path(t) / "out"
            make_mod(src, {"scripts/M/menu.lua": MENU_SETTINGS, "scripts/M/player.lua": PLAYER},
                     "MENU: scripts/M/menu.lua\nPLAYER: scripts/M/player.lua\n")
            package(src, out, name="MenuMod")
            p = subprocess.run(["luajit", str(ROOT / "tests" / "lua" / "corpus_mcm.lua"), "MenuMod"], cwd=out,
                               env={"TESTS_DIR": str(ROOT / "tests" / "lua"), "PATH": "/usr/bin:/bin:/usr/local/bin"},
                               capture_output=True, text=True)
            self.assertEqual(p.returncode, 0, p.stderr)
            self.assertIn("registry\tgroups=1\tsettings=1\tpages=1", p.stdout)
            self.assertIn("roundtrip\tok=2\tbad=0", p.stdout)   # the setting plus the Enabled switch


class NewSymbols(Base):
    def test_manifest_statuses(self):
        want = {
            "openmw.types.Actor.getCurrentSpeed": "partial", "openmw.self.type.getCurrentSpeed": "partial",
            "openmw.self.type.getEncumbrance": "partial", "openmw.types.Player.getCapacity": "partial",
            "openmw.types.Lockable.setTrapSpell": "partial", "openmw.types.Lockable.getTrapSpell": "partial",
            "openmw.interfaces.Crimes.commitCrime": "partial", "openmw.types.Player.OFFENSE_TYPE.Theft": "full",
            "openmw.types.Creature.TYPE.Daedra": "full", "openmw.types.LevelledCreature.records": "partial",
        }
        for sym, st in want.items():
            with self.subTest(sym):
                self.assertEqual(classify(sym, MANIFEST), st)

    def test_crimes_is_global_only(self):
        src = ("local I = require('openmw.interfaces')\nlocal types = require('openmw.types')\n"
               "return { engineHandlers = { onActive = function() I.Crimes.commitCrime(nil, "
               "{ type = types.Player.OFFENSE_TYPE.Theft }) end } }\n")
        s = self.scan({"scripts/M/n.lua": src}, "NPC: scripts/M/n.lua\n")
        self.assertEqual(s.verdict, "blocked")
        self.assertTrue(any("I.Crimes is only available to global scripts" in b for b in s.blockers), s.blockers)
        s = self.scan({"scripts/M/g.lua": src.replace("onActive", "onUpdate")}, "GLOBAL: scripts/M/g.lua\n")
        self.assertEqual(s.verdict, "ready", s.blockers)

    def test_engine_events(self):
        src = ("local core = require('openmw.core')\nlocal self = require('openmw.self')\n"
               "return { eventHandlers = { Died = function() core.sendGlobalEvent('D', self) end,"
               " UiModeChanged = function() end } }\n")
        s = self.scan({"scripts/M/c.lua": src}, "CREATURE: scripts/M/c.lua\n")
        self.assertEqual(s.verdict, "ready", s.blockers)
        died = [p for p in s.partial_apis if p["api"] == "engineEvent:Died"]
        self.assertEqual(len(died), 1)
        self.assertIn("death event", died[0]["missing"])
        self.assertTrue(any("engine event UiModeChanged is not sent by omwcompat" in w for w in s.warnings), s.warnings)


class LuaStrings(unittest.TestCase):
    def test_control_characters_are_escaped(self):
        self.assertEqual(B.lua_str('a\r\nb\rc\td"e\\f\nz'), '"a\\nb\\013c\\009d\\"e\\\\f\\nz"')

    @unittest.skipUnless(shutil.which("luajit"), "luajit not installed")
    def test_crlf_credits_load(self):
        # a CRLF readme description in the credits made main.lua fail with "unfinished string"
        text = B.render_main("M", [], {}, False, None, "Title", {"title": "T", "description": "Line 1\r\n\r\nLine 2\r"},
                             "0.6.0", {})
        with tempfile.TemporaryDirectory() as t:
            p = Path(t) / "main.lua"
            p.write_text(text, encoding="utf-8")
            r = subprocess.run(["luajit", "-e", f"assert(loadfile({str(p)!r}))"], capture_output=True, text=True)
            self.assertEqual(r.returncode, 0, r.stderr)


if __name__ == "__main__":
    unittest.main()
